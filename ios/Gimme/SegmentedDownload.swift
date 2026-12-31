import Foundation

// MARK: - Probe

enum SegmentedProbeOutcome {
    /// Server honours ranges; total size known.
    case segmented(totalBytes: Int64, responseFilename: String?, mimeType: String?)
    /// Anything else (no ranges, unknown size, error): caller falls back to
    /// the background single-connection path, which surfaces real errors.
    case fallback
}

/// One-byte Range request to learn whether segmented downloading is possible.
/// Cancels as soon as response headers arrive, so a server that ignores
/// Range and starts sending the whole file never downloads it into memory.
final class SegmentedProbe: NSObject, URLSessionDataDelegate {
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var completion: ((SegmentedProbeOutcome) -> Void)?
    private var finished = false
    private let lock = NSLock()

    func start(record: DownloadRecord, allowCellular: Bool,
               completion: @escaping (SegmentedProbeOutcome) -> Void) {
        guard let url = record.url else {
            completion(.fallback)
            return
        }
        self.completion = completion
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.allowsCellularAccess = allowCellular
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (key, value) in record.headers where key.lowercased() != "range" {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        task = session?.dataTask(with: request)
        task?.resume()
    }

    func cancel() {
        finish(.fallback, cancelTask: true)
    }

    private func finish(_ outcome: SegmentedProbeOutcome, cancelTask: Bool) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let completion = self.completion
        self.completion = nil
        lock.unlock()
        if cancelTask { task?.cancel() }
        session?.invalidateAndCancel()
        DispatchQueue.main.async { completion?(outcome) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        defer { completionHandler(.cancel) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              let range = http.value(forHTTPHeaderField: "Content-Range"),
              let total = Self.totalFromContentRange(range), total > 0 else {
            finish(.fallback, cancelTask: false)
            return
        }
        var filename: String?
        if let disposition = http.value(forHTTPHeaderField: "Content-Disposition") {
            filename = DownloadManager.filenameFromContentDisposition(disposition)
        }
        finish(.segmented(totalBytes: total,
                          responseFilename: filename,
                          mimeType: response.mimeType),
               cancelTask: false)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        finish(.fallback, cancelTask: false)
    }

    /// "bytes 0-0/716000000" -> 716000000 ("*" total -> nil)
    static func totalFromContentRange(_ value: String) -> Int64? {
        guard let slash = value.lastIndex(of: "/") else { return nil }
        let totalPart = value[value.index(after: slash)...]
            .trimmingCharacters(in: .whitespaces)
        return Int64(totalPart)
    }

    /// "bytes 100-199/1000" -> 100
    static func startFromContentRange(_ value: String) -> Int64? {
        var text = value.trimmingCharacters(in: .whitespaces)
        if text.lowercased().hasPrefix("bytes") {
            text = String(text.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        }
        guard let dash = text.firstIndex(of: "-") else { return nil }
        return Int64(text[..<dash].trimmingCharacters(in: .whitespaces))
    }
}

// MARK: - Segmented engine

/// Parallel Range-request downloader writing into a preallocated partial
/// file. Foreground URLSession (data tasks can't run in a background
/// session); state is reported through onProgress so the manager can
/// persist it — pause/relaunch resumes from the persisted segment offsets.
/// All delegate work happens on one serial queue, which also serializes
/// file writes.
final class SegmentedDownload: NSObject, URLSessionDataDelegate {
    private(set) var state: SegmentedState
    private let record: DownloadRecord
    private let partialURL: URL
    private let allowCellular: Bool
    private let onProgress: (SegmentedState) -> Void
    private let onComplete: () -> Void
    private let onFail: (String) -> Void

    private let queue = OperationQueue()
    /// One session per slot: over HTTP/2 a single session would squeeze every
    /// range through one TCP connection.
    private var sessions: [URLSession] = []
    private var sessionByIndex: [Int: URLSession] = [:]
    private var fileHandle: FileHandle?
    private var tasks: [Int: URLSessionDataTask] = [:]
    private var segmentIndexByTask: [ObjectIdentifier: Int] = [:] // task -> segment
    private var retryCounts: [Int: Int] = [:]
    private var retryAfterByTask: [ObjectIdentifier: TimeInterval] = [:]
    /// Tasks the server turned away (too many connections).
    private var refused: Set<ObjectIdentifier> = []
    private var stopped = false // paused / cancelled / finished / failed
    private var lastProgressReport = Date.distantPast
    private let lock = NSLock()

    init(record: DownloadRecord, state: SegmentedState, partialURL: URL,
         allowCellular: Bool,
         onProgress: @escaping (SegmentedState) -> Void,
         onComplete: @escaping () -> Void,
         onFail: @escaping (String) -> Void) {
        self.record = record
        self.state = state
        self.partialURL = partialURL
        self.allowCellular = allowCellular
        self.onProgress = onProgress
        self.onComplete = onComplete
        self.onFail = onFail
        queue.maxConcurrentOperationCount = 1
        queue.name = "com.lazurass.gimme.segmented"
        super.init()
    }

    /// Split `total` into `connections` near-equal ranges.
    static func makeState(totalBytes: Int64, connections: Int,
                          responseFilename: String?, mimeType: String?) -> SegmentedState {
        let count = max(1, min(connections, 16))
        let base = totalBytes / Int64(count)
        var segments: [DownloadSegment] = []
        var start: Int64 = 0
        for index in 0..<count {
            let end = index == count - 1 ? totalBytes - 1 : start + base - 1
            segments.append(DownloadSegment(start: start, end: end, downloaded: 0))
            start = end + 1
        }
        return SegmentedState(totalBytes: totalBytes, connections: count,
                              segments: segments,
                              responseFilename: responseFilename,
                              mimeType: mimeType)
    }

    func start() {
        queue.addOperation { [weak self] in
            guard let self, !self.stopped else { return }
            guard self.state.totalBytes > 0, !self.state.segments.isEmpty else {
                self.fail("Download state was corrupted. Tap retry to download again.")
                return
            }
            do {
                if !FileManager.default.fileExists(atPath: self.partialURL.path) {
                    FileManager.default.createFile(atPath: self.partialURL.path, contents: Data())
                }
                let handle = try FileHandle(forWritingTo: self.partialURL)
                // Preallocate (sparse) so segment writes land at final offsets.
                let existing = (try? FileManager.default.attributesOfItem(atPath: self.partialURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                if existing != self.state.totalBytes { try handle.truncate(atOffset: UInt64(self.state.totalBytes)) }
                self.fileHandle = handle
            } catch {
                self.fail("Could not create the partial file: \(error.localizedDescription)")
                return
            }
            for _ in 0..<max(1, min(self.state.connections, 16)) {
                let config = URLSessionConfiguration.default
                config.timeoutIntervalForRequest = 30
                config.waitsForConnectivity = true
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.urlCache = nil
                self.sessions.append(URLSession(configuration: config, delegate: self,
                                                delegateQueue: self.queue))
            }
            var launched = 0
            for index in self.state.segments.indices
            where !self.state.segments[index].isComplete {
                if launched >= self.state.connections { break }
                self.launchSegment(index); launched += 1
            }
            if self.state.isComplete {
                self.finish()
            }
        }
    }

    /// Pause/cancel: stop tasks, report final state once. A fresh engine
    /// instance resumes from the persisted state.
    func stop(reportProgress: Bool = true) {
        lock.lock()
        let already = stopped
        stopped = true
        lock.unlock()
        guard !already else { return }
        queue.addOperation { [weak self] in
            guard let self else { return }
            for task in self.tasks.values { task.cancel() }
            self.tasks = [:]
            self.sessions.forEach { $0.invalidateAndCancel() }
            try? self.fileHandle?.close()
            self.fileHandle = nil
            if reportProgress {
                let snapshot = self.state
                DispatchQueue.main.async { self.onProgress(snapshot) }
            }
        }
    }

    // MARK: Segment tasks (serial queue)

    private func launchSegment(_ index: Int) {
        guard !stopped, !sessions.isEmpty, let url = record.url else { return }
        let busy = Set(tasks.keys.compactMap { sessionByIndex[$0].map(ObjectIdentifier.init) })
        let session = sessions.first { !busy.contains(ObjectIdentifier($0)) }
            ?? sessions[index % sessions.count]
        let segment = state.segments[index]
        guard !segment.isComplete else { return }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.allowsCellularAccess = allowCellular
        request.setValue("bytes=\(segment.nextOffset)-\(segment.end)",
                         forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (key, value) in record.headers where key.lowercased() != "range" {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let task = session.dataTask(with: request)
        tasks[index] = task
        sessionByIndex[index] = session
        segmentIndexByTask[ObjectIdentifier(task)] = index
        task.resume()
    }

    private func scheduleRetry(_ index: Int, after delay: TimeInterval) {
        let count = (retryCounts[index] ?? 0) + 1
        retryCounts[index] = count
        guard count <= 3 else {
            fail("Segment \(index + 1) kept failing. Tap retry to resume.")
            return
        }
        queue.addOperation { [weak self] in
            // Sleep on a side queue so other segments keep flowing, then
            // hop back onto the serial queue to relaunch.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                self?.queue.addOperation {
                    guard let self, !self.stopped, self.tasks[index] == nil else { return }
                    self.launchSegment(index)
                }
            }
        }
    }

    /// A connection went idle: give it the second half of the biggest
    /// unfinished range, so one slow connection can't hold up the file.
    private func splitLargestSegment() {
        func left(_ i: Int) -> Int64 { state.segments[i].length - state.segments[i].downloaded }
        guard let slow = tasks.keys.max(by: { left($0) < left($1) }),
              left(slow) > 1024 * 1024 else { return }
        let old = state.segments[slow]
        let middle = old.nextOffset + left(slow) / 2
        state.segments[slow].end = middle - 1
        state.segments.append(DownloadSegment(start: middle, end: old.end, downloaded: 0))
        launchSegment(state.segments.count - 1)
    }

    private func reportProgress(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastProgressReport) >= 1.0 else { return }
        lastProgressReport = now
        let snapshot = state
        DispatchQueue.main.async { self.onProgress(snapshot) }
    }

    private func finish() {
        guard !stopped else { return }
        stopped = true
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = nil
        sessions.forEach { $0.finishTasksAndInvalidate() }
        let snapshot = state
        DispatchQueue.main.async {
            self.onProgress(snapshot)
            self.onComplete()
        }
    }

    private func fail(_ message: String) {
        guard !stopped else { return }
        stopped = true
        for task in tasks.values { task.cancel() }
        tasks = [:]
        sessions.forEach { $0.invalidateAndCancel() }
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = nil
        let snapshot = state
        DispatchQueue.main.async {
            self.onProgress(snapshot)
            self.onFail(message)
        }
    }

    // MARK: URLSessionDataDelegate (serial queue)

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let index = segmentIndexByTask[ObjectIdentifier(dataTask)], !stopped else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            fail("Unexpected response from server.")
            return
        }
        // Some hosts answer 403 to extra connections while the others work.
        let extra = http.statusCode == 403 && state.bytesDownloaded > 0 && tasks.count > 1
        if http.statusCode == 429 || http.statusCode == 503 || extra {
            refused.insert(ObjectIdentifier(dataTask))
            if let retryAfter = http.value(forHTTPHeaderField: "Retry-After"),
               let seconds = TimeInterval(retryAfter.trimmingCharacters(in: .whitespaces)) {
                retryAfterByTask[ObjectIdentifier(dataTask)] = min(max(seconds, 1), 120)
            }
            completionHandler(.cancel)
            return // didCompleteWithError drives the retry
        }
        guard http.statusCode == 206 else {
            completionHandler(.cancel)
            fail("Server returned HTTP \(http.statusCode).")
            return
        }
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = SegmentedProbe.totalFromContentRange(range), total != state.totalBytes {
            completionHandler(.cancel)
            fail("That link is a different file (size doesn't match).")
            return
        }
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let start = SegmentedProbe.startFromContentRange(range),
           start != state.segments[index].nextOffset {
            completionHandler(.cancel)
            fail("Server sent the wrong byte range. Tap retry to resume.")
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        guard let index = segmentIndexByTask[ObjectIdentifier(dataTask)],
              !stopped, let fileHandle else { return }
        var segment = state.segments[index]
        let remaining = segment.length - segment.downloaded
        guard remaining > 0 else { return }
        let chunk = Int64(data.count) > remaining ? data.prefix(Int(remaining)) : data
        do {
            try fileHandle.seek(toOffset: UInt64(segment.nextOffset))
            try fileHandle.write(contentsOf: chunk)
        } catch {
            fail("Could not write to storage: \(error.localizedDescription)")
            return
        }
        segment.downloaded += Int64(chunk.count)
        state.segments[index] = segment
        retryCounts[index] = nil // only count failures in a row
        reportProgress()
        // A shortened (split) segment must stop before the server's range end.
        if segment.isComplete { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let index = segmentIndexByTask.removeValue(forKey: ObjectIdentifier(task))
        else { return }
        tasks[index] = nil
        let retryAfter = retryAfterByTask.removeValue(forKey: ObjectIdentifier(task))
        let wasRefused = refused.remove(ObjectIdentifier(task)) != nil
        guard !stopped else { return }

        if wasRefused {
            // Carry on with fewer connections: whichever finishes next picks
            // this range up. Only wait and retry if none are left.
            if tasks.isEmpty { scheduleRetry(index, after: retryAfter ?? 3) }
            return
        }

        if state.segments[index].isComplete {
            retryCounts[index] = nil
            reportProgress(force: true)
            if state.isComplete {
                finish()
            } else if let next = state.segments.indices.first(where: { !state.segments[$0].isComplete && tasks[$0] == nil }) {
                launchSegment(next)
            } else {
                splitLargestSegment()
            }
            return
        }
        if let error {
            let nsError = error as NSError
            // Our own cancels for 429/503 arrive as NSURLErrorCancelled.
            let retryable = nsError.code == NSURLErrorSecureConnectionFailed
                || nsError.code == NSURLErrorDNSLookupFailed
                || nsError.code == NSURLErrorCannotFindHost
                || nsError.code == NSURLErrorNotConnectedToInternet
                || nsError.code == NSURLErrorTimedOut
                || nsError.code == NSURLErrorNetworkConnectionLost
                || nsError.code == NSURLErrorCannotConnectToHost
            if retryable {
                let backoff = retryAfter ?? pow(2.0, Double((retryCounts[index] ?? 0) + 1))
                scheduleRetry(index, after: backoff)
            } else if nsError.code == NSURLErrorCancelled {
                // External cancel (pause) — stop() owns state.
                return
            } else {
                fail(error.localizedDescription)
            }
            return
        }
        // Ended cleanly but short: treat as retryable truncation.
        scheduleRetry(index, after: retryAfter ?? 2)
    }
}
