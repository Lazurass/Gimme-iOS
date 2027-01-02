import Combine
import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers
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
            UserDefaults.standard.set(maxSimultaneous, forKey: "maxSimultaneousV2")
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
    private var segmentedEngines: [UUID: SegmentedDownload] = [:]
    private var zipEngines: [UUID: ZipStreamExtractor] = [:]
    private var probes: [UUID: SegmentedProbe] = [:]
    /// Refreshed URLs must be range-probed before saved segment offsets are reused.
    private var freshLinkIDs: Set<UUID> = []
    /// Records the user manually started outside the schedule window.
    private var scheduleOverrideIDs: Set<UUID> = []
    private var scheduleTimer: Timer?
    private var stallTimer: Timer?
    private var stallSnapshot: [UUID: (bytes: Int64, since: Date)] = [:]
    private var autoRestartIDs: Set<UUID> = []
    private var segmentedBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var lastProgressSave = Date.distantPast
    // Progress publishing throttle: didWriteData can fire many times a
    // second; publishing each one re-renders every observing view.
    private var lastProgressPublish: [UUID: Date] = [:]
    private var pendingProgress: [UUID: (written: Int64, expected: Int64)] = [:]
    private var progressFlushScheduled: Set<UUID> = []
    private var lastLiveActivityRefresh = Date.distantPast
    private var resumeWorkItem: DispatchWorkItem?
    /// Delegate-side progress gate (see didWriteData): last time a
    /// progress callback was allowed onto the main queue, per download.
    private let progressGateLock = NSLock()
    private var lastDelegateProgress: [UUID: Date] = [:]
    private let saveQueue = DispatchQueue(label: "com.lazurass.gimme.save",
                                          qos: .utility)
    // Storage stats are read from view bodies; cache briefly so a render
    // never triggers a directory scan / filesystem stat.
    private var cachedFolderSize: (value: Int64, date: Date)?
    private var cachedFreeSpace: (value: Int64, date: Date)?
    private let fileMoveLock = NSLock()

    var activeCount: Int { records.filter { $0.isActive }.count }

    // MARK: - Paths

    static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    static var downloadsURL: URL { documentsURL.appendingPathComponent("Downloads", isDirectory: true) }
    private static var resumeDataURL: URL { documentsURL.appendingPathComponent("ResumeData", isDirectory: true) }
    private static var recordsURL: URL { documentsURL.appendingPathComponent("downloads.json") }
    private static var segmentedURL: URL { documentsURL.appendingPathComponent("Segmented", isDirectory: true) }

    private func partialFileURL(for id: UUID) -> URL {
        Self.segmentedURL.appendingPathComponent(id.uuidString + ".part")
    }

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
        let storedMax = defaults.object(forKey: "maxSimultaneousV2") as? Int ?? 2
        maxSimultaneous = min(5, max(1, storedMax))
        notificationsEnabled = defaults.object(forKey: "notificationsEnabled") as? Bool ?? true
        customFolderName = defaults.string(forKey: "gimmeDownloadFolderName")
        if defaults.object(forKey: "totalDownloadedBytes") != nil {
            totalDownloadedBytes = Int64(defaults.integer(forKey: "totalDownloadedBytes"))
        }
        super.init()

        try? FileManager.default.createDirectory(at: Self.downloadsURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Self.resumeDataURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Self.segmentedURL, withIntermediateDirectories: true)
        records = Self.loadRecords()
        if defaults.object(forKey: "totalDownloadedBytes") == nil {
            totalDownloadedBytes = records
                .filter { $0.state == .completed }
                .reduce(0) { $0 + max($1.totalBytes, $1.bytesDownloaded) }
            defaults.set(Int(totalDownloadedBytes), forKey: "totalDownloadedBytes")
        }

        let config = URLSessionConfiguration.background(withIdentifier: "com.lazurass.gimme.background")
        config.isDiscretionary = false
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 7 * 24 * 3600
        config.waitsForConnectivity = true
        config.sessionSendsLaunchEvents = true
        // Cellular is enforced per-request so the setting can change live.
        config.allowsCellularAccess = true
        // "Download threads" setting; read once at launch (Settings notes this).
        let storedThreads = defaults.object(forKey: "gimmeThreads") as? Int ?? 8
        if storedThreads > 0 {
            config.httpMaximumConnectionsPerHost = min(16, storedThreads)
        } // 0 = Auto: leave the system default
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)

        reconcileWithSession()
        updateBadge()
        // Scheduler: check every 30s and whenever the app becomes active,
        // so queued downloads start when the window opens.
        scheduleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.startNextIfNeeded()
        }
        // Stall watchdog: a download with zero byte progress for 45s is
        // auto-restarted (same as pause+resume, resume data kept), so a
        // stuck 10 GB file unsticks itself instead of waiting on the user.
        stallTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.checkStalls()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
            // Resume must be a near-no-op for the first second: the
            // freeze on reopen was everything landing on the resume
            // frame at once. Coalesce rapid foreground/background
            // flips into one deferred pass.
            guard let self else { return }
            self.resumeWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard UIApplication.shared.applicationState == .active
                else { return }
                self?.startNextIfNeeded()
                self?.refreshLiveActivity()
            }
            self.resumeWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2,
                                          execute: work)
        }
    }

    private static func loadRecords() -> [DownloadRecord] {
        // Cap: a corrupt/runaway records file must never stall launch.
        let size = (try? FileManager.default.attributesOfItem(
            atPath: recordsURL.path))?[.size] as? NSNumber
        guard (size?.int64Value ?? 0) <= 16 * 1024 * 1024,
              let data = try? Data(contentsOf: recordsURL),
              let decoded = try? JSONDecoder().decode([DownloadRecord].self, from: data) else {
            return []
        }
        return decoded
    }

    private func save() {
        // Encode + write off the main thread; serial queue keeps order.
        let snapshot = records
        saveQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: Self.recordsURL, options: .atomic)
        }
    }

    /// Reattach to background tasks that survived app termination and fix up
    /// records whose tasks are gone.
    private func reconcileWithSession() {
        session.getAllTasks { [weak self] allTasks in
            DispatchQueue.main.async {
                guard let self else { return }
                // Batch all record fix-ups into ONE @Published assignment.
                // Mutating records[index] per record published + re-rendered
                // every observing view per record during launch.
                var updated = self.records
                func mutate(_ id: UUID, _ change: (inout DownloadRecord) -> Void) {
                    if let index = updated.firstIndex(where: { $0.id == id }) {
                        change(&updated[index])
                    }
                }
                var liveIDs: Set<UUID> = []
                for task in allTasks {
                    guard let downloadTask = task as? URLSessionDownloadTask,
                          let raw = task.taskDescription,
                          let id = UUID(uuidString: raw),
                          updated.contains(where: { $0.id == id }) else { continue }
                    liveIDs.insert(id)
                    self.tasks[id] = downloadTask
                    mutate(id) { record in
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
                for record in updated {
                    switch record.state {
                    case .downloading where record.segmentState != nil
                        && !liveIDs.contains(record.id):
                        // Segmented downloads live in-process; if we were
                        // killed, persisted segment offsets resume them.
                        if FileManager.default.fileExists(
                            atPath: self.partialFileURL(for: record.id).path) {
                            mutate(record.id) { $0.state = .queued }
                        } else {
                            mutate(record.id) {
                                $0.state = .failed
                                $0.segmentState = nil
                                $0.errorMessage = "Interrupted. Tap retry to download again."
                            }
                        }
                    case .downloading where record.archiveMode == "stream"
                        && !liveIDs.contains(record.id):
                        // Stream-extract resumes: finished entries on
                        // disk are skipped, the zip was never stored.
                        mutate(record.id) { $0.state = .queued }
                    case .downloading where !liveIDs.contains(record.id):
                        if let url = self.fileURL(for: record),
                           FileManager.default.fileExists(atPath: url.path) {
                            mutate(record.id) { $0.state = .completed }
                        } else {
                            mutate(record.id) {
                                $0.state = .failed
                                $0.errorMessage = "Interrupted. Tap retry to download again."
                            }
                        }
                    case .completed:
                        if let url = self.fileURL(for: record),
                           !FileManager.default.fileExists(atPath: url.path) {
                            mutate(record.id) {
                                $0.state = .failed
                                $0.errorMessage = "File was deleted outside Gimme."
                            }
                        }
                    default:
                        break
                    }
                }
                if updated != self.records {
                    self.records = updated
                }
                self.save()
                self.updateBadge()
                // Defer auto-resume (segmented engines / probes) until
                // after the first frames render — launch must paint first.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.startNextIfNeeded()
                }
            }
        }
    }

    // MARK: - Public actions (call on main)

    @discardableResult
    /// Existing record this URL/filename would duplicate, if any.
    func findDuplicate(url: URL, suggestedName: String? = nil) -> DownloadRecord? {
        if let same = records.first(where: { $0.urlString == url.absoluteString }) {
            return same
        }
        let name = suggestedName ?? Self.filename(from: url)
        return records.first {
            $0.state == .completed && $0.filename == name && $0.totalBytes > 0
        }
    }

    func addDownload(url: URL, headers: [String: String] = [:],
                     suggestedName: String? = nil, allowDuplicate: Bool = false,
                     isSocial: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        requestNotificationPermissionIfNeeded()
        let name = suggestedName.flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.filename(from: url)
        let duplicate = allowDuplicate ? nil : findDuplicate(url: url, suggestedName: suggestedName)
        var record = DownloadRecord(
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
        record.duplicateOf = duplicate?.id
        record.isSocial = isSocial ? true : nil
        if !isSocial, (name as NSString).pathExtension.lowercased() == "zip"
            || (!isSocial && url.pathExtension.lowercased() == "zip") {
            let mode = UserDefaults.standard.string(forKey: "gimmeZipMode")
                ?? "stream"
            record.archiveMode = mode == "normal" ? nil : mode
        }
        records.insert(record, at: 0)
        save()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        startNextIfNeeded()
        updateBadge()
        return true
    }

    /// A file the browser already downloaded natively (blob/data/POST):
    /// record it as completed so it shows in Downloads and Library.
    func registerCompletedFile(at fileURL: URL, filename: String) {
        let size = (try? FileManager.default.attributesOfItem(
            atPath: fileURL.path))?[.size] as? NSNumber
        let record = DownloadRecord(
            id: UUID(),
            urlString: fileURL.absoluteString,
            filename: filename,
            state: .completed,
            bytesDownloaded: size?.int64Value ?? 0,
            totalBytes: size?.int64Value ?? 0,
            createdAt: Date(),
            completedAt: Date(),
            errorMessage: nil,
            localFilename: fileURL.lastPathComponent,
            localPath: fileURL.path,
            headers: [:]
        )
        records.insert(record, at: 0)
        save()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        updateBadge()
    }

    private func checkStalls() {
        let now = Date()
        for record in records where record.state == .downloading {
            if let snap = stallSnapshot[record.id], snap.bytes == record.bytesDownloaded {
                guard now.timeIntervalSince(snap.since) >= (record.bytesDownloaded == 0 ? 20 : 45) else { continue }
                stallSnapshot[record.id] = (record.bytesDownloaded, now)
                restartStalled(record)
            } else {
                stallSnapshot[record.id] = (record.bytesDownloaded, now)
            }
        }
        let active = Set(records.filter { $0.state == .downloading }.map(\.id))
        stallSnapshot = stallSnapshot.filter { active.contains($0.key) }
    }

    private func restartStalled(_ record: DownloadRecord) {
        if let engine = zipEngines[record.id] {
            autoRestartIDs.insert(record.id)
            engine.cancel() // completion requeues via autoRestartIDs
            return
        }
        if let engine = segmentedEngines.removeValue(forKey: record.id) {
            engine.stop(reportProgress: false)
            if record.bytesDownloaded == 0 {
                update(record.id) { $0.segmentState = nil; $0.errorMessage = nil }
                if let fresh = records.first(where: { $0.id == record.id }) { _ = startBackgroundTask(for: fresh) }
                save(); updateSegmentedBackgroundTask(); return
            }
            update(record.id) { $0.state = .queued; $0.errorMessage = nil }
            save(); startNextIfNeeded(); updateSegmentedBackgroundTask()
            return
        }
        guard let task = tasks[record.id] else { return }
        autoRestartIDs.insert(record.id)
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
                self.autoRestartIDs.remove(record.id)
                if let current = self.records.first(where: { $0.id == record.id }),
                   current.state == .downloading {
                    self.update(record.id) { $0.state = .queued; $0.errorMessage = nil }
                }
                self.save(); self.startNextIfNeeded(); self.updateBadge()
            }
        })
    }

    func pause(_ record: DownloadRecord) {
        if let engine = zipEngines.removeValue(forKey: record.id) {
            speeds[record.id] = nil
            speedSamples[record.id] = nil
            engine.cancel() // completion flips state to paused
            return
        }
        if let probe = probes.removeValue(forKey: record.id) {
            probe.cancel()
            update(record.id) { $0.state = .paused }
            save()
            startNextIfNeeded()
            updateBadge()
            refreshLiveActivity()
            return
        }
        if let engine = segmentedEngines.removeValue(forKey: record.id) {
            speeds[record.id] = nil
            speedSamples[record.id] = nil
            engine.stop() // reports final segment state via onProgress
            update(record.id) { $0.state = .paused }
            save()
            startNextIfNeeded()
            updateBadge()
            refreshLiveActivity()
            updateSegmentedBackgroundTask()
            return
        }
        guard record.state == .downloading, let task = tasks[record.id] else {
            if record.state == .queued || record.state == .scheduled {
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

    /// Manual override: start a scheduled download right now.
    func startNow(_ record: DownloadRecord) {
        scheduleOverrideIDs.insert(record.id)
        update(record.id) { $0.afterID = nil }
        if record.state == .scheduled || record.state == .paused {
            update(record.id) {
                $0.state = .queued
                $0.errorMessage = nil
            }
            save()
        }
        startNextIfNeeded()
        updateBadge()
    }

    func scheduleSettingsChanged() {
        startNextIfNeeded()
    }

    /// Store a computed SHA-256 (feeds the duplicate detector).
    func setSHA256(_ hash: String, for id: UUID) {
        let otherID = records.first(where: { $0.id != id && $0.sha256 == hash })?.id
        update(id) { record in
            record.sha256 = hash
            if record.duplicateOf == nil, let otherID {
                record.duplicateOf = otherID
            }
        }
        save()
    }

    func delete(_ record: DownloadRecord) {
        probes.removeValue(forKey: record.id)?.cancel()
        zipEngines.removeValue(forKey: record.id)?.cancel()
        segmentedEngines.removeValue(forKey: record.id)?.stop(reportProgress: false)
        if let extracted = record.extractedPath {
            withSecurityAccess {
                try? FileManager.default.removeItem(atPath: extracted)
            }
        }
        try? FileManager.default.removeItem(at: partialFileURL(for: record.id))
        scheduleOverrideIDs.remove(record.id)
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
        refreshLiveActivity()
        updateSegmentedBackgroundTask()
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
        if let cached = cachedFolderSize,
           Date().timeIntervalSince(cached.date) < 10 {
            return cached.value
        }
        let value = scanCurrentFolder().reduce(0) { $0 + $1.size }
        cachedFolderSize = (value, Date())
        return value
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

    // MARK: - File locker
    //
    // Locked files move to Application Support/Locked (not exposed in the
    // Files app, unlike Documents) behind a Face ID / passcode gate in the
    // Library. This is hiding + auth, not encryption.

    static var lockedURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask)[0]
        return support.appendingPathComponent("Locked", isDirectory: true)
    }

    func lockedFiles() -> [FolderFile] {
        try? FileManager.default.createDirectory(at: Self.lockedURL,
                                                 withIntermediateDirectories: true)
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: Self.lockedURL, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]) else { return [] }
        return items.compactMap { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true { return nil }
            return FolderFile(url: url,
                              size: Int64(values?.fileSize ?? 0),
                              modifiedAt: values?.contentModificationDate ?? .distantPast)
        }.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
    }

    @discardableResult
    func lockRecord(_ record: DownloadRecord) -> Bool {
        guard let source = fileURL(for: record) else { return false }
        try? FileManager.default.createDirectory(at: Self.lockedURL,
                                                 withIntermediateDirectories: true)
        let destName = Self.dedupedFilename(source.lastPathComponent, in: Self.lockedURL)
        let dest = Self.lockedURL.appendingPathComponent(destName)
        let moved = withSecurityAccess { () -> Bool in
            do { try FileManager.default.moveItem(at: source, to: dest); return true }
            catch { return false }
        }
        guard moved else { return false }
        update(record.id) {
            $0.isLocked = true
            $0.filename = destName
            $0.localFilename = destName
            $0.localPath = dest.path
        }
        save()
        return true
    }

    @discardableResult
    func unlockRecord(_ record: DownloadRecord) -> Bool {
        guard let source = fileURL(for: record) else { return false }
        let folder = currentDownloadFolderURL()
        var dest = folder.appendingPathComponent(source.lastPathComponent)
        let moved = withSecurityAccess { () -> Bool in
            let name = Self.dedupedFilename(source.lastPathComponent, in: folder)
            dest = folder.appendingPathComponent(name)
            do { try FileManager.default.moveItem(at: source, to: dest); return true }
            catch { return false }
        }
        guard moved else { return false }
        update(record.id) {
            $0.isLocked = false
            $0.filename = dest.lastPathComponent
            $0.localFilename = dest.lastPathComponent
            $0.localPath = dest.path
        }
        save()
        return true
    }

    @discardableResult
    func lockOrphanFile(at url: URL) -> Bool {
        try? FileManager.default.createDirectory(at: Self.lockedURL,
                                                 withIntermediateDirectories: true)
        let destName = Self.dedupedFilename(url.lastPathComponent, in: Self.lockedURL)
        let dest = Self.lockedURL.appendingPathComponent(destName)
        return withSecurityAccess {
            do { try FileManager.default.moveItem(at: url, to: dest); return true }
            catch { return false }
        }
    }

    @discardableResult
    func unlockOrphanFile(at url: URL) -> Bool {
        let folder = currentDownloadFolderURL()
        return withSecurityAccess {
            let name = Self.dedupedFilename(url.lastPathComponent, in: folder)
            do {
                try FileManager.default.moveItem(
                    at: url, to: folder.appendingPathComponent(name))
                return true
            } catch { return false }
        }
    }

    func freeSpace() -> Int64 {
        if let cached = cachedFreeSpace,
           Date().timeIntervalSince(cached.date) < 10 {
            return cached.value
        }
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: Self.documentsURL.path)
        let value = (attrs?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        cachedFreeSpace = (value, Date())
        return value
    }

    // MARK: - Scheduler

    var scheduleEnabled: Bool {
        UserDefaults.standard.bool(forKey: "gimmeScheduleEnabled")
    }
    /// Minutes since midnight; defaults 00:00-07:00.
    var scheduleStartMinutes: Int {
        UserDefaults.standard.object(forKey: "gimmeScheduleStart") as? Int ?? 0
    }
    var scheduleEndMinutes: Int {
        UserDefaults.standard.object(forKey: "gimmeScheduleEnd") as? Int ?? 7 * 60
    }

    func isWithinScheduleWindow(now: Date = Date()) -> Bool {
        guard scheduleEnabled else { return true }
        let components = Calendar.current.dateComponents([.hour, .minute], from: now)
        let minutes = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        let start = scheduleStartMinutes
        let end = scheduleEndMinutes
        if start == end { return true }
        if start < end { return minutes >= start && minutes < end }
        return minutes >= start || minutes < end // overnight window
    }

    var scheduleWindowText: String {
        func format(_ minutes: Int) -> String {
            String(format: "%02d:%02d", minutes / 60, minutes % 60)
        }
        return "\(format(scheduleStartMinutes))–\(format(scheduleEndMinutes))"
    }

    // MARK: - Order and link updates

    /// The unfinished download this one is waiting for, if any.
    func waitingOn(_ record: DownloadRecord) -> DownloadRecord? {
        guard let id = record.afterID else { return nil }
        return records.first { $0.id == id && $0.state != .completed }
    }

    /// Unfinished downloads this one may wait for (no loops).
    func canFollow(_ record: DownloadRecord) -> [DownloadRecord] {
        records.filter { other in
            guard other.id != record.id, other.state != .completed else { return false }
            var next: DownloadRecord? = other
            var steps = 0
            while let current = next, steps <= records.count {
                if current.afterID == record.id { return false }
                next = records.first { $0.id == current.afterID }
                steps += 1
            }
            return true
        }
    }

    func setStart(_ record: DownloadRecord, after other: DownloadRecord?) {
        update(record.id) { $0.afterID = other?.id }
        save()
        guard other != nil, record.state == .downloading else {
            startNextIfNeeded()
            return
        }
        pause(record)
        // Pausing writes resume data asynchronously; queue it again after.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self,
                  let current = self.records.first(where: { $0.id == record.id }) else { return }
            self.resume(current)
        }
    }

    /// Swap in a fresh link for a paused or failed download. Multi-connection
    /// downloads keep their progress; single-connection ones start over.
    @discardableResult
    func updateLink(_ record: DownloadRecord, to text: String) -> Bool {
        let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard record.state == .paused || record.state == .failed,
              let url = URL(string: link), url.host != nil,
              url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https"
        else { return false }
        try? FileManager.default.removeItem(at: resumeDataFile(for: record.id))
        if let oldURL = record.url, oldURL.host?.caseInsensitiveCompare(url.host ?? "") != .orderedSame {
            // Do not forward credentials scoped to the old host to a refreshed CDN URL.
            update(record.id) { item in
                item.headers = item.headers.filter {
                    !["cookie", "authorization", "proxy-authorization"].contains($0.key.lowercased())
                }
            }
        }
        if record.segmentState != nil { freshLinkIDs.insert(record.id) }
        update(record.id) {
            $0.urlString = url.absoluteString
            $0.errorMessage = nil
            $0.state = .queued
            if $0.segmentState == nil { $0.bytesDownloaded = 0; $0.totalBytes = 0 }
        }
        save()
        startNextIfNeeded()
        updateBadge()
        return true
    }

    // MARK: - Queue engine (main queue only)

    private func startNextIfNeeded() {
        // Nothing queued/scheduled = nothing to do; the 30s timer and
        // resume pass must not publish/re-render for no reason.
        guard records.contains(where: {
            $0.state == .queued || $0.state == .scheduled
        }) else { return }
        // Scheduler gate: outside the window, queued downloads park as
        // .scheduled (unless manually overridden with Start Now).
        if scheduleEnabled, !isWithinScheduleWindow() {
            var changed = false
            for record in records where record.state == .queued
                && !scheduleOverrideIDs.contains(record.id) {
                update(record.id) { $0.state = .scheduled }
                changed = true
            }
            if changed { save(); updateBadge() }
        } else {
            var changed = false
            for record in records where record.state == .scheduled {
                update(record.id) { $0.state = .queued }
                changed = true
            }
            if changed { save() }
        }
        let running = records.filter { $0.state == .downloading }.count
        var slots = maxSimultaneous - running
        guard slots > 0 else { return }
        // Oldest queued first.
        let queued = records.filter { $0.state == .queued && waitingOn($0) == nil }
            .sorted { $0.createdAt < $1.createdAt }
        for record in queued {
            guard slots > 0 else { break }
            if startTask(for: record) {
                slots -= 1
            }
        }
    }

    /// Connections-per-file setting; Auto (0) means 8 for segmented.
    private var segmentedConnectionsSetting: Int {
        let stored = UserDefaults.standard.object(forKey: "gimmeThreads") as? Int ?? 8
        return stored == 0 ? 8 : min(16, max(1, stored))
    }

    private func startTask(for record: DownloadRecord) -> Bool {
        if record.archiveMode == "stream" {
            return beginStreamExtract(record: record)
        }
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
        // Resume an existing segmented download directly.
        if let state = record.segmentState, !freshLinkIDs.contains(record.id) {
            return beginSegmented(record: record, state: state)
        }
        // Segmented path: connections > 1 and not known-small. A one-byte
        // range probe decides; anything unsuitable falls back to the
        // background single-connection session.
        let connections = segmentedConnectionsSetting
        let knownSmall = record.totalBytes > 0 && record.totalBytes <= 2 * 1024 * 1024
        let hasResumeData = FileManager.default.fileExists(
            atPath: resumeDataFile(for: record.id).path)
        if connections > 1, !knownSmall, !hasResumeData, record.url != nil {
            update(record.id) {
                $0.state = .downloading
                $0.errorMessage = nil
            }
            save()
            refreshLiveActivity()
            let probe = SegmentedProbe()
            probes[record.id] = probe
            probe.start(record: record, allowCellular: allowCellular) { [weak self] outcome in
                guard let self else { return }
                self.probes[record.id] = nil
                guard let current = self.records.first(where: { $0.id == record.id }),
                      current.state == .downloading else { return }
                let isFreshLink = self.freshLinkIDs.remove(record.id) != nil
                switch outcome {
                case .segmented(let total, let responseFilename, let mimeType)
                    where total > 2 * 1024 * 1024:
                    if total - current.bytesDownloaded > self.freeSpace() {
                        self.update(record.id) {
                            $0.state = .failed
                            $0.errorMessage = "Not enough storage for this download."
                        }
                        self.save()
                        self.startNextIfNeeded()
                        self.updateBadge()
                        self.refreshLiveActivity()
                        return
                    }
                    let oldState = isFreshLink ? current.segmentState : nil
                    let state: SegmentedState
                    if var saved = oldState, saved.totalBytes == total {
                        // Same-sized range-capable file: retain verified byte offsets.
                        if let responseFilename { saved.responseFilename = responseFilename }
                        if let mimeType { saved.mimeType = mimeType }
                        state = saved
                    } else {
                        if isFreshLink {
                            try? FileManager.default.removeItem(at: self.partialFileURL(for: record.id))
                        }
                        state = SegmentedDownload.makeState(
                            totalBytes: total, connections: connections,
                            responseFilename: responseFilename, mimeType: mimeType)
                    }
                    self.update(record.id) {
                        $0.totalBytes = total
                        $0.bytesDownloaded = state.bytesDownloaded
                        $0.segmentState = state
                        $0.mimeType = mimeType ?? $0.mimeType
                    }
                    self.save()
                    if let refreshed = self.records.first(where: { $0.id == record.id }) {
                        _ = self.beginSegmented(record: refreshed, state: state)
                    }
                default:
                    if isFreshLink {
                        // Fresh URL is not range-capable: discard stale offsets and
                        // restart with the regular URLSession download task.
                        try? FileManager.default.removeItem(at: self.partialFileURL(for: record.id))
                        self.update(record.id) {
                            $0.segmentState = nil
                            $0.bytesDownloaded = 0
                            $0.totalBytes = 0
                        }
                        if let fresh = self.records.first(where: { $0.id == record.id }) {
                            _ = self.startBackgroundTask(for: fresh)
                        }
                    } else {
                        _ = self.startBackgroundTask(for: current)
                    }
                }
            }
            return true
        }
        return startBackgroundTask(for: record)
    }


    // MARK: - ZIP stream-extract / extract+delete

    private func beginStreamExtract(record: DownloadRecord) -> Bool {
        guard let url = record.url else { return false }
        update(record.id) {
            $0.state = .downloading
            $0.errorMessage = nil
        }
        save()
        refreshLiveActivity()
        let engine = ZipStreamExtractor()
        zipEngines[record.id] = engine
        beginAccessForFile() // hold custom-folder access for the task
        let parent = currentDownloadFolderURL()
        let existing = record.extractedPath.map { URL(fileURLWithPath: $0) }
        let cellular = allowCellular
        let free = freeSpace()
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let result = try await engine.run(
                    url: url, headers: record.headers,
                    archiveName: record.filename,
                    destinationParent: parent, existingFolder: existing,
                    allowCellular: cellular, freeSpace: free,
                    onFolder: { folder in
                        DispatchQueue.main.async {
                            self?.update(record.id) {
                                $0.extractedPath = folder.path
                            }
                            self?.save()
                        }
                    },
                    progress: { done, total, _ in
                        DispatchQueue.main.async {
                            guard let self,
                                  self.zipEngines[record.id] != nil else { return }
                            self.update(record.id) {
                                $0.bytesDownloaded = done
                                $0.totalBytes = total
                            }
                            self.refreshLiveActivity()
                        }
                    })
                await MainActor.run {
                    guard let self else { return }
                    self.zipEngines[record.id] = nil
                    self.speeds[record.id] = nil
                    self.totalDownloadedBytes += result.totalCompressed
                    UserDefaults.standard.set(Int(self.totalDownloadedBytes),
                                              forKey: "totalDownloadedBytes")
                    self.update(record.id) {
                        $0.state = .completed
                        $0.completedAt = Date()
                        $0.errorMessage = nil
                        $0.filename = result.folder.lastPathComponent
                        $0.localFilename = result.folder.lastPathComponent
                        $0.localPath = result.folder.path
                        $0.extractedPath = result.folder.path
                        $0.bytesDownloaded = result.totalCompressed
                        $0.totalBytes = result.totalCompressed
                    }
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    self.notify(title: "Stream-extract complete",
                                body: result.folder.lastPathComponent, id: record.id)
                    self.save()
                    self.startNextIfNeeded()
                    self.updateBadge()
                    self.refreshLiveActivity()
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    let wasEngine = self.zipEngines.removeValue(forKey: record.id)
                    self.speeds[record.id] = nil
                    guard self.records.contains(where: { $0.id == record.id })
                    else { return }
                    if let zipError = error as? ZipStreamError,
                       case .cancelled = zipError {
                        // User pause (or delete, handled above).
                        if self.autoRestartIDs.remove(record.id) != nil {
                            self.update(record.id) { $0.state = .queued; $0.errorMessage = nil }
                            self.save(); self.startNextIfNeeded()
                        } else if wasEngine != nil {
                            self.update(record.id) { $0.state = .paused }
                        }
                    } else {
                        self.update(record.id) {
                            $0.state = .failed
                            $0.errorMessage = error.localizedDescription
                        }
                        self.notify(title: "Stream-extract failed",
                                    body: record.filename, id: record.id)
                    }
                    self.save()
                    self.startNextIfNeeded()
                    self.updateBadge()
                    self.refreshLiveActivity()
                }
            }
        }
        return true
    }

    /// "extractDelete" mode: zip downloaded normally, now extract it
    /// into a folder and delete the zip so only the files remain.
    private func autoExtractAndDelete(id: UUID) {
        guard let record = records.first(where: { $0.id == id }),
              record.archiveMode == "extractDelete",
              let archive = fileURL(for: record),
              (archive.pathExtension.lowercased() == "zip") else { return }
        update(id) { $0.errorMessage = "Extracting…" }
        save()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try ArchiveExtractor.extract(
                    archive: archive, control: ArchiveExtractControl(),
                    progress: { _, _ in })
            }
            DispatchQueue.main.async {
                guard let self,
                      self.records.contains(where: { $0.id == id }) else { return }
                switch result {
                case .success(let extracted):
                    self.withSecurityAccess {
                        try? FileManager.default.removeItem(at: archive)
                    }
                    self.update(id) {
                        $0.filename = extracted.destination.lastPathComponent
                        $0.localFilename = extracted.destination.lastPathComponent
                        $0.localPath = extracted.destination.path
                        $0.extractedPath = extracted.destination.path
                        $0.errorMessage = nil
                    }
                    self.notify(title: "Extracted, ZIP deleted",
                                body: extracted.destination.lastPathComponent,
                                id: id)
                case .failure(let error):
                    // Keep the zip; user can extract manually.
                    self.update(id) {
                        $0.errorMessage = "Extract failed, ZIP kept: \(error.localizedDescription)"
                    }
                }
                self.save()
                self.updateBadge()
                self.refreshLiveActivity()
            }
        }
    }


    func applyConnectionsLive() {
        let n = segmentedConnectionsSetting
        for (id, engine) in Array(segmentedEngines) {
            guard let record = records.first(where: { $0.id == id }), let old = record.segmentState, old.connections != n else { continue }
            engine.stop(reportProgress: false); segmentedEngines[id] = nil
            var segs: [DownloadSegment] = []; var remaining: [(Int64,Int64)] = []
            for seg in old.segments {
                if seg.downloaded > 0 { segs.append(DownloadSegment(start: seg.start, end: seg.start + seg.downloaded - 1, downloaded: seg.downloaded)) }
                if !seg.isComplete { remaining.append((seg.nextOffset, seg.end)) }
            }
            let totalRemaining = remaining.reduce(Int64(0)) { $0 + ($1.1 - $1.0 + 1) }
            var chunks: [DownloadSegment] = []
            if totalRemaining > 0 {
                let chunkSize = max(Int64(1), totalRemaining / Int64(max(1,n)))
                for (a,b) in remaining { var cur = a; while cur <= b { let e = min(b, cur + chunkSize - 1); chunks.append(DownloadSegment(start: cur, end: e, downloaded: 0)); cur = e + 1 } }
            }
            var state = old; state.connections = n; state.segments = segs + chunks
            update(id) { $0.segmentState = state }
            if let fresh = records.first(where: { $0.id == id }) { _ = beginSegmented(record: fresh, state: state) }
        }
        save()
    }

    private func beginSegmented(record: DownloadRecord, state: SegmentedState) -> Bool {
        // Guard against corrupt persisted state (negative/huge totals trap
        // on UInt64 conversion in the engine; empty segments fake-complete).
        let valid = state.totalBytes > 0
            && state.totalBytes <= 512 * 1024 * 1024 * 1024
            && !state.segments.isEmpty
            && state.segments.allSatisfy {
                $0.start >= 0 && $0.end >= $0.start
                    && $0.end < state.totalBytes
                    && $0.downloaded >= 0 && $0.downloaded <= $0.length
            }
        guard valid else {
            update(record.id) {
                $0.state = .failed
                $0.segmentState = nil
                $0.errorMessage = "Download state was corrupted. Tap retry to download again."
            }
            save()
            return false
        }
        update(record.id) {
            $0.state = .downloading
            $0.errorMessage = nil
            $0.totalBytes = state.totalBytes
            $0.bytesDownloaded = state.bytesDownloaded
            $0.segmentState = state
        }
        save()
        let engine = SegmentedDownload(
            record: record, state: state,
            partialURL: partialFileURL(for: record.id),
            allowCellular: allowCellular,
            onProgress: { [weak self] newState in
                self?.segmentedProgress(id: record.id, state: newState)
            },
            onComplete: { [weak self] in
                self?.segmentedCompleted(id: record.id)
            },
            onFail: { [weak self] message in
                self?.segmentedFailed(id: record.id, message: message)
            })
        segmentedEngines[record.id] = engine
        engine.start()
        updateSegmentedBackgroundTask()
        refreshLiveActivity()
        return true
    }

    /// Publish a speed only when it actually moved (dict assignment
    /// invalidates observers even for an identical value).
    private func setSpeed(_ value: Double, for id: UUID) {
        if let old = speeds[id], old > 0,
           abs(value - old) / old < 0.05 {
            return
        }
        speeds[id] = value
    }

    private func segmentedProgress(id: UUID, state: SegmentedState) {
        guard records.contains(where: { $0.id == id }) else { return }
        let now = Date()
        let bytes = state.bytesDownloaded
        if let sample = speedSamples[id] {
            let elapsed = now.timeIntervalSince(sample.date)
            if elapsed >= 0.5 {
                let delta = bytes - sample.bytes
                if delta >= 0 { setSpeed(Double(delta) / elapsed, for: id) }
                speedSamples[id] = (now, bytes)
            }
        } else {
            speedSamples[id] = (now, bytes)
        }
        update(id) { record in
            record.segmentState = state
            record.bytesDownloaded = bytes
            record.totalBytes = state.totalBytes
            if let mime = state.mimeType { record.mimeType = mime }
        }
        if now.timeIntervalSince(lastProgressSave) > 5 {
            lastProgressSave = now
            save()
        }
        refreshLiveActivity()
    }

    private func segmentedCompleted(id: UUID) {
        segmentedEngines[id] = nil
        speeds[id] = nil
        speedSamples[id] = nil
        guard let record = records.first(where: { $0.id == id }) else { return }
        let partial = partialFileURL(for: id)
        let state = record.segmentState
        let size = ArchiveExtractor.fileSize(partial)
        guard let state, size == state.totalBytes else {
            update(id) {
                $0.state = .failed
                $0.errorMessage = "Downloaded file size mismatch. Tap retry to resume."
            }
            save()
            startNextIfNeeded()
            updateBadge()
            refreshLiveActivity()
            updateSegmentedBackgroundTask()
            return
        }
        // Final filename: Content-Disposition from the probe wins, then the
        // record name; restore a missing extension from MIME/URL.
        var wanted = record.isSocial == true ? record.filename
            : state.responseFilename.map { Self.sanitizeFilename($0) }
                .flatMap { $0.isEmpty ? nil : $0 } ?? record.filename
        wanted = Self.ensuringExtension(wanted, mimeType: state.mimeType ?? record.mimeType,
                                        url: record.url)
        if Self.cleanFilenamesEnabled {
            wanted = Self.cleanFilename(wanted)
        }
        fileMoveLock.lock()
        var finalName = wanted
        var destination = Self.downloadsURL.appendingPathComponent(wanted)
        var moved = false
        func attemptMove(into folder: URL) -> Bool {
            let name = Self.dedupedFilename(wanted, in: folder)
            let dest = folder.appendingPathComponent(name)
            do {
                try FileManager.default.moveItem(at: partial, to: dest)
            } catch {
                guard (try? FileManager.default.copyItem(at: partial, to: dest)) != nil
                else { return false }
                try? FileManager.default.removeItem(at: partial)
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
        if !moved { moved = attemptMove(into: Self.downloadsURL) }
        fileMoveLock.unlock()

        if moved {
            totalDownloadedBytes += state.totalBytes
            UserDefaults.standard.set(Int(totalDownloadedBytes),
                                      forKey: "totalDownloadedBytes")
            update(id) {
                $0.state = .completed
                $0.completedAt = Date()
                $0.errorMessage = nil
                $0.filename = finalName
                $0.localFilename = finalName
                $0.localPath = destination.path
                $0.bytesDownloaded = state.totalBytes
                $0.totalBytes = state.totalBytes
                $0.segmentState = nil
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            notify(title: "Download complete", body: finalName, id: id)
            saveToPhotosIfSocial(id: id)
            autoExtractAndDelete(id: id)
        } else {
            update(id) {
                $0.state = .failed
                $0.errorMessage = "Downloaded, but the file could not be saved."
            }
        }
        save()
        startNextIfNeeded()
        updateBadge()
        refreshLiveActivity()
        updateSegmentedBackgroundTask()
    }

    private func segmentedFailed(id: UUID, message: String) {
        segmentedEngines[id] = nil
        speeds[id] = nil
        speedSamples[id] = nil
        guard let record = records.first(where: { $0.id == id }),
              record.state == .downloading else { return }
        // Server ignored Range (HTTP 200 full file): fall back single.
        let expired = message.contains("HTTP 403") || message.contains("HTTP 410")
        if message.contains("HTTP 200") || (expired && record.bytesDownloaded == 0) {
            update(id) { $0.segmentState = nil; $0.bytesDownloaded = 0; $0.errorMessage = nil }
            if let fresh = records.first(where: { $0.id == id }) { _ = startBackgroundTask(for: fresh) }
            save(); return
        }
        update(id) {
            $0.state = .failed
            $0.errorMessage = expired ? "Link expired (403). Use Update link to continue." : message
        }
        notify(title: "Download failed", body: record.filename, id: id)
        save()
        startNextIfNeeded()
        updateBadge()
        refreshLiveActivity()
        updateSegmentedBackgroundTask()
    }

    /// Segmented downloads run in-process; hold a background-task grace
    /// period while any are active (keep-alive toggle extends this).
    private func updateSegmentedBackgroundTask() {
        if segmentedEngines.isEmpty {
            if segmentedBackgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(segmentedBackgroundTask)
                segmentedBackgroundTask = .invalid
            }
        } else if segmentedBackgroundTask == .invalid {
            segmentedBackgroundTask = UIApplication.shared.beginBackgroundTask(
                withName: "GimmeSegmentedDownloads") { [weak self] in
                guard let self, self.segmentedBackgroundTask != .invalid else { return }
                UIApplication.shared.endBackgroundTask(self.segmentedBackgroundTask)
                self.segmentedBackgroundTask = .invalid
            }
        }
    }

    // MARK: - Live Activity

    func refreshLiveActivity() {
        let active = records.filter { $0.state == .downloading }
        guard !active.isEmpty else {
            lastLiveActivityRefresh = .distantPast
            LiveActivityManager.shared.refresh(title: nil, state: nil)
            return
        }
        // Called on every progress tick; the activity itself only updates
        // every ~2s, so skip the aggregation/formatting in between.
        let now = Date()
        guard now.timeIntervalSince(lastLiveActivityRefresh) >= 1 else { return }
        lastLiveActivityRefresh = now
        let title = active.count == 1 ? active[0].filename : "\(active.count) downloads"
        let knownTotal = active.reduce(Int64(0)) { $0 + max(0, $1.totalBytes) }
        let downloaded = active.reduce(Int64(0)) { $0 + $1.bytesDownloaded }
        let progress = knownTotal > 0
            ? min(1, Double(downloaded) / Double(knownTotal)) : -1
        let totalSpeed = active.reduce(0.0) { $0 + (speeds[$1.id] ?? 0) }
        let detail = knownTotal > 0
            ? "\(Format.bytes(downloaded)) of \(Format.bytes(knownTotal))"
            : "\(Format.bytes(downloaded)) downloaded"
        LiveActivityManager.shared.refresh(
            title: title,
            state: GimmeActivityAttributes.ContentState(
                progress: progress,
                speedText: Format.speed(totalSpeed),
                detailText: detail,
                stateText: "Downloading"))
    }

    private func startBackgroundTask(for record: DownloadRecord) -> Bool {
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
        refreshLiveActivity()
        return true
    }

    private func update(_ id: UUID, _ mutate: (inout DownloadRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        mutate(&records[index])
    }

    // MARK: - Save social media to Photos

    static var saveSocialToPhotosEnabled: Bool {
        UserDefaults.standard.object(forKey: "gimmeSaveSocialToPhotos") as? Bool ?? true
    }

    /// After a social video/image finishes, also copy it into the Photos
    /// library (add-only permission). The Files copy always stays as the
    /// fallback: if permission is denied (or LiveContainer blocks it) the
    /// download is still complete in Library/Files, and the record says so.
    /// Audio (e.g. Spotify previews) stays in Files — Photos can't hold it.
    func saveToPhotosIfSocial(id: UUID) {
        guard Self.saveSocialToPhotosEnabled,
              let record = records.first(where: { $0.id == id }),
              record.isSocial == true, record.savedToPhotos != true,
              let fileURL = fileURL(for: record) else { return }
        let kind = FileKind.of(filename: record.filename)
        guard kind == .video || kind == .image else { return }
        let filename = record.filename
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self?.notify(title: "Saved to Files",
                                 body: "\(filename) — Photos access was denied, "
                                     + "so it stayed in Gimme's Library.",
                                 id: id)
                }
                return
            }
            // Hold security-scoped access in case the file lives in a
            // user-picked custom folder; released in the completion.
            let scopedFolder = self?.resolvedCustomFolderURL()
            let startedAccess = scopedFolder?.startAccessingSecurityScopedResource() ?? false
            PHPhotoLibrary.shared().performChanges {
                if kind == .video {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
                } else {
                    PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: fileURL)
                }
            } completionHandler: { [weak self] success, _ in
                if startedAccess { scopedFolder?.stopAccessingSecurityScopedResource() }
                DispatchQueue.main.async {
                    guard let self else { return }
                    if success {
                        self.update(id) { $0.savedToPhotos = true }
                        self.save()
                        self.notify(title: "Saved to Photos", body: filename, id: id)
                    } else {
                        self.notify(title: "Saved to Files",
                                     body: "\(filename) — Photos couldn't import it, "
                                         + "so it stayed in Gimme's Library.",
                                     id: id)
                    }
                }
            }
        }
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

    /// Restore a missing extension (the "zxlvekdxfupa" bug): prefer the
    /// Content-Type's preferred extension, then the URL path extension.
    static func ensuringExtension(_ filename: String, mimeType: String?,
                                  url: URL?) -> String {
        guard (filename as NSString).pathExtension.isEmpty else { return filename }
        var ext: String?
        if let mimeType {
            let clean = mimeType.split(separator: ";").first
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            // Generic types tell us nothing; fall through to the URL.
            if !clean.isEmpty, clean != "application/octet-stream",
               clean != "binary/octet-stream" {
                ext = UTType(mimeType: clean)?.preferredFilenameExtension
            }
        }
        if ext == nil || ext!.isEmpty {
            let urlExt = url?.pathExtension ?? ""
            if !urlExt.isEmpty, urlExt.count <= 10 { ext = urlExt.lowercased() }
        }
        guard let ext, !ext.isEmpty else { return filename }
        return filename + "." + ext
    }


    /// "Clean filenames" setting (default ON).
    static var cleanFilenamesEnabled: Bool {
        UserDefaults.standard.object(forKey: "gimmeCleanFilenames") as? Bool ?? true
    }

    /// Movie.Name.2024.1080p.WEB-DL.x264.mkv -> "Movie Name (2024).mkv"
    /// Episode tags (S01E02) are kept intact; release tags are stripped.
    static func cleanFilename(_ filename: String) -> String {
        let ext = (filename as NSString).pathExtension
        var base = ext.isEmpty ? filename
            : (filename as NSString).deletingPathExtension
        // Preserve an episode tag if present.
        var episode: String?
        if let range = base.range(of: "S[0-9]{1,2}E[0-9]{1,2}",
                                  options: [.regularExpression, .caseInsensitive]) {
            episode = String(base[range]).uppercased()
            base.replaceSubrange(range, with: " \u{1}EPISODE\u{1} ")
        }
        base = base.replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        let tags: Set<String> = [
            "1080p", "720p", "2160p", "480p", "4k", "uhd", "web", "dl", "webdl",
            "webrip", "bluray", "blu", "ray", "bdrip", "brrip", "dvdrip",
            "hdtv", "x264", "x265", "h264", "h265", "hevc", "avc", "aac",
            "ac3", "dts", "mp3", "flac", "hdr", "hdr10", "dv", "remux",
            "proper", "repack", "extended", "uncut", "amzn", "nf", "dsnp",
            "hmax", "atvp", "yify", "yts", "rarbg", "galaxyrg", "10bit",
            "8bit", "multi", "subs", "subbed", "dubbed", "internal",
        ]
        var words = base.split(separator: " ").map(String.init)
            .filter { !tags.contains($0.lowercased()) }
        // Year -> "(YYYY)" at the end, dropping anything after it that
        // looks like release junk (short tokens / numbers).
        var year: String?
        if let yearIndex = words.firstIndex(where: {
            $0.count == 4 && Int($0).map { (1900...2099).contains($0) } == true
        }) {
            year = words[yearIndex]
            words = Array(words[..<yearIndex])
        }
        var cleaned = words.joined(separator: " ")
        if let episode {
            cleaned = cleaned.replacingOccurrences(of: "\u{1}EPISODE\u{1}", with: episode)
        }
        cleaned = cleaned.split(separator: " ").joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        if let year, !cleaned.isEmpty {
            cleaned += " (\(year))"
        }
        if cleaned.isEmpty { return filename }
        return ext.isEmpty ? cleaned : cleaned + "." + ext
    }

    /// Manual "Clean name" action for a completed record.
    @discardableResult
    func cleanName(_ record: DownloadRecord) -> Bool {
        let cleaned = Self.cleanFilename(record.filename)
        guard cleaned != record.filename else { return false }
        return rename(record, to: cleaned)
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
            if !clean.isEmpty {
                return ensuringExtension(clean, mimeType: response?.mimeType,
                                         url: fallbackURL)
            }
        }
        if let suggested = response?.suggestedFilename {
            let clean = sanitizeFilename(suggested)
            if !clean.isEmpty && clean.lowercased() != "unknown" {
                return ensuringExtension(clean, mimeType: response?.mimeType,
                                         url: fallbackURL)
            }
        }
        if let fallbackURL {
            return ensuringExtension(filename(from: fallbackURL),
                                     mimeType: response?.mimeType, url: fallbackURL)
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
        // Gate BEFORE hopping to main: while backgrounded, didWriteData
        // callbacks pile up on the delegate queue and then flood the
        // main queue on resume — that backlog was the reopen freeze.
        // Drop intermediate values here; the next chunk (or completion)
        // carries the current total.
        progressGateLock.lock()
        let gateNow = Date()
        if let last = lastDelegateProgress[id],
           gateNow.timeIntervalSince(last) < 0.5 {
            progressGateLock.unlock()
            return
        }
        lastDelegateProgress[id] = gateNow
        progressGateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.records.contains(where: { $0.id == id && $0.state == .downloading }) else { return }
            // Throttle publishing to ~2/s per download (trailing flush
            // below keeps the last value).
            let now = Date()
            if let last = self.lastProgressPublish[id],
               now.timeIntervalSince(last) < 0.5 {
                self.pendingProgress[id] = (totalBytesWritten,
                                            totalBytesExpectedToWrite)
                if !self.progressFlushScheduled.contains(id) {
                    self.progressFlushScheduled.insert(id)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self else { return }
                        self.progressFlushScheduled.remove(id)
                        guard let pending = self.pendingProgress.removeValue(forKey: id),
                              self.records.contains(where: {
                                  $0.id == id && $0.state == .downloading
                              }) else { return }
                        self.publishProgress(id: id, written: pending.written,
                                             expected: pending.expected)
                    }
                }
                return
            }
            self.publishProgress(id: id, written: totalBytesWritten,
                                 expected: totalBytesExpectedToWrite)
        }
    }

    /// Apply one (throttled) progress update on the main queue.
    private func publishProgress(id: UUID, written totalBytesWritten: Int64,
                                 expected totalBytesExpectedToWrite: Int64) {
        lastProgressPublish[id] = Date()
        pendingProgress[id] = nil
        let now = Date()
        if let sample = speedSamples[id] {
            let elapsed = now.timeIntervalSince(sample.date)
            if elapsed >= 0.5 {
                let delta = totalBytesWritten - sample.bytes
                if delta >= 0 {
                    setSpeed(Double(delta) / elapsed, for: id)
                }
                speedSamples[id] = (now, totalBytesWritten)
            }
        } else {
            speedSamples[id] = (now, totalBytesWritten)
        }
        update(id) { record in
            record.bytesDownloaded = totalBytesWritten
            if totalBytesExpectedToWrite > 0 {
                record.totalBytes = totalBytesExpectedToWrite
            }
        }
        if now.timeIntervalSince(lastProgressSave) > 5 {
            lastProgressSave = now
            save()
        }
        refreshLiveActivity()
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
        var wantedName = Self.filename(from: downloadTask.response, fallbackURL: fallbackURL)
        // Social downloads keep their post-title filename.
        if let socialRecord = records.first(where: { $0.id == id }),
           socialRecord.isSocial == true {
            wantedName = socialRecord.filename
        } else if (wantedName as NSString).pathExtension.isEmpty,
           let recordName = records.first(where: { $0.id == id })?.filename,
           !(recordName as NSString).pathExtension.isEmpty {
            wantedName = recordName
        }
        wantedName = Self.ensuringExtension(wantedName,
                                            mimeType: downloadTask.response?.mimeType,
                                            url: fallbackURL)
        if Self.cleanFilenamesEnabled {
            wantedName = Self.cleanFilename(wantedName)
        }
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
                    if let mime = downloadTask.response?.mimeType {
                        record.mimeType = mime
                    }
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
                let transient = [NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut,
                                 NSURLErrorCannotConnectToHost, NSURLErrorNotConnectedToInternet,
                                 NSURLErrorDNSLookupFailed, NSURLErrorResourceUnavailable]
                    .contains(nsError.code)
                    || error.localizedDescription.lowercased().contains("interrupted")
                if nsError.code == NSURLErrorCancelled {
                    self.update(id) { $0.state = .paused }
                } else if transient {
                    // Framework interrupted / connection lost: auto-resume
                    // from resume data instead of failing the download.
                    self.update(id) { $0.state = .paused; $0.errorMessage = nil }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                        guard let self, let rec = self.records.first(where: { $0.id == id }),
                              rec.state == .paused else { return }
                        self.resume(rec)
                    }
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
                self.saveToPhotosIfSocial(id: id)
                self.autoExtractAndDelete(id: id)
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
            self.refreshLiveActivity()
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { [weak self] in
            self?.backgroundCompletionHandler?()
            self?.backgroundCompletionHandler = nil
        }
    }
}
