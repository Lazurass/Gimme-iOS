import Foundation
import UIKit
import UserNotifications

/// Owns the background URLSession and the persisted download queue.
///
/// Threading: @Published state is only mutated on the main queue. Delegate
/// callbacks arrive on a background queue; the one exception is
/// `didFinishDownloadingTo`, which must move the file synchronously before
/// returning, so it does file work inline and hops to main for state changes.
/// Main-queue hops are FIFO, so didFinish is always applied before the
/// matching didCompleteWithError.
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()

    @Published private(set) var records: [DownloadRecord] = []
    @Published private(set) var speeds: [UUID: Double] = [:]
    /// All-time bytes downloaded; persisted and survives deleting records.
    @Published private(set) var totalDownloadedBytes: Int64 = 0

    @Published var allowCellular: Bool {
        didSet { UserDefaults.standard.set(allowCellular, forKey: "allowCellular") }
    }
    @Published var maxSimultaneous: Int {
        didSet {
            UserDefaults.standard.set(maxSimultaneous, forKey: "maxSimultaneous")
            startNextIfNeeded()
        }
    }
    /// Name of the user-picked download folder, nil = default Gimme Downloads.
    @Published private(set) var customFolderName: String?

    @Published var notificationsEnabled: Bool {
        didSet { UserDefaults.standard.set(notificationsEnabled, forKey: "notificationsEnabled") }
    }

    /// Set by AppDelegate when iOS relaunches us for background events.
    var backgroundCompletionHandler: (() -> Void)?

    private var session: URLSession!
    private var tasks: [UUID: URLSessionDownloadTask] = [:]
    private var pausingIDs: Set<UUID> = []
    private var cancellingIDs: Set<UUID> = []
    /// id -> final filename, set when didFinish moved the file, consumed by didComplete.
    private var finishedFiles: [UUID: String] = [:]
    private var speedSamples: [UUID: (date: Date, bytes: Int64)] = [:]
    private var lastProgressSave = Date.distantPast
    private let fileMoveLock = NSLock()

    var activeCount: Int { records.filter { $0.isActive }.count }

    // MARK: - Paths

    static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    static var downloadsURL: URL { documentsURL.appendingPathComponent("Downloads", isDirectory: true) }
    private static var resumeDataURL: URL { documentsURL.appendingPathComponent("ResumeData", isDirectory: true) }
    private static var recordsURL: URL { documentsURL.appendingPathComponent("downloads.json") }

    func fileURL(for record: DownloadRecord) -> URL? {
        if let path = record.localPath, !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        guard let name = record.localFilename else { return nil }
        return Self.downloadsURL.appendingPathComponent(name)
    }

    var isCustomFolder: Bool { customFolderName != nil }

    /// "Saved in ..." footer / Settings label for the current folder.
    var downloadFolderDisplayName: String {
        customFolderName ?? "Gimme Downloads (Files app)"
    }

    var savedInText: String {
        if let customFolderName { return "Saved in \(customFolderName)" }
        return "Saved in Files · Downloads"
    }

    private func resumeDataFile(for id: UUID) -> URL {
        Self.resumeDataURL.appendingPathComponent(id.uuidString + ".data")
    }

    // MARK: - Init / reconcile

    override init() {
        let defaults = UserDefaults.standard
        allowCellular = defaults.object(forKey: "allowCellular") as? Bool ?? true
        let storedMax = defaults.object(forKey: "maxSimultaneous") as? Int ?? 3
        maxSimultaneous = min(5, max(1, storedMax))
        notificationsEnabled = defaults.object(forKey: "notificationsEnabled") as? Bool ?? true
        customFolderName = defaults.string(forKey: "gimmeDownloadFolderName")
        if defaults.object(forKey: "totalDownloadedBytes") != nil {
            totalDownloadedBytes = Int64(defaults.integer(forKey: "totalDownloadedBytes"))
        }
        super.init()

        try? FileManager.default.createDirectory(at: Self.downloadsURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Self.resumeDataURL, withIntermediateDirectories: true)
        records = Self.loadRecords()
        if defaults.object(forKey: "totalDownloadedBytes") == nil {
            totalDownloadedBytes = records
                .filter { $0.state == .completed }
                .reduce(0) { $0 + max($1.totalBytes, $1.bytesDownloaded) }
            defaults.set(Int(totalDownloadedBytes), forKey: "totalDownloadedBytes")
        }

        let config = URLSessionConfiguration.background(withIdentifier: "com.lazurass.gimme.background")
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        // Cellular is enforced per-request so the setting can change live.
        config.allowsCellularAccess = true
        // "Download threads" setting; read once at launch (Settings notes this).
        let storedThreads = defaults.object(forKey: "gimmeThreads") as? Int ?? 4
        if storedThreads > 0 {
            config.httpMaximumConnectionsPerHost = min(16, storedThreads)
        } // 0 = Auto: leave the system default
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)

        reconcileWithSession()
        updateBadge()
    }

    private static func loadRecords() -> [DownloadRecord] {
        guard let data = try? Data(contentsOf: recordsURL),
              let decoded = try? JSONDecoder().decode([DownloadRecord].self, from: data) else {
            return []
        }
        return decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: Self.recordsURL, options: .atomic)
    }

    /// Reattach to background tasks that survived app termination and fix up
    /// records whose tasks are gone.
    private func reconcileWithSession() {
        session.getAllTasks { [weak self] allTasks in
            DispatchQueue.main.async {
                guard let self else { return }
                var liveIDs: Set<UUID> = []
                for task in allTasks {
                    guard let downloadTask = task as? URLSessionDownloadTask,
                          let raw = task.taskDescription,
                          let id = UUID(uuidString: raw),
                          self.records.contains(where: { $0.id == id }) else { continue }
                    liveIDs.insert(id)
                    self.tasks[id] = downloadTask
                    self.update(id) { record in
                        record.state = .downloading
                        record.bytesDownloaded = downloadTask.countOfBytesReceived
                        if downloadTask.countOfBytesExpectedToReceive > 0 {
                            record.totalBytes = downloadTask.countOfBytesExpectedToReceive
                        }
                        record.errorMessage = nil
                    }
                    // Any task still in the session was never user-paused
                    // (pausing cancels the task), so make sure it runs.
                    if downloadTask.state == .suspended {
                        downloadTask.resume()
                    }
                }
                for record in self.records {
                    switch record.state {
                    case .downloading where !liveIDs.contains(record.id):
                        // No live task. If the file is already here it finished
                        // while we were away; otherwise it was interrupted.
                        // (If iOS is about to deliver didFinish/didComplete for
                        // it, those handlers will still mark it completed.)
                        if let url = self.fileURL(for: record),
                           FileManager.default.fileExists(atPath: url.path) {
                            self.update(record.id) { $0.state = .completed }
                        } else {
                            self.update(record.id) {
                                $0.state = .failed
                                $0.errorMessage = "Interrupted. Tap retry to download again."
                            }
                        }
                    case .completed:
                        if let url = self.fileURL(for: record),
                           !FileManager.default.fileExists(atPath: url.path) {
                            self.update(record.id) {
                                $0.state = .failed
                                $0.errorMessage = "File was deleted outside Gimme."
                            }
                        }
                    default:
                        break
                    }
                }
                self.save()
                self.startNextIfNeeded()
                self.updateBadge()
            }
        }
    }

    // MARK: - Public actions (call on main)

    @discardableResult
    func addDownload(url: URL, headers: [String: String] = [:], suggestedName: String? = nil) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        requestNotificationPermissionIfNeeded()
        let name = suggestedName.flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.filename(from: url)
        let record = DownloadRecord(
            id: UUID(),
            urlString: url.absoluteString,
            filename: name,
            state: .queued,
            bytesDownloaded: 0,
            totalBytes: 0,
            createdAt: Date(),
            completedAt: nil,
            errorMessage: nil,
            localFilename: nil,
            localPath: nil,
            headers: headers
        )
        records.insert(record, at: 0)
        save()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        startNextIfNeeded()
        updateBadge()
        return true
    }

    func pause(_ record: DownloadRecord) {
        guard record.state == .downloading, let task = tasks[record.id] else {
            if record.state == .queued {
                update(record.id) { $0.state = .paused }
                save()
                updateBadge()
            }
            return
        }
        pausingIDs.insert(record.id)
        tasks[record.id] = nil
        speeds[record.id] = nil
        speedSamples[record.id] = nil
        task.cancel(byProducingResumeData: { [weak self] data in
            if let data, let self {
                try? data.write(to: self.resumeDataFile(for: record.id), options: .atomic)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                // Only flip to paused if the record still exists and was not
                // already resolved some other way.
                if let current = self.records.first(where: { $0.id == record.id }),
                   current.state == .downloading {
                    self.update(record.id) { $0.state = .paused }
                }
                self.save()
                self.startNextIfNeeded()
                self.updateBadge()
            }
        })
    }

    func resume(_ record: DownloadRecord) {
        guard record.state == .paused || record.state == .failed else { return }
        update(record.id) {
            $0.state = .queued
            $0.errorMessage = nil
        }
        save()
        startNextIfNeeded()
        updateBadge()
    }

    func retry(_ record: DownloadRecord) {
        resume(record)
    }

    func delete(_ record: DownloadRecord) {
        if let task = tasks[record.id] {
            cancellingIDs.insert(record.id)
            task.cancel()
            tasks[record.id] = nil
        }
        pausingIDs.remove(record.id)
        finishedFiles[record.id] = nil
        speeds[record.id] = nil
        speedSamples[record.id] = nil
        try? FileManager.default.removeItem(at: resumeDataFile(for: record.id))
        if let url = fileURL(for: record) {
            withSecurityAccess { try? FileManager.default.removeItem(at: url) }
        }
        records.removeAll { $0.id == record.id }
        save()
        startNextIfNeeded()
        updateBadge()
    }

    func clearCompleted() {
        for record in records where record.state == .completed {
            delete(record)
        }
    }

    /// Rename a completed file on disk and in the record. Returns false if the
    /// new name is unusable.
    @discardableResult
    func rename(_ record: DownloadRecord, to newName: String) -> Bool {
        let clean = Self.sanitizeFilename(newName)
        guard !clean.isEmpty, clean != record.localFilename,
              let oldURL = fileURL(for: record) else { return false }
        fileMoveLock.lock()
        defer { fileMoveLock.unlock() }
        let folder = oldURL.deletingLastPathComponent()
        var destName = clean
        var destURL = folder.appendingPathComponent(clean)
        let moved = withSecurityAccess { () -> Bool in
            destName = Self.dedupedFilename(clean, in: folder)
            destURL = folder.appendingPathComponent(destName)
            do {
                try FileManager.default.moveItem(at: oldURL, to: destURL)
                return true
            } catch {
                return false
            }
        }
        guard moved else { return false }
        update(record.id) {
            $0.filename = destName
            $0.localFilename = destName
            $0.localPath = destURL.path
        }
        save()
        return true
    }

    func downloadsFolderSize() -> Int64 {
        scanCurrentFolder().reduce(0) { $0 + $1.size }
    }

    // MARK: - Custom download folder (security-scoped bookmark)
    //
    // iOS sandbox: the user picks a folder in the Files picker, we store a
    // bookmark in UserDefaults and resolve it whenever we need the folder.
    // Any failure (stale bookmark, folder gone, access denied) falls back to
    // the default Documents/Downloads folder so downloads never get lost.

    private static let folderBookmarkKey = "gimmeDownloadFolderBookmark"
    private static let folderNameKey = "gimmeDownloadFolderName"

    /// Resolve the bookmarked custom folder, refreshing a stale bookmark.
    /// Returns nil when no custom folder is set or it can't be resolved.
    /// Does NOT start security-scoped access; callers use withSecurityAccess
    /// or start/stop themselves.
    func resolvedCustomFolderURL() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: Self.folderBookmarkKey) else {
            return nil
        }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: data,
                                 options: [.withoutUI],
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &isStale) else {
            return nil
        }
        if isStale {
            // Refresh the bookmark while we still can.
            let started = url.startAccessingSecurityScopedResource()
            if let fresh = try? url.bookmarkData(options: [],
                                                 includingResourceValuesForKeys: nil,
                                                 relativeTo: nil) {
                UserDefaults.standard.set(fresh, forKey: Self.folderBookmarkKey)
            }
            if started { url.stopAccessingSecurityScopedResource() }
        }
        return url
    }

    /// Run `body` with security-scoped access to the custom folder held
    /// (no-op wrapper for the default folder).
    @discardableResult
    func withSecurityAccess<T>(_ body: () -> T) -> T {
        guard let folder = resolvedCustomFolderURL() else { return body() }
        let started = folder.startAccessingSecurityScopedResource()
        defer { if started { folder.stopAccessingSecurityScopedResource() } }
        return body()
    }

    /// Start access and intentionally keep it held (player / QuickLook /
    /// share sheet keep reading the file after we return). One held scope
    /// per open is harmless for a sideloaded app.
    func beginAccessForFile() {
        _ = resolvedCustomFolderURL()?.startAccessingSecurityScopedResource()
    }

    /// Current download folder URL (custom if resolvable, else default).
    /// For display / Files-app opening; access not started.
    func currentDownloadFolderURL() -> URL {
        resolvedCustomFolderURL() ?? Self.downloadsURL
    }

    /// Save a folder picked in the document picker. Returns false if the
    /// bookmark could not be created (caller keeps the default folder).
    @discardableResult
    func setCustomFolder(_ url: URL) -> Bool {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? url.bookmarkData(options: [],
                                               includingResourceValuesForKeys: nil,
                                               relativeTo: nil) else {
            return false
        }
        UserDefaults.standard.set(data, forKey: Self.folderBookmarkKey)
        UserDefaults.standard.set(url.lastPathComponent, forKey: Self.folderNameKey)
        customFolderName = url.lastPathComponent
        return true
    }

    func resetCustomFolder() {
        UserDefaults.standard.removeObject(forKey: Self.folderBookmarkKey)
        UserDefaults.standard.removeObject(forKey: Self.folderNameKey)
        customFolderName = nil
    }

    struct FolderFile {
        let url: URL
        let size: Int64
        let modifiedAt: Date
    }

    /// Files currently in the download folder (custom or default), for the
    /// Library tab and storage stats. Hidden files and directories skipped.
    func scanCurrentFolder() -> [FolderFile] {
        withSecurityAccess {
            let folder = currentDownloadFolderURL()
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]) else { return [] }
            return items.compactMap { url in
                let values = try? url.resourceValues(forKeys: Set(keys))
                if values?.isDirectory == true { return nil }
                return FolderFile(
                    url: url,
                    size: Int64(values?.fileSize ?? 0),
                    modifiedAt: values?.contentModificationDate ?? .distantPast
                )
            }
        }
    }

    /// Delete a file that has no record (Library orphan).
    func deleteOrphanFile(at url: URL) {
        withSecurityAccess { try? FileManager.default.removeItem(at: url) }
    }

    /// Rename a file that has no record. Returns the new URL, nil on failure.
    func renameOrphanFile(at url: URL, to newName: String) -> URL? {
        let clean = Self.sanitizeFilename(newName)
        guard !clean.isEmpty else { return nil }
        return withSecurityAccess { () -> URL? in
            let folder = url.deletingLastPathComponent()
            let destName = Self.dedupedFilename(clean, in: folder)
            let dest = folder.appendingPathComponent(destName)
            do {
                try FileManager.default.moveItem(at: url, to: dest)
                return dest
            } catch {
                return nil
            }
        }
    }

    func freeSpace() -> Int64 {
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: Self.documentsURL.path)
        return (attrs?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    // MARK: - Queue engine (main queue only)

    private func startNextIfNeeded() {
        let running = records.filter { $0.state == .downloading }.count
        var slots = maxSimultaneous - running
        guard slots > 0 else { return }
        // Oldest queued first.
        let queued = records.filter { $0.state == .queued }
            .sorted { $0.createdAt < $1.createdAt }
        for record in queued {
            guard slots > 0 else { break }
            if startTask(for: record) {
                slots -= 1
            }
        }
    }

    private func startTask(for record: DownloadRecord) -> Bool {
        // Preventive storage check: only when the total size is known.
        if record.totalBytes > 0 {
            let remaining = record.totalBytes - record.bytesDownloaded
            if remaining > freeSpace() {
                update(record.id) {
                    $0.state = .failed
                    $0.errorMessage = "Not enough storage for this download."
                }
                save()
                return false
            }
        }
        let task: URLSessionDownloadTask
        if let resumeData = try? Data(contentsOf: resumeDataFile(for: record.id)),
           !resumeData.isEmpty {
            task = session.downloadTask(withResumeData: resumeData)
        } else if let url = record.url {
            var request = URLRequest(url: url)
            request.allowsCellularAccess = allowCellular
            for (key, value) in record.headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
            task = session.downloadTask(with: request)
        } else {
            update(record.id) {
                $0.state = .failed
                $0.errorMessage = "That link is not a valid URL."
            }
            save()
            return false
        }
        task.taskDescription = record.id.uuidString
        tasks[record.id] = task
        update(record.id) {
            $0.state = .downloading
            $0.errorMessage = nil
        }
        save()
        task.resume()
        return true
    }

    private func update(_ id: UUID, _ mutate: (inout DownloadRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        mutate(&records[index])
    }

    // MARK: - Notifications / badge

    private var didRequestNotificationPermission = false

    private func requestNotificationPermissionIfNeeded() {
        guard !didRequestNotificationPermission else { return }
        didRequestNotificationPermission = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func notify(title: String, body: String, id: UUID) {
        guard notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func updateBadge() {
        let count = activeCount
        UNUserNotificationCenter.current().setBadgeCount(count) { _ in }
    }

    // MARK: - Filename helpers

    static func filename(from url: URL) -> String {
        let last = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        let clean = sanitizeFilename(last)
        if clean.isEmpty || clean == "/" {
            return "download-\(Int(Date().timeIntervalSince1970))"
        }
        return clean
    }

    static func sanitizeFilename(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let illegal = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        name = name.components(separatedBy: illegal).joined(separator: "-")
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if name.count > 180 {
            let ext = (name as NSString).pathExtension
            let base = (name as NSString).deletingPathExtension
            let trimmedBase = String(base.prefix(180 - ext.count - 1))
            name = ext.isEmpty ? trimmedBase : trimmedBase + "." + ext
        }
        return name
    }

    /// name.ext -> name-1.ext -> name-2.ext ... until free. Caller holds fileMoveLock
    /// when racing other finishes matters.
    static func dedupedFilename(_ filename: String, in directory: URL) -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.appendingPathComponent(filename).path) {
            return filename
        }
        let ext = (filename as NSString).pathExtension
        let base = (filename as NSString).deletingPathExtension
        var counter = 1
        while true {
            let candidate = ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)"
            if !fm.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
                return candidate
            }
            counter += 1
        }
    }

    /// Prefer Content-Disposition filename, then the response's suggested
    /// filename, then the URL path.
    static func filename(from response: URLResponse?, fallbackURL: URL?) -> String {
        if let http = response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
           let name = filenameFromContentDisposition(disposition) {
            let clean = sanitizeFilename(name)
            if !clean.isEmpty { return clean }
        }
        if let suggested = response?.suggestedFilename {
            let clean = sanitizeFilename(suggested)
            if !clean.isEmpty && clean.lowercased() != "unknown" { return clean }
        }
        if let fallbackURL {
            return filename(from: fallbackURL)
        }
        return "download-\(Int(Date().timeIntervalSince1970))"
    }

    static func filenameFromContentDisposition(_ header: String) -> String? {
        // filename*=UTF-8''encoded%20name.ext  (RFC 5987, preferred)
        if let range = header.range(of: "filename*=", options: .caseInsensitive) {
            var value = String(header[range.upperBound...])
            if let semi = value.firstIndex(of: ";") { value = String(value[..<semi]) }
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            // Strip charset'' prefix.
            if let quoteRange = value.range(of: "''") {
                value = String(value[quoteRange.upperBound...])
            }
            if let decoded = value.removingPercentEncoding, !decoded.isEmpty {
                return decoded
            }
            if !value.isEmpty { return value }
        }
        if let range = header.range(of: "filename=", options: .caseInsensitive) {
            var value = String(header[range.upperBound...])
            if let semi = value.firstIndex(of: ";") { value = String(value[..<semi]) }
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            if !value.isEmpty { return value.removingPercentEncoding ?? value }
        }
        return nil
    }
}

// MARK: - URLSessionDownloadDelegate

extension DownloadManager: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let raw = downloadTask.taskDescription,
              let id = UUID(uuidString: raw) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.records.contains(where: { $0.id == id && $0.state == .downloading }) else { return }
            let now = Date()
            if let sample = self.speedSamples[id] {
                let elapsed = now.timeIntervalSince(sample.date)
                if elapsed >= 0.5 {
                    let delta = totalBytesWritten - sample.bytes
                    if delta >= 0 {
                        self.speeds[id] = Double(delta) / elapsed
                    }
                    self.speedSamples[id] = (now, totalBytesWritten)
                }
            } else {
                self.speedSamples[id] = (now, totalBytesWritten)
            }
            self.update(id) { record in
                record.bytesDownloaded = totalBytesWritten
                if totalBytesExpectedToWrite > 0 {
                    record.totalBytes = totalBytesExpectedToWrite
                }
            }
            if now.timeIntervalSince(self.lastProgressSave) > 5 {
                self.lastProgressSave = now
                self.save()
            }
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didResumeAtOffset fileOffset: Int64,
                    expectedTotalBytes: Int64) {
        guard let raw = downloadTask.taskDescription,
              let id = UUID(uuidString: raw) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.update(id) { record in
                record.bytesDownloaded = fileOffset
                if expectedTotalBytes > 0 {
                    record.totalBytes = expectedTotalBytes
                }
            }
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let raw = downloadTask.taskDescription,
              let id = UUID(uuidString: raw) else { return }

        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            let code = http.statusCode
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let name = self.records.first(where: { $0.id == id })?.filename ?? "Download"
                self.update(id) {
                    $0.state = .failed
                    $0.errorMessage = "Server returned HTTP \(code)."
                }
                self.notify(title: "Download failed", body: "\(name) (HTTP \(code))", id: id)
                self.save()
            }
            return
        }

        // The temp file is deleted when this method returns: move it now.
        // Destination is the custom folder when set/resolvable; any failure
        // there falls back to the default Downloads folder so the file is
        // never lost.
        let fallbackURL = downloadTask.originalRequest?.url ?? downloadTask.currentRequest?.url
        let wantedName = Self.filename(from: downloadTask.response, fallbackURL: fallbackURL)
        fileMoveLock.lock()
        var finalName = wantedName
        var destination = Self.downloadsURL.appendingPathComponent(wantedName)
        var moved = false
        func attemptMove(into folder: URL) -> Bool {
            let name = Self.dedupedFilename(wantedName, in: folder)
            let dest = folder.appendingPathComponent(name)
            do {
                try FileManager.default.moveItem(at: location, to: dest)
            } catch {
                // Fall back to copy (e.g. cross-volume temp locations).
                guard (try? FileManager.default.copyItem(at: location, to: dest)) != nil else {
                    return false
                }
            }
            finalName = name
            destination = dest
            return true
        }
        if let customFolder = resolvedCustomFolderURL() {
            let started = customFolder.startAccessingSecurityScopedResource()
            moved = attemptMove(into: customFolder)
            if started { customFolder.stopAccessingSecurityScopedResource() }
        }
        if !moved {
            moved = attemptMove(into: Self.downloadsURL)
        }
        fileMoveLock.unlock()

        let size = moved
            ? withSecurityAccess {
                Int64((try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
              }
            : 0

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if moved {
                self.finishedFiles[id] = finalName
                self.update(id) { record in
                    record.filename = finalName
                    record.localFilename = finalName
                    record.localPath = destination.path
                    if size > 0 {
                        record.bytesDownloaded = size
                        if record.totalBytes <= 0 { record.totalBytes = size }
                    }
                }
            } else {
                self.update(id) {
                    $0.state = .failed
                    $0.errorMessage = "Downloaded, but the file could not be saved."
                }
            }
            self.save()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let raw = task.taskDescription,
              let id = UUID(uuidString: raw) else { return }

        // Capture resume data synchronously; it rides in the error userInfo.
        var resumeData: Data?
        if let nsError = error as NSError? {
            resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        }
        if let resumeData {
            try? FileManager.default.createDirectory(at: Self.resumeDataURL, withIntermediateDirectories: true)
            try? resumeData.write(to: resumeDataFile(for: id), options: .atomic)
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.tasks[id] = nil
            self.speeds[id] = nil
            self.speedSamples[id] = nil

            if self.cancellingIDs.remove(id) != nil {
                return // user deleted it; record already gone
            }
            if self.pausingIDs.remove(id) != nil {
                return // pause() completion handler owns the state change
            }
            guard let record = self.records.first(where: { $0.id == id }) else { return }

            if let error {
                let nsError = error as NSError
                if nsError.code == NSURLErrorCancelled {
                    self.update(id) { $0.state = .paused }
                } else {
                    self.update(id) {
                        $0.state = .failed
                        $0.errorMessage = error.localizedDescription
                    }
                    self.notify(title: "Download failed", body: record.filename, id: id)
                }
            } else if let finalName = self.finishedFiles.removeValue(forKey: id) {
                try? FileManager.default.removeItem(at: self.resumeDataFile(for: id))
                let downloadedSize = max(record.totalBytes, record.bytesDownloaded)
                if downloadedSize > 0 {
                    self.totalDownloadedBytes += downloadedSize
                    UserDefaults.standard.set(Int(self.totalDownloadedBytes),
                                              forKey: "totalDownloadedBytes")
                }
                self.update(id) {
                    $0.state = .completed
                    $0.completedAt = Date()
                    $0.errorMessage = nil
                    $0.filename = finalName
                    $0.localFilename = finalName
                    if $0.totalBytes > 0 { $0.bytesDownloaded = $0.totalBytes }
                }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                self.notify(title: "Download complete", body: finalName, id: id)
            } else if record.state != .failed {
                // No error, but didFinish never delivered a file (and it was
                // not an HTTP failure already recorded above).
                self.update(id) {
                    $0.state = .failed
                    $0.errorMessage = "Download ended without a file. Tap retry."
                }
                self.notify(title: "Download failed", body: record.filename, id: id)
            }
            self.save()
            self.startNextIfNeeded()
            self.updateBadge()
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { [weak self] in
            self?.backgroundCompletionHandler?()
            self?.backgroundCompletionHandler = nil
        }
    }
}
