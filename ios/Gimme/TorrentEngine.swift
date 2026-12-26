import Foundation
import CryptoKit
import Network
import UIKit
import UserNotifications

/// Gimme's own BitTorrent engine (BEP 3/5/9/10/11/15), pure Swift +
/// Network framework, no third-party code. TCP peer wire (no uTP/MSE),
/// HTTP + UDP trackers, DHT get_peers/announce, ut_metadata magnets,
/// ut_pex, rarest-first piece picking, SHA-1 verification of every
/// piece, multi-file storage, upload while downloading, stop on
/// completion. iOS suspends sockets in the background; resume
/// re-announces and re-checks pieces on disk, so nothing is lost.

struct TorrentEngineUpdate {
    var state: TorrentState
    var progress: Double
    var downloadedBytes: Int64
    var totalSize: Int64
    var fileCount: Int
    var name: String?
    var speed: Double
    var peerCount: Int
    var statusText: String
    var errorMessage: String?
    var savePath: String?
}

private let blockSize = 16 * 1024

private func sha1Data(_ data: Data) -> Data {
    Data(Insecure.SHA1.hash(data: data).map { $0 })
}

private func be32(_ value: UInt32) -> Data {
    Data([UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
          UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
}
private func readBE32(_ data: Data, at offset: Int) -> UInt32 {
    (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16)
        | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
}
private func hexData(_ hex: String) -> Data {
    var data = Data()
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
        if let byte = UInt8(hex[index..<next], radix: 16) { data.append(byte) }
        index = next
    }
    return data
}
private func benc(_ string: String) -> Data {
    let bytes = Data(string.utf8)
    return Data("\(bytes.count):".utf8) + bytes
}
private func bencInt(_ value: Int64) -> Data { Data("i\(value)e".utf8) }

// MARK: - Storage

private final class TorrentStorage {
    struct Entry {
        var components: [String]
        var length: Int64
        var offset: Int64
        var isPad: Bool
    }
    let baseURL: URL
    let entries: [Entry]
    let totalSize: Int64
    private var handles: [Int: FileHandle] = [:]

    init(baseURL: URL, metainfo: TorrentMetainfo) {
        self.baseURL = baseURL
        var offset: Int64 = 0
        var built: [Entry] = []
        for file in metainfo.files {
            built.append(Entry(components: file.components, length: file.length,
                               offset: offset, isPad: file.isPad))
            offset += file.length
        }
        entries = built
        totalSize = offset
    }

    private func url(for entry: Entry) -> URL {
        entry.components.reduce(baseURL) { $0.appendingPathComponent($1) }
    }

    /// Create/preallocate every file. Existing exact-size files are kept
    /// (resume); the piece check decides what is actually valid.
    func prepare() throws {
        let fm = FileManager.default
        for entry in entries where !entry.isPad {
            let fileURL = url(for: entry)
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            let size = (try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber
            if size?.int64Value != entry.length {
                if !fm.createFile(atPath: fileURL.path, contents: nil) {
                    throw NSError(domain: "GimmeTorrent", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Couldn't create \(entry.components.last ?? "file")"])
                }
                let handle = try FileHandle(forWritingTo: fileURL)
                try handle.truncate(atOffset: UInt64(max(0, entry.length)))
                try handle.close()
            }
        }
    }

    private func handle(for index: Int, writing: Bool) throws -> FileHandle {
        if let existing = handles[index] { return existing }
        let fileURL = url(for: entries[index])
        let handle = writing ? try FileHandle(forUpdating: fileURL)
                             : try FileHandle(forReadingFrom: fileURL)
        handles[index] = handle
        return handle
    }

    func write(globalOffset: Int64, data: Data) throws {
        var remaining = data
        var position = globalOffset
        while !remaining.isEmpty {
            guard let index = entries.firstIndex(where: {
                position >= $0.offset && position < $0.offset + $0.length
            }) else { return }
            let entry = entries[index]
            let local = position - entry.offset
            let take = min(Int64(remaining.count), entry.length - local)
            if !entry.isPad {
                let handle = try handle(for: index, writing: true)
                try handle.seek(toOffset: UInt64(local))
                try handle.write(contentsOf: remaining.prefix(Int(take)))
            }
            remaining = remaining.dropFirst(Int(take))
            position += take
        }
    }

    func read(globalOffset: Int64, length: Int) -> Data? {
        var output = Data()
        var position = globalOffset
        while output.count < length {
            guard let index = entries.firstIndex(where: {
                position >= $0.offset && position < $0.offset + $0.length
            }) else { return nil }
            let entry = entries[index]
            let local = position - entry.offset
            let take = min(Int64(length - output.count), entry.length - local)
            if entry.isPad {
                output.append(Data(count: Int(take)))
            } else {
                guard let handle = try? handle(for: index, writing: false),
                      (try? handle.seek(toOffset: UInt64(local))) != nil,
                      let chunk = try? handle.read(upToCount: Int(take)),
                      chunk.count == Int(take) else { return nil }
                output.append(chunk)
            }
            position += take
        }
        return output
    }

    func close() {
        for handle in handles.values { try? handle.synchronize(); try? handle.close() }
        handles.removeAll()
    }
}

// MARK: - Peer

private final class TorrentPeer {
    let id = UUID()
    let connection: NWConnection
    let endpointKey: String
    var buffer = Data()
    var handshakeDone = false
    var peerID: Data?
    var supportsExtensions = false
    var bitfield: [Bool] = []
    var peerChoking = true
    var peerInterested = false
    var weInterested = false
    var weChoking = true
    var outstanding = 0
    var metadataID: UInt8?
    var pexID: UInt8?
    var metadataSize: Int?
    var metadataRequested: Set<Int> = []
    var lastSeen = Date()
    var connectedAt = Date()
    var uploadedTo: Int64 = 0
    var downloadedFrom: Int64 = 0
    var pexSent: Set<String> = []
    var dead = false

    init(connection: NWConnection, endpointKey: String) {
        self.connection = connection
        self.endpointKey = endpointKey
    }
}

private struct BlockKey: Hashable {
    var piece: Int
    var begin: Int
}

// MARK: - Engine

final class TorrentEngine {
    private let recordID: UUID
    private let infoHashHex: String
    private let infoHash: Data
    private var metainfo: TorrentMetainfo?
    private var trackers: [String]
    private let magnetTrackers: Bool
    private let saveFolder: URL
    private var existingSavePath: String?
    private let maxPeers: Int
    private let onUpdate: (TorrentEngineUpdate) -> Void

    private let queue = DispatchQueue(label: "com.lazurass.gimme.torrent", qos: .utility)
    private var stopped = false
    private var peerID: Data
    private var storage: TorrentStorage?
    private var saveURL: URL?
    private var have: [Bool] = []
    private var verifiedBytes: Int64 = 0
    private var peers: [UUID: TorrentPeer] = [:]
    private var knownEndpoints: Set<String> = []
    private var endpointQueue: [(String, UInt16)] = []
    private var pendingBlocks: [BlockKey: (peer: UUID, date: Date)] = [:]
    private var partialPieces: [Int: [Int: Data]] = [:]
    private var partialBytes: [Int: Int] = [:]
    private var listener: NWListener?
    private var listenPort: UInt16 = 6881
    private var timer: DispatchSourceTimer?
    private var lastAnnounce = Date.distantPast
    private var announceInterval: TimeInterval = 120
    private var lastDHT = Date.distantPast
    private var lastPeerConnect = Date.distantPast
    private var speedSamples: [(Date, Int64)] = []
    private var receivedBytes: Int64 = 0
    private var uploadedBytes: Int64 = 0
    private var statusText = "Starting…"
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var metadataPieces: [Int: Data] = [:]
    private var metadataTotal: Int?
    private var completedAnnounced = false
    private var dhtConnections: [String: NWConnection] = [:]
    private var dhtQueried: Set<String> = []
    private var dhtNodeID = Data((0..<20).map { _ in UInt8.random(in: 0...255) })
    private var lastUnchokeRotate = Date.distantPast
    private var lastPublish = Date.distantPast
    private var cachedAvailability: [Int] = []
    private var availabilityDate = Date.distantPast
    private var lastPEX = Date.distantPast

    private static let defaultTrackers = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://exodus.desync.com:6969/announce",
        "https://tracker.tamersunion.org:443/announce",
        "udp://open.demonii.com:1337/announce",
        "udp://tracker.openbittorrent.com:6969/announce",
        "udp://opentracker.i2p.rocks:6969/announce",
    ]

    init(record: TorrentRecord, metainfo: TorrentMetainfo?, saveFolder: URL,
         maxPeers: Int, onUpdate: @escaping (TorrentEngineUpdate) -> Void) {
        recordID = record.id
        infoHashHex = record.infoHash
        infoHash = hexData(record.infoHash)
        self.metainfo = metainfo
        magnetTrackers = record.source == "magnet"
        if let metainfo, !metainfo.trackers.isEmpty {
            trackers = metainfo.trackers
        } else if let stored = record.trackers, !stored.isEmpty {
            trackers = stored
        } else if metainfo?.isPrivate == true {
            trackers = []
        } else {
            trackers = Self.defaultTrackers
        }
        self.saveFolder = saveFolder
        existingSavePath = record.savePath
        self.maxPeers = maxPeers
        self.onUpdate = onUpdate
        var id = Data("-GM1000-".utf8)
        while id.count < 20 { id.append(UInt8.random(in: 48...122)) }
        peerID = id
    }

    func start() {
        queue.async { [weak self] in self?.begin() }
    }

    func stop(paused: Bool) {
        queue.async { [weak self] in self?.shutdown(paused: paused) }
    }

    // MARK: Lifecycle

    private func begin() {
        guard !stopped else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "GimmeTorrent") { [weak self] in
                guard let self else { return }
                UIApplication.shared.endBackgroundTask(self.backgroundTask)
                self.backgroundTask = .invalid
            }
        }
        startListener()
        if let metainfo {
            setupStorage(metainfo: metainfo)
            if stopped { return }
        } else {
            statusText = "Finding peers for metadata…"
        }
        queue.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self, !self.stopped else { return }
            self.announce(event: "started")
            self.runDHTIfAllowed()
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
        publish(force: true)
    }

    private func shutdown(paused: Bool) {
        guard !stopped else { return }
        if paused { announce(event: "stopped") }
        stopped = true
        timer?.cancel(); timer = nil
        listener?.cancel(); listener = nil
        for peer in peers.values { peer.connection.cancel() }
        peers.removeAll()
        for connection in dhtConnections.values { connection.cancel() }
        dhtConnections.removeAll()
        storage?.close()
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        let task = backgroundTask
        backgroundTask = .invalid
        if task != .invalid {
            DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(task) }
        }
    }

    private func fail(_ message: String) {
        statusText = message
        publish(state: .failed, error: message, force: true)
        shutdown(paused: false)
    }

    private func setupStorage(metainfo: TorrentMetainfo) {
        if metainfo.pieceLength <= 0 || metainfo.pieceHashes.isEmpty || metainfo.totalSize <= 0 {
            fail("Unsupported torrent (no v1 pieces).")
            return
        }
        let fm = FileManager.default
        let isMulti = metainfo.files.count != 1 || metainfo.isMultiFile
        let safeName = TorrentMetainfo.sanitized(metainfo.name)
        var destination: URL
        if let existingSavePath, !existingSavePath.isEmpty {
            destination = URL(fileURLWithPath: existingSavePath)
        } else if isMulti {
            destination = uniqueURL(saveFolder.appendingPathComponent(safeName, isDirectory: true))
        } else {
            destination = uniqueURL(saveFolder.appendingPathComponent(safeName))
        }
        // Storage base: the folder holding the file(s).
        let base = destination.deletingLastPathComponent()
        var effective = metainfo
        if !isMulti {
            effective = metainfo.withSingleFileName(destination.lastPathComponent)
        }
        do {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            let store = TorrentStorage(baseURL: base, metainfo: effective)
            try store.prepare()
            storage = store
            saveURL = destination
            have = [Bool](repeating: false, count: metainfo.pieceHashes.count)
            statusText = "Checking existing pieces…"
            publish(force: true)
            checkExistingPieces(metainfo: metainfo)
        } catch {
            fail("Storage error: \(error.localizedDescription)")
        }
    }

    private func uniqueURL(_ url: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) { return url }
        let ext = url.pathExtension
        let stem = ext.isEmpty ? url.lastPathComponent
            : String(url.lastPathComponent.dropLast(ext.count + 1))
        for n in 1...999 {
            let name = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            let candidate = url.deletingLastPathComponent().appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return url
    }

    private func checkExistingPieces(metainfo: TorrentMetainfo) {
        guard let storage else { return }
        var verified: Int64 = 0
        for piece in 0..<metainfo.pieceHashes.count {
            let length = pieceLength(piece, metainfo: metainfo)
            guard length > 0,
                  let data = storage.read(globalOffset: Int64(piece) * Int64(metainfo.pieceLength),
                                          length: length),
                  sha1Data(data) == metainfo.pieceHashes[piece]
            else { continue }
            have[piece] = true
            verified += Int64(length)
        }
        verifiedBytes = verified
        statusText = isComplete ? "Complete" : "Finding peers…"
        if isComplete {
            finish()
        } else {
            publish(force: true)
        }
    }

    private var isComplete: Bool {
        !have.isEmpty && have.allSatisfy { $0 }
    }

    private func pieceLength(_ piece: Int, metainfo: TorrentMetainfo) -> Int {
        let start = Int64(piece) * Int64(metainfo.pieceLength)
        let remaining = metainfo.totalSize - start
        return Int(max(0, min(Int64(metainfo.pieceLength), remaining)))
    }

    private func finish() {
        guard !completedAnnounced else { return }
        completedAnnounced = true
        statusText = "Complete"
        announce(event: "completed")
        publish(state: .completed, force: true)
        notifyComplete()
        // Stop on completion (no seeding), per app policy.
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.shutdown(paused: false)
        }
    }

    private func notifyComplete() {
        let name = metainfo?.name ?? "Torrent"
        DispatchQueue.main.async {
            guard UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool ?? true
            else { return }
            let content = UNMutableNotificationContent()
            content.title = "Download complete"
            content.body = name
            content.sound = .default
            let request = UNNotificationRequest(identifier: "torrent-\(UUID().uuidString)",
                                                content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request)
        }
    }

    private func publish(state: TorrentState = .downloading, error: String? = nil, force: Bool = false) {
        let now = Date()
        if !force, now.timeIntervalSince(lastPublish) < 0.5 { return }
        lastPublish = now
        let total = metainfo?.totalSize ?? 0
        let update = TorrentEngineUpdate(
            state: state,
            progress: total > 0 ? Double(verifiedBytes) / Double(total) : 0,
            downloadedBytes: verifiedBytes,
            totalSize: total,
            fileCount: metainfo?.files.count ?? 0,
            name: metainfo?.name,
            speed: currentSpeed(),
            peerCount: peers.values.filter { $0.handshakeDone }.count,
            statusText: statusText,
            errorMessage: error,
            savePath: saveURL?.path)
        DispatchQueue.main.async { [onUpdate] in onUpdate(update) }
    }

    private func currentSpeed() -> Double {
        let now = Date()
        speedSamples.append((now, receivedBytes))
        speedSamples.removeAll { now.timeIntervalSince($0.0) > 5 }
        guard let first = speedSamples.first, speedSamples.count > 1 else { return 0 }
        let span = now.timeIntervalSince(first.0)
        guard span > 0.5 else { return 0 }
        return Double(receivedBytes - first.1) / span
    }

    // MARK: Tick / peer management

    private func tick() {
        guard !stopped, !isComplete else { return }
        let now = Date()
        // Drop stale peers.
        for peer in Array(peers.values) {
            if now.timeIntervalSince(peer.lastSeen) > 150
                || (!peer.handshakeDone && now.timeIntervalSince(peer.connectedAt) > 25) {
                disconnect(peer)
            } else if now.timeIntervalSince(peer.lastSeen) > 90 {
                send(peer, messageID: nil, payload: Data()) // keepalive
            }
        }
        // Expire pending blocks.
        for (key, pending) in pendingBlocks where now.timeIntervalSince(pending.date) > 30 {
            pendingBlocks.removeValue(forKey: key)
            peers[pending.peer]?.outstanding = max(0, (peers[pending.peer]?.outstanding ?? 1) - 1)
        }
        connectQueuedPeers()
        if now.timeIntervalSince(lastAnnounce) > max(60, announceInterval) {
            announce(event: nil)
        }
        if peers.count < 5, now.timeIntervalSince(lastDHT) > 90 {
            runDHTIfAllowed()
        }
        if now.timeIntervalSince(lastUnchokeRotate) > 10 {
            lastUnchokeRotate = now
            rotateUnchokes()
        }
        let sendPEXNow = now.timeIntervalSince(lastPEX) > 60
        if sendPEXNow { lastPEX = now }
        for peer in peers.values where peer.handshakeDone {
            requestMetadataIfNeeded(peer)
            pumpRequests(peer)
            if sendPEXNow { sendPEX(peer) }
        }
        if metainfo == nil {
            statusText = peers.isEmpty ? "Finding peers for metadata…"
                                       : "Fetching metadata from \(peers.count) peers…"
        } else if verifiedBytes == 0, peers.isEmpty {
            statusText = "Finding peers…"
        } else {
            statusText = "Downloading"
        }
        publish()
    }

    private func addEndpoints(_ endpoints: [(String, UInt16)]) {
        for (host, port) in endpoints where port != 0 {
            let key = "\(host):\(port)"
            if knownEndpoints.insert(key).inserted {
                endpointQueue.append((host, port))
            }
        }
        connectQueuedPeers()
    }

    private func connectQueuedPeers() {
        while peers.count < maxPeers, !endpointQueue.isEmpty {
            let (host, port) = endpointQueue.removeFirst()
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { continue }
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let peer = TorrentPeer(connection: connection, endpointKey: "\(host):\(port)")
            peers[peer.id] = peer
            startPeer(peer)
        }
    }

    private func startListener() {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self, !self.stopped, self.peers.count < self.maxPeers else {
                    connection.cancel(); return
                }
                let key = "in-\(UUID().uuidString)"
                let peer = TorrentPeer(connection: connection, endpointKey: key)
                self.peers[peer.id] = peer
                self.startPeer(peer)
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .ready = state, let port = listener.port {
                    self?.listenPort = port.rawValue
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            listener = nil
        }
    }

    private func startPeer(_ peer: TorrentPeer) {
        peer.connection.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self, let peer else { return }
            switch state {
            case .ready:
                self.sendHandshake(peer)
                self.receive(peer)
            case .failed, .cancelled:
                self.disconnect(peer)
            default:
                break
            }
        }
        peer.connection.start(queue: queue)
    }

    private func disconnect(_ peer: TorrentPeer) {
        guard peers.removeValue(forKey: peer.id) != nil else { return }
        peer.dead = true
        peer.connection.cancel()
        for (key, pending) in pendingBlocks where pending.peer == peer.id {
            pendingBlocks.removeValue(forKey: key)
        }
        connectQueuedPeers()
    }

    private func receive(_ peer: TorrentPeer) {
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
            [weak self, weak peer] data, _, isComplete, error in
            guard let self, let peer, !peer.dead else { return }
            if let data, !data.isEmpty {
                peer.lastSeen = Date()
                peer.buffer.append(data)
                self.processBuffer(peer)
                if peer.dead { return }
            }
            if isComplete || error != nil {
                self.disconnect(peer)
                return
            }
            self.receive(peer)
        }
    }

    // MARK: Wire protocol

    private func sendRaw(_ peer: TorrentPeer, _ data: Data) {
        peer.connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private func send(_ peer: TorrentPeer, messageID: UInt8?, payload: Data) {
        guard let messageID else { sendRaw(peer, be32(0)); return }
        var data = be32(UInt32(payload.count + 1))
        data.append(messageID)
        data.append(payload)
        sendRaw(peer, data)
    }

    private func sendHandshake(_ peer: TorrentPeer) {
        var data = Data([19])
        data.append(Data("BitTorrent protocol".utf8))
        var reserved = Data(count: 8)
        reserved[5] |= 0x10 // BEP 10 extensions
        reserved[7] |= 0x01 // BEP 5 DHT
        data.append(reserved)
        data.append(infoHash)
        data.append(peerID)
        sendRaw(peer, data)
    }

    private func processBuffer(_ peer: TorrentPeer) {
        while !peer.dead {
            if !peer.handshakeDone {
                guard peer.buffer.count >= 68 else { return }
                let header = Data(peer.buffer.prefix(68))
                guard header[0] == 19,
                      String(data: header[1..<20], encoding: .ascii) == "BitTorrent protocol",
                      Data(header[28..<48]) == infoHash else {
                    disconnect(peer); return
                }
                let remoteID = Data(header[48..<68])
                if remoteID == peerID { disconnect(peer); return }
                peer.peerID = remoteID
                peer.supportsExtensions = (header[25] & 0x10) != 0
                peer.buffer = Data(peer.buffer.dropFirst(68))
                peer.handshakeDone = true
                peer.lastSeen = Date()
                if peer.supportsExtensions { sendExtendedHandshake(peer) }
                if metainfo != nil { sendBitfield(peer); updateInterest(peer) }
                continue
            }
            guard peer.buffer.count >= 4 else { return }
            let length = Int(readBE32(peer.buffer, at: 0))
            if length == 0 { peer.buffer = Data(peer.buffer.dropFirst(4)); continue }
            guard length <= 2 * 1024 * 1024 else { disconnect(peer); return }
            guard peer.buffer.count >= 4 + length else { return }
            let message = Data(peer.buffer[4..<(4 + length)])
            peer.buffer = Data(peer.buffer.dropFirst(4 + length))
            handleMessage(peer, message)
        }
    }

    private func sendBitfield(_ peer: TorrentPeer) {
        guard !have.isEmpty else { return }
        var bytes = Data(count: (have.count + 7) / 8)
        for (index, owned) in have.enumerated() where owned {
            bytes[index / 8] |= UInt8(0x80 >> (index % 8))
        }
        send(peer, messageID: 5, payload: bytes)
    }

    private func updateInterest(_ peer: TorrentPeer) {
        guard metainfo != nil else { return }
        let wants = peer.bitfield.enumerated().contains {
            $0.offset < have.count && $0.element && !have[$0.offset]
        }
        if wants != peer.weInterested {
            peer.weInterested = wants
            send(peer, messageID: wants ? 2 : 3, payload: Data())
        }
    }

    private func handleMessage(_ peer: TorrentPeer, _ message: Data) {
        guard let id = message.first else { return }
        let payload = Data(message.dropFirst())
        switch id {
        case 0: // choke
            peer.peerChoking = true
            for (key, pending) in pendingBlocks where pending.peer == peer.id {
                pendingBlocks.removeValue(forKey: key)
            }
            peer.outstanding = 0
        case 1: // unchoke
            peer.peerChoking = false
            pumpRequests(peer)
        case 2:
            peer.peerInterested = true
            rotateUnchokes()
        case 3:
            peer.peerInterested = false
        case 4: // have
            guard payload.count >= 4 else { return }
            let piece = Int(readBE32(payload, at: 0))
            ensureBitfield(peer, piece: piece)
            if piece < peer.bitfield.count { peer.bitfield[piece] = true }
            updateInterest(peer)
            pumpRequests(peer)
        case 5: // bitfield
            var bits: [Bool] = []
            for byte in payload {
                for shift in stride(from: 7, through: 0, by: -1) {
                    bits.append((byte >> shift) & 1 == 1)
                }
            }
            peer.bitfield = bits
            updateInterest(peer)
            pumpRequests(peer)
        case 6: // request (upload)
            guard payload.count >= 12 else { return }
            serveRequest(peer, piece: Int(readBE32(payload, at: 0)),
                         begin: Int(readBE32(payload, at: 4)),
                         length: Int(readBE32(payload, at: 8)))
        case 7: // piece
            guard payload.count >= 8 else { return }
            receiveBlock(peer, piece: Int(readBE32(payload, at: 0)),
                         begin: Int(readBE32(payload, at: 4)),
                         block: Data(payload.dropFirst(8)))
        case 8: // cancel: nothing queued server-side, ignore
            break
        case 9: // DHT port
            break
        case 20: // extended
            handleExtended(peer, payload)
        default:
            break
        }
    }

    private func ensureBitfield(_ peer: TorrentPeer, piece: Int) {
        let needed = max(piece + 1, have.count)
        if peer.bitfield.count < needed {
            peer.bitfield += [Bool](repeating: false, count: needed - peer.bitfield.count)
        }
    }

    private func rotateUnchokes() {
        let interested = peers.values.filter { $0.handshakeDone && $0.peerInterested }
        let sorted = interested.sorted { $0.downloadedFrom > $1.downloadedFrom }
        for (index, peer) in sorted.enumerated() {
            let shouldUnchoke = index < 4
            if shouldUnchoke == peer.weChoking {
                peer.weChoking = !shouldUnchoke
                send(peer, messageID: shouldUnchoke ? 1 : 0, payload: Data())
            }
        }
    }

    private func serveRequest(_ peer: TorrentPeer, piece: Int, begin: Int, length: Int) {
        guard !peer.weChoking, let metainfo, let storage,
              piece >= 0, piece < have.count, have[piece],
              begin >= 0, length > 0, length <= 128 * 1024,
              begin + length <= pieceLength(piece, metainfo: metainfo),
              let data = storage.read(
                globalOffset: Int64(piece) * Int64(metainfo.pieceLength) + Int64(begin),
                length: length) else { return }
        var payload = be32(UInt32(piece)) + be32(UInt32(begin))
        payload.append(data)
        send(peer, messageID: 7, payload: payload)
        peer.uploadedTo += Int64(length)
        uploadedBytes += Int64(length)
    }

    // MARK: Piece picking / download

    private func pumpRequests(_ peer: TorrentPeer) {
        guard let metainfo, peer.handshakeDone, !peer.peerChoking, !isComplete else { return }
        updateInterest(peer)
        let pipeline = 8
        while peer.outstanding < pipeline {
            guard let block = nextBlock(for: peer, metainfo: metainfo) else { return }
            pendingBlocks[block] = (peer.id, Date())
            peer.outstanding += 1
            let length = min(blockSize, pieceLength(block.piece, metainfo: metainfo) - block.begin)
            let payload = be32(UInt32(block.piece)) + be32(UInt32(block.begin)) + be32(UInt32(length))
            send(peer, messageID: 6, payload: payload)
        }
    }

    private func nextBlock(for peer: TorrentPeer, metainfo: TorrentMetainfo) -> BlockKey? {
        // Rarest-first across connected peers (cached: recomputing per
        // block is O(peers x pieces) and would lag big torrents).
        if cachedAvailability.count != have.count
            || Date().timeIntervalSince(availabilityDate) > 2 {
            var counts = [Int](repeating: 0, count: have.count)
            for other in peers.values where other.handshakeDone {
                for (index, owned) in other.bitfield.enumerated()
                where owned && index < have.count {
                    counts[index] += 1
                }
            }
            cachedAvailability = counts
            availabilityDate = Date()
        }
        let availability = cachedAvailability
        let endgame = verifiedBytes > Int64(Double(metainfo.totalSize) * 0.95)
        var candidates: [Int] = []
        for piece in 0..<have.count where !have[piece] {
            guard piece < peer.bitfield.count, peer.bitfield[piece] else { continue }
            candidates.append(piece)
        }
        candidates.sort {
            if availability[$0] != availability[$1] { return availability[$0] < availability[$1] }
            return $0 < $1
        }
        for piece in candidates {
            let length = pieceLength(piece, metainfo: metainfo)
            var begin = 0
            while begin < length {
                let key = BlockKey(piece: piece, begin: begin)
                let alreadyHave = partialPieces[piece]?[begin] != nil
                let pending = pendingBlocks[key] != nil
                if !alreadyHave && (!pending || endgame) {
                    return key
                }
                begin += blockSize
            }
        }
        return nil
    }

    private func receiveBlock(_ peer: TorrentPeer, piece: Int, begin: Int, block: Data) {
        guard let metainfo, piece >= 0, piece < have.count, !have[piece],
              begin >= 0, begin % blockSize == 0,
              begin + block.count <= pieceLength(piece, metainfo: metainfo),
              !block.isEmpty else { return }
        let key = BlockKey(piece: piece, begin: begin)
        if pendingBlocks[key]?.peer == peer.id {
            pendingBlocks.removeValue(forKey: key)
            peer.outstanding = max(0, peer.outstanding - 1)
        }
        receivedBytes += Int64(block.count)
        peer.downloadedFrom += Int64(block.count)
        if partialPieces[piece]?[begin] == nil {
            partialPieces[piece, default: [:]][begin] = block
            partialBytes[piece, default: 0] += block.count
        }
        let length = pieceLength(piece, metainfo: metainfo)
        if (partialBytes[piece] ?? 0) >= length {
            assemblePiece(piece, metainfo: metainfo)
        }
        pumpRequests(peer)
        publish()
    }

    private func assemblePiece(_ piece: Int, metainfo: TorrentMetainfo) {
        let length = pieceLength(piece, metainfo: metainfo)
        var data = Data()
        var begin = 0
        while begin < length {
            guard let block = partialPieces[piece]?[begin] else { return }
            data.append(block)
            begin += block.count
        }
        partialPieces.removeValue(forKey: piece)
        partialBytes.removeValue(forKey: piece)
        for (key, pending) in pendingBlocks where key.piece == piece {
            pendingBlocks.removeValue(forKey: key)
            if let other = peers[pending.peer] {
                other.outstanding = max(0, other.outstanding - 1)
                let cancel = be32(UInt32(key.piece)) + be32(UInt32(key.begin))
                    + be32(UInt32(blockSize))
                send(other, messageID: 8, payload: cancel)
            }
        }
        guard data.count == length,
              sha1Data(data) == metainfo.pieceHashes[piece],
              let storage else {
            return // bad piece: discard, blocks get re-requested
        }
        do {
            try storage.write(globalOffset: Int64(piece) * Int64(metainfo.pieceLength), data: data)
        } catch {
            fail("Write failed (disk full?): \(error.localizedDescription)")
            return
        }
        have[piece] = true
        verifiedBytes += Int64(length)
        for peer in peers.values where peer.handshakeDone {
            send(peer, messageID: 4, payload: be32(UInt32(piece)))
            updateInterest(peer)
        }
        if isComplete {
            finish()
        } else {
            publish()
        }
    }

    // MARK: BEP 10 / 9 / 11 extensions

    private func sendExtendedHandshake(_ peer: TorrentPeer) {
        var dict = Data("d1:md11:ut_metadatai1e6:ut_pexi2ee".utf8)
        if let metainfo {
            dict.append(benc("metadata_size"))
            dict.append(bencInt(Int64(metainfo.infoBytes.count)))
        }
        dict.append(benc("reqq")); dict.append(bencInt(250))
        dict.append(benc("v")); dict.append(benc("Gimme 1.0"))
        dict.append(Data("e".utf8))
        var payload = Data([0])
        payload.append(dict)
        send(peer, messageID: 20, payload: payload)
    }

    private func handleExtended(_ peer: TorrentPeer, _ payload: Data) {
        guard let extID = payload.first else { return }
        let body = Data(payload.dropFirst())
        if extID == 0 {
            var parser = BencodeParser(data: body)
            guard let root = parser.parsePrefix(),
                  let m = root.value.value(forKey: "m") else { return }
            if let value = m.value.value(forKey: "ut_metadata")?.value.intValue {
                peer.metadataID = UInt8(clamping: value)
            }
            if let value = m.value.value(forKey: "ut_pex")?.value.intValue {
                peer.pexID = UInt8(clamping: value)
            }
            if let size = root.value.value(forKey: "metadata_size")?.value.intValue, size > 0 {
                peer.metadataSize = Int(size)
            }
            requestMetadataIfNeeded(peer)
            sendPEX(peer)
            return
        }
        if extID == 1 { // our ut_metadata id
            handleMetadataMessage(peer, body)
        } else if extID == 2 { // our ut_pex id
            handlePEX(body)
        }
    }

    private func requestMetadataIfNeeded(_ peer: TorrentPeer) {
        guard metainfo == nil, let extID = peer.metadataID,
              let size = peer.metadataSize, size > 0, size <= 16 * 1024 * 1024
        else { return }
        if metadataTotal == nil { metadataTotal = size }
        guard metadataTotal == size, peer.metadataRequested.count < 4 else { return }
        let pieceCount = (size + blockSize - 1) / blockSize
        for piece in 0..<pieceCount
        where metadataPieces[piece] == nil && !peer.metadataRequested.contains(piece) {
            peer.metadataRequested.insert(piece)
            var dict = Data("d8:msg_typei0e5:piecei\(piece)ee".utf8)
            var payload = Data([extID])
            payload.append(dict)
            dict = payload
            send(peer, messageID: 20, payload: dict)
            if peer.metadataRequested.count >= 4 { break }
        }
    }

    private func handleMetadataMessage(_ peer: TorrentPeer, _ body: Data) {
        var parser = BencodeParser(data: body)
        guard let root = parser.parsePrefix() else { return }
        let dictEnd = root.range.upperBound
        guard let msgType = root.value.value(forKey: "msg_type")?.value.intValue,
              let piece = root.value.value(forKey: "piece")?.value.intValue else { return }
        peer.metadataRequested.remove(Int(piece))
        if msgType == 2 { return } // reject
        guard msgType == 1, metainfo == nil else { return }
        if let total = root.value.value(forKey: "total_size")?.value.intValue {
            if metadataTotal == nil { metadataTotal = Int(total) }
            guard metadataTotal == Int(total) else { return }
        }
        guard let total = metadataTotal, total > 0, total <= 16 * 1024 * 1024 else { return }
        let pieceData = Data(body[dictEnd...])
        let expected = min(blockSize, total - Int(piece) * blockSize)
        guard piece >= 0, expected > 0, pieceData.count == expected else { return }
        metadataPieces[Int(piece)] = pieceData
        let pieceCount = (total + blockSize - 1) / blockSize
        if metadataPieces.count == pieceCount {
            var info = Data()
            for index in 0..<pieceCount {
                guard let chunk = metadataPieces[index] else { return }
                info.append(chunk)
            }
            guard sha1Data(info) == infoHash,
                  let parsed = TorrentMetainfo.parse(infoBytes: info, trackers: trackers)
            else {
                metadataPieces.removeAll()
                return
            }
            metainfo = parsed
            if !parsed.trackers.isEmpty { trackers = parsed.trackers }
            setupStorage(metainfo: parsed)
            if stopped { return }
            for other in peers.values where other.handshakeDone {
                if other.supportsExtensions { sendExtendedHandshake(other) }
                sendBitfield(other)
                updateInterest(other)
                pumpRequests(other)
            }
            announce(event: nil)
            publish(force: true)
        } else {
            requestMetadataIfNeeded(peer)
        }
    }

    private func sendPEX(_ peer: TorrentPeer) {
        guard let extID = peer.pexID, metainfo?.isPrivate != true else { return }
        let fresh = knownEndpoints.subtracting(peer.pexSent).prefix(50)
        guard !fresh.isEmpty else { return }
        var added = Data()
        for key in fresh {
            let parts = key.split(separator: ":")
            guard parts.count == 2, let port = UInt16(parts[1]) else { continue }
            let octets = parts[0].split(separator: ".").compactMap { UInt8($0) }
            guard octets.count == 4 else { continue }
            added.append(contentsOf: octets)
            added.append(UInt8(port >> 8)); added.append(UInt8(port & 0xFF))
            peer.pexSent.insert(key)
        }
        guard !added.isEmpty else { return }
        var dict = Data("d5:added".utf8)
        dict.append(Data("\(added.count):".utf8)); dict.append(added)
        dict.append(Data("e".utf8))
        var payload = Data([extID]); payload.append(dict)
        send(peer, messageID: 20, payload: payload)
    }

    private func handlePEX(_ body: Data) {
        guard metainfo?.isPrivate != true else { return }
        var parser = BencodeParser(data: body)
        guard let root = parser.parsePrefix(),
              let added = root.value.value(forKey: "added")?.value.bytesValue else { return }
        addEndpoints(Self.compactPeers(added))
    }

    static func compactPeers(_ data: Data) -> [(String, UInt16)] {
        var peers: [(String, UInt16)] = []
        var offset = 0
        while offset + 6 <= data.count {
            let host = "\(data[offset]).\(data[offset + 1]).\(data[offset + 2]).\(data[offset + 3])"
            let port = (UInt16(data[offset + 4]) << 8) | UInt16(data[offset + 5])
            if host != "0.0.0.0" { peers.append((host, port)) }
            offset += 6
        }
        return peers
    }

    // MARK: Trackers

    private func announce(event: String?) {
        lastAnnounce = Date()
        let left = max(0, (metainfo?.totalSize ?? 0) - verifiedBytes)
        for tracker in trackers {
            if tracker.hasPrefix("udp://") {
                announceUDP(tracker, event: event, left: left)
            } else if tracker.hasPrefix("http://") || tracker.hasPrefix("https://") {
                announceHTTP(tracker, event: event, left: left)
            }
        }
    }

    private func percentEncodeBytes(_ data: Data) -> String {
        data.map { byte in
            let scalar = UnicodeScalar(byte)
            if CharacterSet.alphanumerics.contains(scalar)
                || "-_.~".unicodeScalars.contains(scalar) {
                return String(scalar)
            }
            return String(format: "%%%02X", byte)
        }.joined()
    }

    private func announceHTTP(_ tracker: String, event: String?, left: Int64) {
        var query = "info_hash=\(percentEncodeBytes(infoHash))"
        query += "&peer_id=\(percentEncodeBytes(peerID))"
        query += "&port=\(listenPort)&uploaded=\(uploadedBytes)"
        query += "&downloaded=\(verifiedBytes)&left=\(left)&compact=1&numwant=200"
        if let event { query += "&event=\(event)" }
        let separator = tracker.contains("?") ? "&" : "?"
        guard let url = URL(string: tracker + separator + query) else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Gimme/1.0", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let self, let data else { return }
            self.queue.async {
                guard !self.stopped else { return }
                var parser = BencodeParser(data: data)
                guard let root = parser.parse() else { return }
                if let interval = root.value.value(forKey: "interval")?.value.intValue, interval > 0 {
                    self.announceInterval = TimeInterval(interval)
                }
                if let peersNode = root.value.value(forKey: "peers") {
                    if let compact = peersNode.value.bytesValue {
                        self.addEndpoints(Self.compactPeers(compact))
                    } else if case .list(let list) = peersNode.value {
                        var endpoints: [(String, UInt16)] = []
                        for item in list {
                            if let ip = item.value.value(forKey: "ip")?.value.string,
                               let port = item.value.value(forKey: "port")?.value.intValue {
                                endpoints.append((ip, UInt16(clamping: port)))
                            }
                        }
                        self.addEndpoints(endpoints)
                    }
                }
                if let peers6 = root.value.value(forKey: "peers6")?.value.bytesValue {
                    self.addEndpoints(Self.compactPeers6(peers6))
                }
            }
        }.resume()
    }

    static func compactPeers6(_ data: Data) -> [(String, UInt16)] {
        var peers: [(String, UInt16)] = []
        var offset = 0
        while offset + 18 <= data.count {
            var groups: [String] = []
            for group in 0..<8 {
                let value = (UInt16(data[offset + group * 2]) << 8)
                    | UInt16(data[offset + group * 2 + 1])
                groups.append(String(value, radix: 16))
            }
            let port = (UInt16(data[offset + 16]) << 8) | UInt16(data[offset + 17])
            peers.append((groups.joined(separator: ":"), port))
            offset += 18
        }
        return peers
    }

    private func announceUDP(_ tracker: String, event: String?, left: Int64) {
        guard let url = URL(string: tracker), let host = url.host else { return }
        let port = UInt16(clamping: url.port ?? 80)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
        let transaction = UInt32.random(in: 0...UInt32.max)
        var stage = 0 // 0 connect, 1 announce
        var connectionID: UInt64 = 0
        let eventCode: UInt32 = event == "completed" ? 1 : event == "started" ? 2 : event == "stopped" ? 3 : 0
        let downloaded = verifiedBytes
        let uploaded = uploadedBytes
        let listen = listenPort
        let hash = infoHash
        let pid = peerID

        func sendAnnounce() {
            var packet = Data()
            packet.append(be64(connectionID))
            packet.append(be32(1)); packet.append(be32(transaction))
            packet.append(hash); packet.append(pid)
            packet.append(be64(UInt64(max(0, downloaded))))
            packet.append(be64(UInt64(max(0, left))))
            packet.append(be64(UInt64(max(0, uploaded))))
            packet.append(be32(eventCode))
            packet.append(be32(0)) // IP
            packet.append(be32(UInt32.random(in: 0...UInt32.max))) // key
            packet.append(be32(UInt32(bitPattern: -1))) // numwant
            packet.append(UInt8(listen >> 8)); packet.append(UInt8(listen & 0xFF))
            connection.send(content: packet, completion: .contentProcessed { _ in })
        }
        func receive() {
            connection.receiveMessage { [weak self] data, _, _, error in
                guard let self, let data, error == nil else { connection.cancel(); return }
                self.queue.async {
                    guard data.count >= 8 else { connection.cancel(); return }
                    let action = readBE32(data, at: 0)
                    let responseTransaction = readBE32(data, at: 4)
                    guard responseTransaction == transaction else { connection.cancel(); return }
                    if action == 3 { connection.cancel(); return } // error
                    if stage == 0, action == 0, data.count >= 16 {
                        connectionID = readBE64(data, at: 8)
                        stage = 1
                        sendAnnounce()
                        receive()
                    } else if stage == 1, action == 1, data.count >= 20 {
                        let interval = readBE32(data, at: 8)
                        if interval > 0 { self.announceInterval = TimeInterval(interval) }
                        self.addEndpoints(Self.compactPeers(Data(data.dropFirst(20))))
                        connection.cancel()
                    } else {
                        connection.cancel()
                    }
                }
            }
        }
        connection.stateUpdateHandler = { state in
            if case .ready = state {
                var packet = be64(0x41727101980)
                packet.append(be32(0)); packet.append(be32(transaction))
                connection.send(content: packet, completion: .contentProcessed { _ in })
                receive()
            } else if case .failed = state {
                connection.cancel()
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 20) { connection.cancel() }
    }

    // MARK: DHT (BEP 5)

    private func runDHTIfAllowed() {
        guard metainfo?.isPrivate != true else { return }
        lastDHT = Date()
        dhtQueried.removeAll()
        let bootstraps = ["router.bittorrent.com", "router.utorrent.com",
                          "dht.transmissionbt.com", "router.bitcomet.com"]
        for host in bootstraps {
            dhtQuery(host: host, port: 6881, announceToken: nil)
        }
    }

    private func dhtQuery(host: String, port: UInt16, announceToken: Data?) {
        let key = "\(host):\(port)"
        if announceToken == nil {
            guard dhtQueried.insert(key).inserted, dhtQueried.count <= 64 else { return }
        }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
        dhtConnections[key] = connection
        let transaction = String(format: "%04x", UInt16.random(in: 0...UInt16.max))
        var packet = Data("d1:ad2:id20:".utf8)
        packet.append(dhtNodeID)
        if let announceToken {
            packet.append(Data("12:implied_porti1e9:info_hash20:".utf8))
            packet.append(infoHash)
            packet.append(Data("4:porti\(listenPort)e5:token".utf8))
            packet.append(Data("\(announceToken.count):".utf8))
            packet.append(announceToken)
            packet.append(Data("e1:q13:announce_peer1:t".utf8))
        } else {
            packet.append(Data("9:info_hash20:".utf8))
            packet.append(infoHash)
            packet.append(Data("e1:q9:get_peers1:t".utf8))
        }
        packet.append(Data("\(transaction.count):\(transaction)1:y1:qe".utf8))

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state {
                connection.send(content: packet, completion: .contentProcessed { _ in })
                connection.receiveMessage { [weak self] data, _, _, _ in
                    guard let self, let data else { return }
                    self.queue.async { self.handleDHTResponse(data, fromHost: host, port: port) }
                }
            } else if case .failed = state {
                connection.cancel()
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in
            connection.cancel()
            self?.dhtConnections.removeValue(forKey: key)
        }
    }

    private func handleDHTResponse(_ data: Data, fromHost: String, port: UInt16) {
        guard !stopped else { return }
        var parser = BencodeParser(data: data)
        guard let root = parser.parse(),
              let response = root.value.value(forKey: "r") else { return }
        if let values = response.value.value(forKey: "values"),
           case .list(let list) = values.value {
            var endpoints: [(String, UInt16)] = []
            for item in list {
                if let compact = item.value.bytesValue {
                    endpoints += Self.compactPeers(compact)
                }
            }
            addEndpoints(endpoints)
        }
        if let token = response.value.value(forKey: "token")?.value.bytesValue {
            dhtQuery(host: fromHost, port: port, announceToken: token)
        }
        if let nodes = response.value.value(forKey: "nodes")?.value.bytesValue {
            var offset = 0
            var queried = 0
            while offset + 26 <= nodes.count, queried < 8 {
                let ip = "\(nodes[offset + 20]).\(nodes[offset + 21]).\(nodes[offset + 22]).\(nodes[offset + 23])"
                let nodePort = (UInt16(nodes[offset + 24]) << 8) | UInt16(nodes[offset + 25])
                if ip != "0.0.0.0", nodePort != 0, !dhtQueried.contains("\(ip):\(nodePort)") {
                    dhtQuery(host: ip, port: nodePort, announceToken: nil)
                    queried += 1
                }
                offset += 26
            }
        }
    }
}

private func be64(_ value: UInt64) -> Data {
    var data = Data()
    for shift in stride(from: 56, through: 0, by: -8) {
        data.append(UInt8((value >> UInt64(shift)) & 0xFF))
    }
    return data
}
private func readBE64(_ data: Data, at offset: Int) -> UInt64 {
    var value: UInt64 = 0
    for index in 0..<8 {
        value = (value << 8) | UInt64(data[offset + index])
    }
    return value
}
