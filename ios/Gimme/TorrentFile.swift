import Foundation
import CryptoKit

/// Torrent queue + parsing. NOTE: this is the queue/parsing stage only —
/// there is no BitTorrent engine yet (LibTorrent-Swift has no SPM package;
/// integrating it as an Xcode subproject is a later CI stage). Nothing here
/// pretends to download: records sit queued/paused at 0% until the engine
/// lands.

// MARK: - Bencode

private enum BValue {
    case int(Int64)
    case bytes(Data)
    case list([BNode])
    case dict([(String, BNode)])

    var string: String? {
        if case .bytes(let data) = self { return String(data: data, encoding: .utf8) }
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
private struct BNode {
    let value: BValue
    let range: Range<Int>
}

private struct BencodeParser {
    let data: Data
    var index = 0

    mutating func parse() -> BNode? {
        guard let node = parseValue(), index == data.count else { return nil }
        return node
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
    let name: String
    let totalSize: Int64
    let fileCount: Int
    let announce: String?
    let infoHash: String

    static func parse(data: Data) -> TorrentMetainfo? {
        var parser = BencodeParser(data: data)
        guard let root = parser.parse(),
              let info = root.value.value(forKey: "info") else { return nil }

        let name = info.value.value(forKey: "name.utf-8")?.value.string
            ?? info.value.value(forKey: "name")?.value.string
            ?? "Unnamed torrent"

        var totalSize: Int64 = 0
        var fileCount = 1
        if let filesNode = info.value.value(forKey: "files"),
           case .list(let files) = filesNode.value {
            fileCount = files.count
            for file in files {
                totalSize += file.value.value(forKey: "length")?.value.intValue ?? 0
            }
        } else {
            totalSize = info.value.value(forKey: "length")?.value.intValue ?? 0
        }

        let announce = root.value.value(forKey: "announce")?.value.string
        let infoBytes = data[info.range]
        let digest = Insecure.SHA1.hash(data: infoBytes)
        let infoHash = digest.map { String(format: "%02x", $0) }.joined()

        return TorrentMetainfo(name: name, totalSize: totalSize,
                               fileCount: fileCount, announce: announce,
                               infoHash: infoHash)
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
    case paused

    var label: String {
        switch self {
        case .queued: return "Queued"
        case .paused: return "Paused"
        }
    }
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
    /// Always 0 until the engine stage lands. Stored so the engine can
    /// pick records up without a schema change.
    var progress: Double
}

final class TorrentManager: ObservableObject {
    static let shared = TorrentManager()

    @Published private(set) var records: [TorrentRecord] = []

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
            records = decoded
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: Self.recordsURL, options: .atomic)
    }

    /// Queue a magnet link. Returns false only if it doesn't parse;
    /// duplicates count as success (already queued).
    @discardableResult
    func addMagnet(_ raw: String) -> Bool {
        guard let magnet = MagnetLink.parse(raw) else { return false }
        if records.contains(where: { $0.infoHash == magnet.infoHash }) {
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
            progress: 0
        )
        records.insert(record, at: 0)
        save()
        return true
    }

    /// Import a .torrent file (copied into Documents/Torrents).
    /// Returns an error message, or nil on success.
    func importTorrentFile(at url: URL) -> String? {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            return "Couldn't read that file."
        }
        guard let metainfo = TorrentMetainfo.parse(data: data) else {
            return "That doesn't look like a valid .torrent file."
        }
        if records.contains(where: { $0.infoHash == metainfo.infoHash }) {
            return nil // already queued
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
            progress: 0
        )
        records.insert(record, at: 0)
        save()
        return nil
    }

    func togglePaused(_ record: TorrentRecord) {
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { return }
        records[index].state = records[index].state == .queued ? .paused : .queued
        save()
    }

    func delete(_ record: TorrentRecord) {
        if let fileName = record.torrentFileName {
            try? FileManager.default.removeItem(
                at: Self.torrentsFolderURL.appendingPathComponent(fileName))
        }
        records.removeAll { $0.id == record.id }
        save()
    }
}
