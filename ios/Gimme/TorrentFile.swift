import Foundation
import CryptoKit

/// Torrent parsing + queue. The real engine lives in TorrentEngine.swift
/// (Gimme's own pure-Swift BitTorrent implementation).

// MARK: - Bencode

enum BValue {
    case int(Int64)
    case bytes(Data)
    case list([BNode])
    case dict([(String, BNode)])

    var string: String? {
        if case .bytes(let data) = self { return String(data: data, encoding: .utf8) }
        return nil
    }
    var bytesValue: Data? {
        if case .bytes(let data) = self { return Data(data) }
        return nil
    }
    var intValue: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }
    func value(forKey key: String) -> BNode? {
        guard case .dict(let pairs) = self else { return nil }
        return pairs.first(where: { $0.0 == key })?.1
    }
}

/// A bencoded value plus its raw byte range in the source data (needed to
/// hash the exact `info` dict bytes for the infohash).
struct BNode {
    let value: BValue
    let range: Range<Int>
}

struct BencodeParser {
    let data: Data
    var index = 0

    mutating func parse() -> BNode? {
        guard let node = parseValue(), index == data.count else { return nil }
        return node
    }

    /// Parse one value, ignoring trailing bytes (extended messages and
    /// metadata payloads append raw data after the dict).
    mutating func parsePrefix() -> BNode? {
        parseValue()
    }

    private mutating func parseValue() -> BNode? {
        guard index < data.count else { return nil }
        let start = index
        let byte = data[index]
        switch byte {
        case UInt8(ascii: "i"):
            index += 1
            guard let end = data[index...].firstIndex(of: UInt8(ascii: "e")),
                  let text = String(data: data[index..<end], encoding: .ascii),
                  let value = Int64(text) else { return nil }
            index = end + 1
            return BNode(value: .int(value), range: start..<index)
        case UInt8(ascii: "l"):
            index += 1
            var items: [BNode] = []
            while index < data.count, data[index] != UInt8(ascii: "e") {
                guard let item = parseValue() else { return nil }
                items.append(item)
            }
            guard index < data.count else { return nil }
            index += 1
            return BNode(value: .list(items), range: start..<index)
        case UInt8(ascii: "d"):
            index += 1
            var pairs: [(String, BNode)] = []
            while index < data.count, data[index] != UInt8(ascii: "e") {
                guard let keyNode = parseValue(),
                      let key = keyNode.value.string,
                      let valueNode = parseValue() else { return nil }
                pairs.append((key, valueNode))
            }
            guard index < data.count else { return nil }
            index += 1
            return BNode(value: .dict(pairs), range: start..<index)
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            guard let colon = data[index...].firstIndex(of: UInt8(ascii: ":")),
                  let lengthText = String(data: data[index..<colon], encoding: .ascii),
                  let length = Int(lengthText), length >= 0 else { return nil }
            let bytesStart = colon + 1
            let bytesEnd = bytesStart + length
            guard bytesEnd <= data.count else { return nil }
            index = bytesEnd
            return BNode(value: .bytes(data[bytesStart..<bytesEnd]),
                         range: start..<index)
        default:
            return nil
        }
    }
}

// MARK: - Metainfo / magnet parsing

struct TorrentMetainfo {
    struct FileEntry {
        var components: [String]
        var length: Int64
        var isPad: Bool
    }
    let name: String
    let totalSize: Int64
    let fileCount: Int
    let announce: String?
    let infoHash: String
    let pieceLength: Int
    let pieceHashes: [Data]
    let files: [FileEntry]
    let trackers: [String]
    let isPrivate: Bool
    let isMultiFile: Bool
    /// Raw bencoded info dict (for ut_metadata serving / size).
    let infoBytes: Data

    static func sanitized(_ component: String) -> String {
        var cleaned = component
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.isEmpty || cleaned == ".." { cleaned = "Torrent" }
        return String(cleaned.prefix(180))
    }

    func withSingleFileName(_ fileName: String) -> TorrentMetainfo {
        TorrentMetainfo(name: name, totalSize: totalSize, fileCount: fileCount,
                        announce: announce, infoHash: infoHash,
                        pieceLength: pieceLength, pieceHashes: pieceHashes,
                        files: [FileEntry(components: [fileName],
                                          length: totalSize, isPad: false)],
                        trackers: trackers, isPrivate: isPrivate,
                        isMultiFile: false, infoBytes: infoBytes)
    }

    static func parse(data: Data) -> TorrentMetainfo? {
        var parser = BencodeParser(data: data)
        guard let root = parser.parse(),
              let info = root.value.value(forKey: "info") else { return nil }
        var trackers: [String] = []
        if let announce = root.value.value(forKey: "announce")?.value.string {
            trackers.append(announce)
        }
        if let listNode = root.value.value(forKey: "announce-list"),
           case .list(let tiers) = listNode.value {
            for tier in tiers {
                if case .list(let urls) = tier.value {
                    for url in urls {
                        if let text = url.value.string { trackers.append(text) }
                    }
                } else if let text = tier.value.string {
                    trackers.append(text)
                }
            }
        }
        var seen = Set<String>()
        trackers = trackers.filter { seen.insert($0).inserted }
        return parse(infoNode: info, infoBytes: Data(data[info.range]),
                     trackers: trackers)
    }

    /// Magnet path: info dict bytes fetched via ut_metadata.
    static func parse(infoBytes: Data, trackers: [String]) -> TorrentMetainfo? {
        var parser = BencodeParser(data: infoBytes)
        guard let info = parser.parse() else { return nil }
        return parse(infoNode: info, infoBytes: infoBytes, trackers: trackers)
    }

    private static func parse(infoNode info: BNode, infoBytes: Data,
                              trackers: [String]) -> TorrentMetainfo? {
        let name = info.value.value(forKey: "name.utf-8")?.value.string
            ?? info.value.value(forKey: "name")?.value.string
            ?? "Unnamed torrent"
        let pieceLength = Int(info.value.value(forKey: "piece length")?.value.intValue ?? 0)
        var pieceHashes: [Data] = []
        if let pieces = info.value.value(forKey: "pieces")?.value.bytesValue {
            var offset = 0
            while offset + 20 <= pieces.count {
                pieceHashes.append(Data(pieces[offset..<(offset + 20)]))
                offset += 20
            }
        }
        var files: [FileEntry] = []
        var totalSize: Int64 = 0
        var isMulti = false
        if let filesNode = info.value.value(forKey: "files"),
           case .list(let list) = filesNode.value {
            isMulti = true
            for file in list {
                let length = file.value.value(forKey: "length")?.value.intValue ?? 0
                var components: [String] = [sanitized(name)]
                if let pathNode = file.value.value(forKey: "path.utf-8")
                    ?? file.value.value(forKey: "path"),
                   case .list(let parts) = pathNode.value {
                    for part in parts {
                        if let text = part.value.string {
                            components.append(sanitized(text))
                        }
                    }
                }
                if components.count == 1 { components.append("file") }
                let attr = file.value.value(forKey: "attr")?.value.string ?? ""
                files.append(FileEntry(components: components, length: length,
                                       isPad: attr.contains("p")))
                totalSize += length
            }
        } else {
            totalSize = info.value.value(forKey: "length")?.value.intValue ?? 0
            files = [FileEntry(components: [sanitized(name)],
                               length: totalSize, isPad: false)]
        }
        let digest = Insecure.SHA1.hash(data: infoBytes)
        let infoHash = digest.map { String(format: "%02x", $0) }.joined()
        return TorrentMetainfo(
            name: name, totalSize: totalSize, fileCount: files.count,
            announce: trackers.first, infoHash: infoHash,
            pieceLength: pieceLength, pieceHashes: pieceHashes,
            files: files, trackers: trackers,
            isPrivate: (info.value.value(forKey: "private")?.value.intValue ?? 0) == 1,
            isMultiFile: isMulti, infoBytes: infoBytes)
    }
}

struct MagnetLink {
    let infoHash: String
    let displayName: String?
    let trackers: [String]
    let uri: String

    static func parse(_ raw: String) -> MagnetLink? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("magnet:?") else { return nil }
        let query = String(text.dropFirst("magnet:?".count))
        var hash: String?
        var name: String?
        var trackers: [String] = []
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = String(parts[0]).lowercased()
            let value = String(parts[1]).removingPercentEncoding ?? String(parts[1])
            switch key {
            case "xt":
                let lower = value.lowercased()
                if lower.hasPrefix("urn:btih:") {
                    hash = normalizeHash(String(value.dropFirst("urn:btih:".count)))
                }
            case "dn":
                name = value.replacingOccurrences(of: "+", with: " ")
            case "tr":
                trackers.append(value)
            default:
                break
            }
        }
        guard let hash else { return nil }
        return MagnetLink(infoHash: hash, displayName: name,
                          trackers: trackers, uri: text)
    }

    /// 40-char hex, or 32-char base32 (older magnets) -> lowercase hex.
    private static func normalizeHash(_ raw: String) -> String? {
        let cleaned = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if cleaned.count == 40,
           cleaned.allSatisfy({ $0.isHexDigit }) {
            return cleaned
        }
        if cleaned.count == 32, let bytes = base32Decode(cleaned.uppercased()),
           bytes.count == 20 {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return nil
    }

    private static func base32Decode(_ text: String) -> [UInt8]? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits = 0
        var value = 0
        var output: [UInt8] = []
        for character in text {
            guard let digit = alphabet.firstIndex(of: character) else { return nil }
            value = (value << 5) | digit
            bits += 5
            if bits >= 8 {
                bits -= 8
                output.append(UInt8((value >> bits) & 0xFF))
            }
        }
        return output
    }
}

// MARK: - Queue

enum TorrentState: String, Codable {
    case queued
    case downloading
    case paused
    case completed
    case failed

    var label: String {
        switch self {
        case .queued: return "Queued"
        case .downloading: return "Downloading"
        case .paused: return "Paused"
        case .completed: return "Done"
        case .failed: return "Failed"
        }
    }
    var isActive: Bool { self == .queued || self == .downloading }
}

struct TorrentRecord: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var infoHash: String
    var totalSize: Int64
    var fileCount: Int
    /// "magnet" or "file"
    var source: String
    var magnetURI: String?
    /// Filename inside Documents/Torrents for imported .torrent files.
    var torrentFileName: String?
    var addedDate: Date
    var state: TorrentState
    var progress: Double
    // Optional so records from older builds still decode.
    var trackers: [String]?
    var downloadedBytes: Int64?
    var downloadSpeed: Double?
    var peerCount: Int?
    var statusText: String?
    var errorMessage: String?
    var savePath: String?
    var completedDate: Date?
}

final class TorrentManager: ObservableObject {
    static let shared = TorrentManager()

    @Published private(set) var records: [TorrentRecord] = []
    private var engines: [UUID: TorrentEngine] = [:]
    private var lastSave = Date.distantPast

    private static var recordsURL: URL {
        DownloadManager.documentsURL.appendingPathComponent("torrents.json")
    }
    static var torrentsFolderURL: URL {
        DownloadManager.documentsURL.appendingPathComponent("Torrents", isDirectory: true)
    }

    init() {
        try? FileManager.default.createDirectory(at: Self.torrentsFolderURL,
                                                 withIntermediateDirectories: true)
        let size = (try? FileManager.default.attributesOfItem(
            atPath: Self.recordsURL.path))?[.size] as? NSNumber
        if (size?.int64Value ?? 0) <= 4 * 1024 * 1024,
           let data = try? Data(contentsOf: Self.recordsURL),
           let decoded = try? JSONDecoder().decode([TorrentRecord].self, from: data) {
            records = decoded.map { record in
                var copy = record
                copy.downloadSpeed = 0
                copy.peerCount = 0
                if copy.state == .downloading { copy.state = .queued }
                return copy
            }
        }
        // Resume after launch, deferred so reopen never freezes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.resumeActive()
        }
    }

    private func save(force: Bool = false) {
        let now = Date()
        if !force, now.timeIntervalSince(lastSave) < 2 { return }
        lastSave = now
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: Self.recordsURL, options: .atomic)
    }

    var maxPeers: Int {
        switch UserDefaults.standard.string(forKey: "gimmeTorrentMode") {
        case "Eco": return 20
        case "Turbo": return 80
        default: return 50
        }
    }

    func applyMode() {
        // Restart active engines so the new peer cap applies.
        for record in records where record.state.isActive {
            engines[record.id]?.stop(paused: false)
            engines.removeValue(forKey: record.id)
            let id = record.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self,
                      let current = self.records.first(where: { $0.id == id }),
                      current.state.isActive else { return }
                self.startEngine(current)
            }
        }
    }

    private func resumeActive() {
        for record in records where record.state.isActive {
            startEngine(record)
        }
    }

    private func startEngine(_ record: TorrentRecord) {
        guard engines[record.id] == nil, record.state != .completed else { return }
        var metainfo: TorrentMetainfo?
        if let fileName = record.torrentFileName,
           let data = try? Data(contentsOf: Self.torrentsFolderURL
               .appendingPathComponent(fileName)) {
            metainfo = TorrentMetainfo.parse(data: data)
        }
        // Hold security-scoped access to a custom download folder for
        // the engine's lifetime (same pattern as player/QuickLook).
        DownloadManager.shared.beginAccessForFile()
        let folder = DownloadManager.shared.currentDownloadFolderURL()
        let id = record.id
        let engine = TorrentEngine(record: record, metainfo: metainfo,
                                   saveFolder: folder, maxPeers: maxPeers) { [weak self] update in
            self?.apply(update, to: id)
        }
        engines[id] = engine
        if let index = records.firstIndex(where: { $0.id == id }) {
            records[index].state = .downloading
            records[index].errorMessage = nil
        }
        engine.start()
    }

    private func apply(_ update: TorrentEngineUpdate, to id: UUID) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        var record = records[index]
        record.state = update.state
        record.progress = update.progress
        record.downloadedBytes = update.downloadedBytes
        if update.totalSize > 0 { record.totalSize = update.totalSize }
        if update.fileCount > 0 { record.fileCount = update.fileCount }
        if let name = update.name, !name.isEmpty { record.name = name }
        record.downloadSpeed = update.speed
        record.peerCount = update.peerCount
        record.statusText = update.statusText
        record.errorMessage = update.errorMessage
        if let savePath = update.savePath { record.savePath = savePath }
        if update.state == .completed {
            record.completedDate = Date()
            record.downloadSpeed = 0
            engines.removeValue(forKey: id)
        }
        if update.state == .failed {
            record.downloadSpeed = 0
            engines.removeValue(forKey: id)
        }
        records[index] = record
        save(force: update.state == .completed || update.state == .failed)
    }

    /// Add a magnet link and start downloading. Returns false only if
    /// it doesn't parse; duplicates count as success (already added).
    @discardableResult
    func addMagnet(_ raw: String) -> Bool {
        guard let magnet = MagnetLink.parse(raw) else { return false }
        if let existing = records.first(where: { $0.infoHash == magnet.infoHash }) {
            if existing.state == .paused || existing.state == .failed {
                togglePaused(existing)
            }
            return true
        }
        let record = TorrentRecord(
            id: UUID(),
            name: magnet.displayName ?? "Magnet \(String(magnet.infoHash.prefix(8)))…",
            infoHash: magnet.infoHash,
            totalSize: 0,
            fileCount: 0,
            source: "magnet",
            magnetURI: magnet.uri,
            torrentFileName: nil,
            addedDate: Date(),
            state: .queued,
            progress: 0,
            trackers: magnet.trackers.isEmpty ? nil : magnet.trackers
        )
        records.insert(record, at: 0)
        save(force: true)
        startEngine(record)
        return true
    }

    /// Import a .torrent file (copied into Documents/Torrents) and
    /// start downloading. Returns an error message, or nil on success.
    func importTorrentFile(at url: URL) -> String? {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            return "Couldn't read that file."
        }
        guard let metainfo = TorrentMetainfo.parse(data: data) else {
            return "That doesn't look like a valid .torrent file."
        }
        if metainfo.pieceHashes.isEmpty {
            return "That torrent has no v1 pieces (BitTorrent v2-only isn't supported yet)."
        }
        if let existing = records.first(where: { $0.infoHash == metainfo.infoHash }) {
            if existing.state == .paused || existing.state == .failed {
                togglePaused(existing)
            }
            return nil
        }
        let fileName = metainfo.infoHash + ".torrent"
        let destination = Self.torrentsFolderURL.appendingPathComponent(fileName)
        do {
            try data.write(to: destination, options: .atomic)
        } catch {
            return "Couldn't save the .torrent file."
        }
        let record = TorrentRecord(
            id: UUID(),
            name: metainfo.name,
            infoHash: metainfo.infoHash,
            totalSize: metainfo.totalSize,
            fileCount: metainfo.fileCount,
            source: "file",
            magnetURI: nil,
            torrentFileName: fileName,
            addedDate: Date(),
            state: .queued,
            progress: 0,
            trackers: metainfo.trackers.isEmpty ? nil : metainfo.trackers
        )
        records.insert(record, at: 0)
        save(force: true)
        startEngine(record)
        return nil
    }

    func togglePaused(_ record: TorrentRecord) {
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { return }
        switch records[index].state {
        case .downloading, .queued:
            engines[record.id]?.stop(paused: true)
            engines.removeValue(forKey: record.id)
            records[index].state = .paused
            records[index].downloadSpeed = 0
            records[index].peerCount = 0
            records[index].statusText = "Paused"
        case .paused, .failed:
            records[index].state = .queued
            records[index].errorMessage = nil
            save(force: true)
            startEngine(records[index])
            return
        case .completed:
            return
        }
        save(force: true)
    }

    func delete(_ record: TorrentRecord, deleteFiles: Bool = false) {
        engines[record.id]?.stop(paused: true)
        engines.removeValue(forKey: record.id)
        if let fileName = record.torrentFileName {
            try? FileManager.default.removeItem(
                at: Self.torrentsFolderURL.appendingPathComponent(fileName))
        }
        if deleteFiles, let savePath = record.savePath {
            DownloadManager.shared.withSecurityAccess {
                try? FileManager.default.removeItem(atPath: savePath)
            }
        }
        records.removeAll { $0.id == record.id }
        save(force: true)
    }
}
