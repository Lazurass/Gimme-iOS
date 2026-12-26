import Compression
import Foundation

/// Stream-extract a remote ZIP without ever storing the archive.
///
/// How: one range request fetches the ZIP central directory (the index
/// at the end of the file), then each entry is range-downloaded and
/// inflated straight into the destination folder. Peak storage is the
/// extracted files only — a 20 GB zip needs 20 GB, not 40 GB.
///
/// Needs a server that honours HTTP Range requests (most file hosts
/// and CDNs do). Stored + deflate entries, ZIP64 included; encrypted
/// or multi-disk archives fail loudly instead of faking it.
/// Resume: entries already on disk at the right size are skipped, so
/// pause/retry/relaunch picks up where it left off.
enum ZipStreamError: LocalizedError {
    case noRangeSupport
    case http(Int)
    case corrupt(String)
    case unsupported(String)
    case encrypted
    case notEnoughSpace(needed: Int64, free: Int64)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .noRangeSupport:
            return "This server doesn't support range requests, so stream-extract can't work. Turn it off in Settings to download the ZIP normally."
        case .http(let code):
            return "Server answered HTTP \(code) during stream-extract."
        case .corrupt(let message):
            return "ZIP looks damaged: \(message)"
        case .unsupported(let message):
            return message
        case .encrypted:
            return "This ZIP is password-protected. Gimme can't extract encrypted archives yet."
        case .notEnoughSpace(let needed, let free):
            return "Not enough storage: extracted files need \(Format.bytes(needed)), only \(Format.bytes(free)) free."
        case .cancelled:
            return "Cancelled."
        }
    }
}

struct ZipStreamResult {
    let folder: URL
    let fileCount: Int
    let totalCompressed: Int64
    let totalUncompressed: Int64
}

final class ZipStreamExtractor {
    private let lock = NSLock()
    private var cancelledFlag = false
    private var fetcher: RangeFetcher?

    func cancel() {
        lock.lock()
        cancelledFlag = true
        let current = fetcher
        lock.unlock()
        current?.cancel()
    }

    private var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelledFlag
    }

    private func checkCancelled() throws {
        if isCancelled { throw ZipStreamError.cancelled }
    }

    private struct Entry {
        var name: String
        var method: UInt16
        var flags: UInt16
        var crc: UInt32
        var compressedSize: Int64
        var uncompressedSize: Int64
        var localHeaderOffset: Int64
        var externalAttributes: UInt32
        var isDirectory: Bool { name.hasSuffix("/") }
        var isSymlink: Bool {
            (externalAttributes >> 16) & 0o170000 == 0o120000
        }
    }

    /// progress: (compressedBytesDone, totalCompressed, currentEntryName)
    func run(url: URL, headers: [String: String], archiveName: String,
             destinationParent: URL, existingFolder: URL?,
             allowCellular: Bool, freeSpace: Int64,
             onFolder: @escaping (URL) -> Void,
             progress: @escaping (Int64, Int64, String) -> Void) async throws -> ZipStreamResult {
        let fetcher = RangeFetcher(url: url, headers: headers,
                                   allowCellular: allowCellular)
        lock.lock(); self.fetcher = fetcher; lock.unlock()
        defer {
            lock.lock(); self.fetcher = nil; lock.unlock()
        }

        // 1. Total size + range support, from a 1-byte probe.
        let total = try await fetcher.totalSize()
        try checkCancelled()
        guard total >= 22 else { throw ZipStreamError.corrupt("file too small") }

        // 2. Central directory (index) from the tail.
        let entries = try await readCentralDirectory(fetcher: fetcher, total: total)
        try checkCancelled()
        for entry in entries {
            if entry.flags & 0x0001 != 0 { throw ZipStreamError.encrypted }
            if !entry.isDirectory && !entry.isSymlink
                && entry.method != 0 && entry.method != 8 {
                throw ZipStreamError.unsupported(
                    "ZIP compression method \(entry.method) isn't supported (only stored/deflate).")
            }
        }

        // 3. Destination folder + space check (extracted size only).
        let folder: URL
        if let existingFolder {
            folder = existingFolder
        } else {
            let base = ArchiveExtractor.baseName(
                of: URL(fileURLWithPath: archiveName))
            folder = ArchiveExtractor.dedupedFolder(base, in: destinationParent)
        }
        try FileManager.default.createDirectory(at: folder,
                                                withIntermediateDirectories: true)
        onFolder(folder)

        var remainingUncompressed: Int64 = 0
        for entry in entries where !entry.isDirectory && !entry.isSymlink {
            guard let target = ArchiveExtractor.safeDestination(
                entryPath: entry.name, in: folder) else { continue }
            if ArchiveExtractor.fileSize(target) != entry.uncompressedSize {
                remainingUncompressed += entry.uncompressedSize
            }
        }
        if remainingUncompressed > freeSpace {
            throw ZipStreamError.notEnoughSpace(needed: remainingUncompressed,
                                                free: freeSpace)
        }

        // 4. Entry by entry: range-download + inflate into place.
        let totalCompressed = max(1, entries.reduce(0) { $0 + $1.compressedSize })
        var doneCompressed: Int64 = 0
        var fileCount = 0
        for entry in entries {
            try checkCancelled()
            progress(doneCompressed, totalCompressed, entry.name)
            guard let target = ArchiveExtractor.safeDestination(
                entryPath: entry.name, in: folder) else {
                doneCompressed += entry.compressedSize
                continue
            }
            if entry.isDirectory {
                try FileManager.default.createDirectory(
                    at: target, withIntermediateDirectories: true)
                doneCompressed += entry.compressedSize
                continue
            }
            if entry.isSymlink {
                doneCompressed += entry.compressedSize
                continue
            }
            // Already extracted in an earlier attempt: skip the download.
            if ArchiveExtractor.fileSize(target) == entry.uncompressedSize,
               entry.uncompressedSize > 0
                || (entry.uncompressedSize == 0
                    && FileManager.default.fileExists(atPath: target.path)) {
                doneCompressed += entry.compressedSize
                fileCount += 1
                continue
            }
            try await extractEntry(entry, fetcher: fetcher, to: target) { written in
                progress(doneCompressed + written, totalCompressed, entry.name)
            }
            doneCompressed += entry.compressedSize
            fileCount += 1
        }
        progress(totalCompressed, totalCompressed, "")
        return ZipStreamResult(
            folder: folder, fileCount: fileCount,
            totalCompressed: totalCompressed,
            totalUncompressed: entries.reduce(0) { $0 + $1.uncompressedSize })
    }

    private func extractEntry(_ entry: Entry, fetcher: RangeFetcher,
                              to target: URL,
                              onBytes: @escaping (Int64) -> Void) async throws {
        // Local header: 30 fixed bytes, then name + extra, then data.
        let local = try await fetcher.fetch(
            start: entry.localHeaderOffset, length: 30)
        guard local.count == 30, local.u32le(0) == 0x04034B50 else {
            throw ZipStreamError.corrupt("bad local header for \(entry.name)")
        }
        let nameLength = Int64(local.u16le(26))
        let extraLength = Int64(local.u16le(28))
        let dataStart = entry.localHeaderOffset + 30 + nameLength + extraLength

        var lastError: Error?
        for attempt in 0..<3 {
            try checkCancelled()
            do {
                try await streamEntryData(entry, fetcher: fetcher,
                                          dataStart: dataStart, to: target,
                                          onBytes: onBytes)
                return
            } catch let error as ZipStreamError {
                throw error
            } catch {
                lastError = error
                if attempt < 2 {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
        throw lastError ?? ZipStreamError.corrupt("download failed for \(entry.name)")
    }

    private func streamEntryData(_ entry: Entry, fetcher: RangeFetcher,
                                 dataStart: Int64, to target: URL,
                                 onBytes: @escaping (Int64) -> Void) async throws {
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        // Write to a .part sibling, rename on success: a half-written
        // entry never looks finished to the resume check.
        let part = target.appendingPathExtension("gimme-part")
        FileManager.default.createFile(atPath: part.path, contents: Data())
        let out = try FileHandle(forWritingTo: part)
        var crc = CRC32()
        var written: Int64 = 0
        var writeError: Error?

        func emit(_ data: Data) {
            guard writeError == nil, !data.isEmpty else { return }
            do {
                try out.write(contentsOf: data)
                crc.update(data)
                written += Int64(data.count)
            } catch {
                writeError = error
            }
        }

        do {
            if entry.method == 8 {
                let filter = try OutputFilter(.decompress, using: .zlib) { data in
                    if let data { emit(data) }
                }
                var downloaded: Int64 = 0
                if entry.compressedSize > 0 {
                    try await fetcher.stream(
                        start: dataStart, length: entry.compressedSize) { chunk in
                        try filter.write(chunk)
                        downloaded += Int64(chunk.count)
                        onBytes(downloaded)
                    }
                }
                try filter.finalize()
            } else {
                var downloaded: Int64 = 0
                if entry.compressedSize > 0 {
                    try await fetcher.stream(
                        start: dataStart, length: entry.compressedSize) { chunk in
                        emit(chunk)
                        downloaded += Int64(chunk.count)
                        onBytes(downloaded)
                    }
                }
            }
        } catch {
            try? out.close()
            try? FileManager.default.removeItem(at: part)
            throw error
        }
        try? out.close()
        if let writeError {
            try? FileManager.default.removeItem(at: part)
            throw writeError
        }
        guard written == entry.uncompressedSize else {
            try? FileManager.default.removeItem(at: part)
            throw ZipStreamError.corrupt(
                "size mismatch for \(entry.name) (\(written) of \(entry.uncompressedSize) bytes)")
        }
        if entry.crc != 0, crc.value != entry.crc {
            try? FileManager.default.removeItem(at: part)
            throw ZipStreamError.corrupt("CRC mismatch for \(entry.name)")
        }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: part, to: target)
    }

    private func readCentralDirectory(fetcher: RangeFetcher,
                                      total: Int64) async throws -> [Entry] {
        let tailLength = min(total, 22 + 65536)
        let tail = try await fetcher.fetch(start: total - tailLength,
                                           length: tailLength)
        var eocdOffset: Int?
        if tail.count >= 22 {
            for i in stride(from: tail.count - 22, through: 0, by: -1) {
                if tail.u32le(i) == 0x06054B50 {
                    eocdOffset = i
                    break
                }
            }
        }
        guard let eocd = eocdOffset else {
            throw ZipStreamError.corrupt("no ZIP central directory found")
        }
        if tail.u16le(eocd + 4) != 0 || tail.u16le(eocd + 6) != 0 {
            throw ZipStreamError.unsupported("Multi-disk ZIPs aren't supported.")
        }
        var entryCount = Int(tail.u16le(eocd + 10))
        var directorySize = Int64(tail.u32le(eocd + 12))
        var directoryOffset = Int64(tail.u32le(eocd + 16))

        if entryCount == 0xFFFF || directoryOffset == 0xFFFF_FFFF
            || directorySize == 0xFFFF_FFFF {
            let locatorPos = total - tailLength + Int64(eocd) - 20
            guard locatorPos >= 0 else {
                throw ZipStreamError.corrupt("ZIP64 locator missing")
            }
            let locator = try await fetcher.fetch(start: locatorPos, length: 20)
            guard locator.count == 20, locator.u32le(0) == 0x07064B50 else {
                throw ZipStreamError.corrupt("ZIP64 locator missing")
            }
            let record = try await fetcher.fetch(
                start: Int64(locator.u64le(8)), length: 56)
            guard record.count == 56, record.u32le(0) == 0x06064B50 else {
                throw ZipStreamError.corrupt("ZIP64 record missing")
            }
            entryCount = Int(record.u64le(32))
            directorySize = Int64(record.u64le(40))
            directoryOffset = Int64(record.u64le(48))
        }

        guard directoryOffset >= 0, directorySize >= 0,
              directoryOffset + directorySize <= total,
              directorySize <= 256 * 1024 * 1024 else {
            throw ZipStreamError.corrupt("central directory out of bounds")
        }
        let directory = try await fetcher.fetch(start: directoryOffset,
                                                length: directorySize)
        var entries: [Entry] = []
        var pos = 0
        while pos + 46 <= directory.count, entries.count < entryCount {
            guard directory.u32le(pos) == 0x02014B50 else {
                throw ZipStreamError.corrupt("bad central directory entry")
            }
            let flags = directory.u16le(pos + 8)
            let method = directory.u16le(pos + 10)
            let crc = directory.u32le(pos + 16)
            var compressed = Int64(directory.u32le(pos + 20))
            var uncompressed = Int64(directory.u32le(pos + 24))
            let nameLength = Int(directory.u16le(pos + 28))
            let extraLength = Int(directory.u16le(pos + 30))
            let commentLength = Int(directory.u16le(pos + 32))
            let externalAttributes = directory.u32le(pos + 38)
            var localOffset = Int64(directory.u32le(pos + 42))
            let nameStart = pos + 46
            guard nameStart + nameLength + extraLength + commentLength
                    <= directory.count else {
                throw ZipStreamError.corrupt("truncated central directory")
            }
            let nameData = directory.subdata(in: nameStart..<(nameStart + nameLength))
            let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1) ?? ""
            var extraPos = nameStart + nameLength
            let extraEnd = extraPos + extraLength
            while extraPos + 4 <= extraEnd {
                let fieldID = directory.u16le(extraPos)
                let fieldSize = Int(directory.u16le(extraPos + 2))
                let fieldStart = extraPos + 4
                if fieldID == 0x0001 {
                    var cursor = fieldStart
                    if uncompressed == 0xFFFF_FFFF {
                        uncompressed = Int64(directory.u64le(cursor)); cursor += 8
                    }
                    if compressed == 0xFFFF_FFFF {
                        compressed = Int64(directory.u64le(cursor)); cursor += 8
                    }
                    if localOffset == 0xFFFF_FFFF {
                        localOffset = Int64(directory.u64le(cursor)); cursor += 8
                    }
                }
                extraPos = fieldStart + fieldSize
            }
            entries.append(Entry(name: name, method: method, flags: flags,
                                 crc: crc, compressedSize: compressed,
                                 uncompressedSize: uncompressed,
                                 localHeaderOffset: localOffset,
                                 externalAttributes: externalAttributes))
            pos = nameStart + nameLength + extraLength + commentLength
        }
        guard !entries.isEmpty else {
            throw ZipStreamError.corrupt("ZIP contains no files")
        }
        return entries
    }
}

// MARK: - CRC-32 (IEEE, as stored in ZIP entries)

struct CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1
        }
        return c
    }
    private var state: UInt32 = 0xFFFF_FFFF
    var value: UInt32 { state ^ 0xFFFF_FFFF }

    mutating func update(_ data: Data) {
        var c = state
        for byte in data {
            c = Self.table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
        }
        state = c
    }
}

// MARK: - Range fetching (streaming, never buffers a whole entry)

/// One URLSession, sequential range requests. The delegate refuses
/// non-206 answers before consuming the body, so a server that
/// ignores Range can't dump a 20 GB file into memory.
private final class RangeFetcher: NSObject, URLSessionDataDelegate {
    private let url: URL
    private let headers: [String: String]
    private var session: URLSession!
    private let queue = DispatchQueue(label: "com.lazurass.gimme.zipstream")

    private var continuation: CheckedContinuation<Void, Error>?
    private var onChunk: ((Data) throws -> Void)?
    private var expectedLength: Int64 = 0
    private var received: Int64 = 0
    private var failure: Error?
    private var currentTask: URLSessionDataTask?

    init(url: URL, headers: [String: String], allowCellular: Bool) {
        self.url = url
        self.headers = headers
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = allowCellular
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 7 * 24 * 3600
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = queue
        session = URLSession(configuration: config, delegate: self,
                             delegateQueue: delegateQueue)
    }

    func cancel() {
        queue.async { [weak self] in
            self?.currentTask?.cancel()
        }
    }

    private func request(start: Int64, length: Int64) -> URLRequest {
        var request = URLRequest(url: url)
        for (key, value) in headers
        where key.lowercased() != "range" && key.lowercased() != "host" {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("bytes=\(start)-\(start + length - 1)",
                         forHTTPHeaderField: "Range")
        return request
    }

    /// Probe with a 1-byte range; total comes from Content-Range.
    func totalSize() async throws -> Int64 {
        var total: Int64 = -1
        try await performRange(start: 0, length: 1) { _ in } onResponse: { response in
            if let range = response.value(forHTTPHeaderField: "Content-Range"),
               let slash = range.lastIndex(of: "/") {
                total = Int64(range[range.index(after: slash)...]) ?? -1
            }
        }
        guard total > 0 else { throw ZipStreamError.noRangeSupport }
        return total
    }

    func fetch(start: Int64, length: Int64) async throws -> Data {
        var data = Data()
        data.reserveCapacity(Int(min(length, 8 * 1024 * 1024)))
        try await performRange(start: start, length: length) { chunk in
            data.append(chunk)
        }
        return data
    }

    func stream(start: Int64, length: Int64,
                onChunk: @escaping (Data) throws -> Void) async throws {
        try await performRange(start: start, length: length, onChunk: onChunk)
    }

    private func performRange(start: Int64, length: Int64,
                         onChunk: @escaping (Data) throws -> Void,
                         onResponse: ((HTTPURLResponse) -> Void)? = nil) async throws {
        guard length > 0 else { return }
        let responseHandler = onResponse
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: ZipStreamError.cancelled)
                    return
                }
                self.continuation = cont
                self.onChunk = onChunk
                self.expectedLength = length
                self.received = 0
                self.failure = nil
                self.pendingResponseHandler = responseHandler
                self.expectedStart = start
                let task = self.session.dataTask(
                    with: self.request(start: start, length: length))
                self.currentTask = task
                task.resume()
            }
        }
    }

    private var pendingResponseHandler: ((HTTPURLResponse) -> Void)?
    private var expectedStart: Int64 = 0

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = ZipStreamError.corrupt("not an HTTP response")
            completionHandler(.cancel)
            return
        }
        if http.statusCode == 200 {
            failure = ZipStreamError.noRangeSupport
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 206 else {
            failure = ZipStreamError.http(http.statusCode)
            completionHandler(.cancel)
            return
        }
        // Verify the server honoured the exact range we asked for.
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let dash = range.firstIndex(of: "-") {
            let startText = range[range.index(range.startIndex, offsetBy: 6)..<dash]
            if Int64(startText) != expectedStart {
                failure = ZipStreamError.noRangeSupport
                completionHandler(.cancel)
                return
            }
        }
        pendingResponseHandler?(http)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        received += Int64(data.count)
        if received > expectedLength {
            failure = ZipStreamError.noRangeSupport
            dataTask.cancel()
            return
        }
        do {
            try onChunk?(data)
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        let cont = continuation
        continuation = nil
        onChunk = nil
        pendingResponseHandler = nil
        currentTask = nil
        if let failure {
            cont?.resume(throwing: failure)
        } else if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain,
               nsError.code == NSURLErrorCancelled {
                cont?.resume(throwing: ZipStreamError.cancelled)
            } else {
                cont?.resume(throwing: error)
            }
        } else if received != expectedLength {
            cont?.resume(throwing: ZipStreamError.corrupt(
                "short read (\(received) of \(expectedLength) bytes)"))
        } else {
            cont?.resume()
        }
    }
}
