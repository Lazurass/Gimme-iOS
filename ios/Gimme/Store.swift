import Combine
import SwiftUI
import UIKit

// MARK: - IPA Store (AltStore / SideStore / Feather / ESign sources)
//
// Users paste a repo "source" JSON link (AltStore format and its many
// cousins) and Gimme turns it into an App Store: browse/search every
// source, open an app page with screenshots + version history, download
// the IPA through the normal engine, or hand the install link to
// AltStore/SideStore/Feather when one is installed.
//
// Parsing is deliberately tolerant: real-world sources disagree on field
// names (iconURL vs icon, downloadURL vs url, legacy single-version apps,
// screenshot objects vs strings, sizes as strings, relative URLs…), so
// everything goes through JSONSerialization with alias lookups instead of
// strict Codable. A source that fails to fetch/parse keeps its last-good
// cached copy and shows the error honestly — no fake apps, ever.

struct StoreSource: Identifiable, Codable, Equatable {
    var id: UUID
    var urlString: String
    var addedAt: Date
    var isDefault: Bool

    var url: URL? { URL(string: urlString) }
    var host: String { url?.host ?? urlString }
}

struct StoreVersion: Identifiable, Equatable, Hashable {
    var id: String
    var version: String
    var buildVersion: String?
    var date: Date?
    var downloadURL: URL
    var size: Int64?
    var notes: String?
    var minOSVersion: String?

    var displayVersion: String {
        if let buildVersion, !buildVersion.isEmpty, buildVersion != version {
            return "\(version) (\(buildVersion))"
        }
        return version
    }
}

struct StoreApp: Identifiable, Equatable, Hashable {
    var id: String
    var sourceID: UUID
    var sourceName: String
    var name: String
    var bundleIdentifier: String?
    var developerName: String?
    var subtitle: String?
    var description: String?
    var iconURL: URL?
    var tintHex: String?
    var category: String?
    var screenshots: [URL]
    var versions: [StoreVersion]
    var featured: Bool

    /// Sources list versions newest-first; the first entry is latest.
    var latestVersion: StoreVersion? { versions.first }

    func ipaFilename(for version: StoreVersion) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleanName = name.components(separatedBy: bad).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        let cleanVersion = version.version.components(separatedBy: bad)
            .joined(separator: "-")
        return "\(cleanName.isEmpty ? "App" : cleanName)-\(cleanVersion).ipa"
    }
}

struct StoreRepo: Equatable {
    var name: String
    var identifier: String?
    var iconURL: URL?
    var subtitle: String?
    var apps: [StoreApp]
}

struct StoreSourceState: Identifiable {
    var source: StoreSource
    var repo: StoreRepo?
    var errorMessage: String?
    var isLoading: Bool = false
    var lastUpdated: Date?

    var id: UUID { source.id }
    var displayName: String { repo?.name ?? source.host }
    var appCount: Int { repo?.apps.count ?? 0 }
}

enum StoreError: LocalizedError {
    case badURL
    case http(Int)
    case notJSON
    case noApps
    case network(String)

    var errorDescription: String? {
        switch self {
        case .badURL:
            return "That doesn't look like a valid source link."
        case .http(let code):
            return "Source server answered HTTP \(code)."
        case .notJSON:
            return "That link returned a web page, not repo JSON. Paste the direct .json source link."
        case .noApps:
            return "Repo JSON loaded, but it contains no downloadable apps."
        case .network(let message):
            return message
        }
    }
}

// MARK: - Tolerant source parsing

enum StoreParser {
    static func parse(data: Data, source: StoreSource) throws -> StoreRepo {
        guard let sourceURL = source.url else { throw StoreError.badURL }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw StoreError.notJSON
        }

        var root: [String: Any] = [:]
        var appDicts: [[String: Any]] = []

        if let array = object as? [Any] {
            appDicts = array.compactMap { $0 as? [String: Any] }
        } else if let dict = object as? [String: Any] {
            root = dict
            // Some wrappers nest the repo one level down.
            if let nested = dict["repo"] as? [String: Any],
               nested["apps"] != nil || nested["applications"] != nil {
                root = nested
            }
            for key in ["apps", "applications", "items", "data"] {
                if let list = root[key] as? [Any] {
                    let dicts = list.compactMap { $0 as? [String: Any] }
                    // "data" is only an app list if entries look like apps.
                    if key != "data" || dicts.contains(where: { appName($0) != nil }) {
                        appDicts = dicts
                        break
                    }
                }
            }
            // A single-app source (the root itself is the app).
            if appDicts.isEmpty, appName(root) != nil,
               downloadURLString(root) != nil || root["versions"] != nil {
                appDicts = [root]
            }
        } else {
            throw StoreError.notJSON
        }

        let featuredIDs = featuredBundleIDs(root)
        let repoName = string(root, ["name", "title", "sourceName"])
            ?? source.host
        var apps = appDicts.compactMap {
            parseApp($0, source: source, sourceName: repoName,
                     sourceURL: sourceURL, featuredIDs: featuredIDs)
        }
        // Same bundle listed twice in one repo would collide in lists.
        var seenIDs: Set<String> = []
        for index in apps.indices {
            if seenIDs.contains(apps[index].id) {
                apps[index].id += "|\(index)"
            }
            seenIDs.insert(apps[index].id)
        }
        guard !apps.isEmpty else { throw StoreError.noApps }

        return StoreRepo(
            name: repoName,
            identifier: string(root, ["identifier", "id", "bundleIdentifier"]),
            iconURL: urlValue(root, ["iconURL", "iconUrl", "icon", "image"],
                              relativeTo: sourceURL),
            subtitle: string(root, ["subtitle", "description", "localizedDescription"]),
            apps: apps
        )
    }

    private static func parseApp(_ dict: [String: Any], source: StoreSource,
                                 sourceName: String, sourceURL: URL,
                                 featuredIDs: Set<String>) -> StoreApp? {
        guard let name = appName(dict) else { return nil }
        let bundleID = string(dict, ["bundleIdentifier", "bundleID", "bundleId",
                                     "package", "id"])

        var versions: [StoreVersion] = []
        if let list = dict["versions"] as? [Any] {
            versions = list.compactMap {
                ($0 as? [String: Any]).flatMap {
                    parseVersion($0, appName: name, sourceURL: sourceURL)
                }
            }
        }
        // Legacy AltStore v1 / ESign style: version fields on the app.
        if versions.isEmpty, let legacy = parseVersion(dict, appName: name,
                                                       sourceURL: sourceURL) {
            versions = [legacy]
        }
        guard !versions.isEmpty else { return nil }
        var seenVersionIDs: Set<String> = []
        versions = versions.filter { seenVersionIDs.insert($0.id).inserted }

        let featuredFlag = bool(dict, ["featured", "isFeatured"]) ?? false
        let featured = featuredFlag
            || (bundleID.map { featuredIDs.contains($0) } ?? false)

        return StoreApp(
            id: "\(source.id.uuidString)|\(bundleID ?? name)",
            sourceID: source.id,
            sourceName: sourceName,
            name: name,
            bundleIdentifier: bundleID,
            developerName: string(dict, ["developerName", "developer", "author"]),
            subtitle: string(dict, ["subtitle", "shortDescription", "tagline"]),
            description: string(dict, ["localizedDescription", "description",
                                       "longDescription", "about"]),
            iconURL: urlValue(dict, ["iconURL", "iconUrl", "icon", "image",
                                     "appIcon"], relativeTo: sourceURL),
            tintHex: string(dict, ["tintColor", "tint", "color"]),
            category: string(dict, ["category", "genre"]),
            screenshots: screenshotURLs(dict, relativeTo: sourceURL),
            versions: versions,
            featured: featured
        )
    }

    private static func parseVersion(_ dict: [String: Any], appName: String,
                                     sourceURL: URL) -> StoreVersion? {
        guard let rawURL = downloadURLString(dict),
              let downloadURL = resolve(rawURL, relativeTo: sourceURL) else {
            return nil
        }
        let version = string(dict, ["version", "versionNumber", "marketingVersion"])
            ?? "1.0"
        return StoreVersion(
            id: "\(appName)|\(version)|\(downloadURL.absoluteString)",
            version: version,
            buildVersion: string(dict, ["buildVersion", "build"]),
            date: dateValue(dict, ["date", "releaseDate", "updatedAt", "publishedAt"]),
            downloadURL: downloadURL,
            size: int64Value(dict, ["size", "fileSize", "downloadSize", "bytes"]),
            notes: string(dict, ["localizedDescription", "description",
                                 "releaseNotes", "whatsNew", "notes"]),
            minOSVersion: string(dict, ["minOSVersion", "minimumOSVersion",
                                        "minVersion", "iosVersion"])
        )
    }

    // MARK: Field helpers (aliases everywhere)

    private static func appName(_ dict: [String: Any]) -> String? {
        string(dict, ["name", "title", "appName"])
    }

    private static func downloadURLString(_ dict: [String: Any]) -> String? {
        string(dict, ["downloadURL", "downloadUrl", "ipaURL", "ipaUrl",
                      "fileURL", "url", "link"])
    }

    private static func featuredBundleIDs(_ root: [String: Any]) -> Set<String> {
        var ids: Set<String> = []
        for key in ["featuredApps", "featured"] {
            guard let list = root[key] as? [Any] else { continue }
            for entry in list {
                if let text = entry as? String {
                    ids.insert(text)
                } else if let dict = entry as? [String: Any],
                          let bundle = string(dict, ["bundleIdentifier", "bundleID", "id"]) {
                    ids.insert(bundle)
                }
            }
        }
        return ids
    }

    private static func screenshotURLs(_ dict: [String: Any],
                                       relativeTo base: URL) -> [URL] {
        var raw: [Any] = []
        for key in ["screenshots", "screenshotURLs", "screenshotUrls", "images"] {
            if let list = dict[key] as? [Any] {
                raw = list
                break
            }
            // AltStore newer format: { "iphone": [...], "ipad": [...] }
            if let grouped = dict[key] as? [String: Any] {
                for device in ["iphone", "ipad", "phone", "tablet"] {
                    if let list = grouped[device] as? [Any], !list.isEmpty {
                        raw = list
                        break
                    }
                }
                if !raw.isEmpty { break }
            }
        }
        var urls: [URL] = []
        for entry in raw {
            if let text = entry as? String,
               let url = resolve(text, relativeTo: base) {
                urls.append(url)
            } else if let shot = entry as? [String: Any],
                      let text = string(shot, ["imageURL", "imageUrl", "url",
                                                "src", "image"]),
                      let url = resolve(text, relativeTo: base) {
                urls.append(url)
            }
        }
        return urls
    }

    private static func string(_ dict: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            } else if let number = dict[key] as? NSNumber {
                return number.stringValue
            }
        }
        return nil
    }

    private static func bool(_ dict: [String: Any], _ keys: [String]) -> Bool? {
        for key in keys {
            if let value = dict[key] as? Bool { return value }
            if let number = dict[key] as? NSNumber { return number.boolValue }
            if let text = dict[key] as? String {
                if text.lowercased() == "true" { return true }
                if text.lowercased() == "false" { return false }
            }
        }
        return nil
    }

    private static func int64Value(_ dict: [String: Any], _ keys: [String]) -> Int64? {
        for key in keys {
            if let number = dict[key] as? NSNumber {
                let value = number.int64Value
                if value > 0 { return value }
            } else if let text = dict[key] as? String {
                let digits = text.filter { $0.isNumber }
                if let value = Int64(digits), value > 0 { return value }
            }
        }
        return nil
    }

    private static func dateValue(_ dict: [String: Any], _ keys: [String]) -> Date? {
        for key in keys {
            if let text = dict[key] as? String, let date = parseDate(text) {
                return date
            }
            if let number = dict[key] as? NSNumber {
                // Unix seconds (or milliseconds) timestamps.
                var seconds = number.doubleValue
                if seconds > 10_000_000_000 { seconds /= 1000 }
                if seconds > 0 { return Date(timeIntervalSince1970: seconds) }
            }
        }
        return nil
    }

    // Shared formatters: allocating ISO8601/DateFormatter per version date
    // made parsing a large repo (thousands of versions) take seconds.
    // Formatters aren't thread-safe, so guard with a lock.
    private static let dateLock = NSLock()
    private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    private static let fallbackFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    private static func parseDate(_ text: String) -> Date? {
        dateLock.lock()
        defer { dateLock.unlock() }
        if let date = isoFractional.date(from: text) { return date }
        if let date = isoPlain.date(from: text) { return date }
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss",
                       "yyyy-MM-dd", "MM/dd/yyyy", "dd/MM/yyyy"] {
            fallbackFormatter.dateFormat = format
            if let date = fallbackFormatter.date(from: text) { return date }
        }
        return nil
    }

    private static func urlValue(_ dict: [String: Any], _ keys: [String],
                                 relativeTo base: URL) -> URL? {
        guard let text = string(dict, keys) else { return nil }
        return resolve(text, relativeTo: base)
    }

    private static func resolve(_ text: String, relativeTo base: URL) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed, relativeTo: base)?.absoluteURL,
           url.scheme == "http" || url.scheme == "https" {
            return url
        }
        // Links with raw spaces etc. — percent-encode and retry.
        if let encoded = trimmed.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: encoded, relativeTo: base)?.absoluteURL,
           url.scheme == "http" || url.scheme == "https" {
            return url
        }
        return nil
    }
}

// MARK: - Store manager (sources, fetching, cache)

/// Call from the main thread (all UI entry points do); fetching itself
/// runs off-main and results are applied back in the caller's context.
final class StoreManager: ObservableObject {
    static let defaultSourceURL = "https://fastsign.dev/repo.json"

    @Published private(set) var states: [StoreSourceState] = []
    @Published private(set) var isRefreshingAll = false
    /// Cached flattening of every source's apps. Recomputed only when a
    /// source actually changes — as a computed property it re-flattened
    /// (and re-filtered for featured) on every view render.
    @Published private(set) var allApps: [StoreApp] = []
    @Published private(set) var featuredApps: [StoreApp] = []

    private var hasLoaded = false
    private static let sourcesKey = "gimmeStoreSources"

    init() {
        // LAUNCH-CRITICAL: init must stay trivial. Reading + parsing the
        // cached repo JSON here (FastSign's repo is huge) ran on the main
        // thread before the first frame — black screen, then the watchdog
        // killed the app on reopen. Cache load/parse now happens off-main
        // in loadIfNeeded(), which only runs when the Store tab opens.
        states = Self.loadPersistedSources().map { StoreSourceState(source: $0) }
        // First run: persist the preloaded default so its ID (and cache
        // file) stays stable across launches.
        if UserDefaults.standard.data(forKey: Self.sourcesKey) == nil {
            persistSources()
        }
    }

    private func recomputeApps() {
        allApps = states.flatMap { $0.repo?.apps ?? [] }
        featuredApps = allApps.filter { $0.featured }
    }

    /// Load last-good cached repos off the main thread, then apply.
    private func loadCaches() async {
        let sources = states.map { $0.source }
        let loaded = await Task.detached(priority: .utility) {
            sources.compactMap { source -> (UUID, StoreRepo, Date?)? in
                guard let cached = Self.readCache(for: source),
                      cached.data.count <= 64 * 1024 * 1024,
                      let repo = try? StoreParser.parse(data: cached.data,
                                                        source: source)
                else { return nil }
                return (source.id, repo, cached.modified)
            }
        }.value
        for (id, repo, modified) in loaded {
            guard let index = states.firstIndex(where: { $0.id == id }),
                  states[index].repo == nil else { continue }
            states[index].repo = repo
            states[index].lastUpdated = modified
        }
        if !loaded.isEmpty { recomputeApps() }
    }

    var hasDefaultSource: Bool {
        states.contains { $0.source.urlString == Self.defaultSourceURL }
    }

    func loadIfNeeded() async {
        guard !hasLoaded else { return }
        hasLoaded = true
        await loadCaches()
        await refreshAll()
    }

    func refreshAll() async {
        guard !isRefreshingAll, !states.isEmpty else { return }
        isRefreshingAll = true
        var loading = states
        for index in loading.indices { loading[index].isLoading = true }
        states = loading
        let sources = states.map { $0.source }
        await withTaskGroup(of: (UUID, FetchOutcome).self) { group in
            for source in sources {
                group.addTask {
                    (source.id, await Self.fetch(source))
                }
            }
            for await (id, outcome) in group {
                apply(outcome, to: id)
            }
        }
        isRefreshingAll = false
    }

    func refresh(sourceID: UUID) async {
        guard let index = states.firstIndex(where: { $0.id == sourceID }) else { return }
        states[index].isLoading = true
        let outcome = await Self.fetch(states[index].source)
        apply(outcome, to: sourceID)
    }

    /// Adds a source from a pasted link. Returns an error message to show,
    /// or nil on success. A source whose first fetch fails is still kept
    /// (with its error shown) so the user can retry or remove it.
    func addSource(from rawText: String) async -> String? {
        guard let normalized = Self.normalizeSourceURL(rawText) else {
            return StoreError.badURL.errorDescription
        }
        if states.contains(where: { $0.source.urlString == normalized }) {
            return "That source is already added."
        }
        let source = StoreSource(id: UUID(), urlString: normalized,
                                 addedAt: Date(), isDefault: false)
        states.append(StoreSourceState(source: source, isLoading: true))
        persistSources()
        recomputeApps()
        let outcome = await Self.fetch(source)
        apply(outcome, to: source.id)
        return states.first(where: { $0.id == source.id })?.errorMessage
    }

    func removeSource(id: UUID) {
        states.removeAll { $0.id == id }
        Self.deleteCache(for: id)
        persistSources()
        recomputeApps()
    }

    func restoreDefaultSource() async {
        guard !hasDefaultSource else { return }
        _ = await addSource(from: Self.defaultSourceURL)
        if let index = states.firstIndex(where: {
            $0.source.urlString == Self.defaultSourceURL
        }) {
            states[index].source.isDefault = true
            persistSources()
        }
    }

    private func apply(_ outcome: FetchOutcome, to id: UUID) {
        guard let index = states.firstIndex(where: { $0.id == id }) else { return }
        states[index].isLoading = false
        switch outcome {
        case .success(let repo, let data):
            states[index].repo = repo
            states[index].errorMessage = nil
            states[index].lastUpdated = Date()
            recomputeApps()
            // Writing a multi-MB cache file synchronously here blocked
            // the main thread; do it on a utility queue.
            let source = states[index].source
            DispatchQueue.global(qos: .utility).async {
                Self.writeCache(data, for: source)
            }
        case .failure(let message):
            // Keep the cached repo (if any); just surface the error.
            states[index].errorMessage = states[index].repo == nil
                ? message
                : "Couldn't refresh — showing cached copy. \(message)"
        }
    }

    private enum FetchOutcome {
        case success(StoreRepo, Data)
        case failure(String)
    }

    private static func fetch(_ source: StoreSource) async -> FetchOutcome {
        guard let url = source.url else {
            return .failure(StoreError.badURL.errorDescription ?? "Bad link.")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        // Browser-like headers: some repos sit behind Cloudflare and
        // reject plain URLSession requests.
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
                + "Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*",
                         forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse,
               !(200...299).contains(http.statusCode) {
                return .failure(StoreError.http(http.statusCode).errorDescription
                                ?? "HTTP \(http.statusCode)")
            }
            guard data.count <= 64 * 1024 * 1024 else {
                return .failure("Repo JSON is too large to load.")
            }
            // Parse explicitly off-main: a big repo takes real time and
            // must never stall the UI, whatever actor the caller is on.
            let repo = try await Task.detached(priority: .utility) {
                try StoreParser.parse(data: data, source: source)
            }.value
            return .success(repo, data)
        } catch let error as StoreError {
            return .failure(error.errorDescription ?? "Couldn't load source.")
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// Accepts bare domains and altstore:// / sidestore:// source links.
    static func normalizeSourceURL(_ rawText: String) -> String? {
        var text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        let lower = text.lowercased()
        if lower.hasPrefix("altstore://") || lower.hasPrefix("sidestore://")
            || lower.hasPrefix("feather://") {
            guard let components = URLComponents(string: text),
                  let inner = components.queryItems?
                    .first(where: { $0.name == "url" })?.value else {
                return nil
            }
            text = inner
        }
        if !text.lowercased().hasPrefix("http://")
            && !text.lowercased().hasPrefix("https://") {
            text = "https://" + text
        }
        guard let url = URL(string: text), let host = url.host,
              host.contains(".") else {
            return nil
        }
        return url.absoluteString
    }

    // MARK: Persistence + cache

    private func persistSources() {
        let sources = states.map { $0.source }
        if let data = try? JSONEncoder().encode(sources) {
            UserDefaults.standard.set(data, forKey: Self.sourcesKey)
        }
    }

    private static func loadPersistedSources() -> [StoreSource] {
        if let data = UserDefaults.standard.data(forKey: sourcesKey),
           let sources = try? JSONDecoder().decode([StoreSource].self, from: data) {
            return sources
        }
        // First run: preload the FastSign repo.
        return [StoreSource(id: UUID(), urlString: defaultSourceURL,
                            addedAt: Date(), isDefault: true)]
    }

    private static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("GimmeStoreCache", isDirectory: true)
    }

    private static func cacheURL(for id: UUID) -> URL {
        cacheDirectory.appendingPathComponent(id.uuidString + ".json")
    }

    private static func readCache(for source: StoreSource)
        -> (data: Data, modified: Date?)? {
        let url = cacheURL(for: source.id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let modified = (try? FileManager.default
            .attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        return (data, modified)
    }

    private static func writeCache(_ data: Data, for source: StoreSource) {
        try? FileManager.default.createDirectory(
            at: cacheDirectory, withIntermediateDirectories: true)
        try? data.write(to: cacheURL(for: source.id), options: .atomic)
    }

    private static func deleteCache(for id: UUID) {
        try? FileManager.default.removeItem(at: cacheURL(for: id))
    }
}

// MARK: - Store UI

struct StoreView: View {
    @Environment(\.gimmeAccent) private var accent
    // Not @EnvironmentObject: subscribing re-rendered the whole app list
    // on every download-progress publish.
    @ObservedObject var store: StoreManager
    var onDownloadStarted: () -> Void

    @State private var searchText = ""
    @State private var selectedSourceID: UUID?
    @State private var showSources = false
    @State private var detailApp: StoreApp?
    @State private var renderLimit = 120

    private var visibleApps: [StoreApp] {
        var apps = store.allApps
        if let selectedSourceID {
            apps = apps.filter { $0.sourceID == selectedSourceID }
        }
        if !searchText.isEmpty {
            apps = apps.filter {
                $0.name.localizedCaseInsensitiveContains(searchText)
                    || ($0.subtitle?.localizedCaseInsensitiveContains(searchText) ?? false)
                    || ($0.developerName?.localizedCaseInsensitiveContains(searchText) ?? false)
                    || ($0.bundleIdentifier?.localizedCaseInsensitiveContains(searchText) ?? false)
                    || ($0.category?.localizedCaseInsensitiveContains(searchText) ?? false)
            }
        }
        return apps
    }

    private var visibleFeatured: [StoreApp] {
        guard searchText.isEmpty else { return [] }
        var featured = store.featuredApps
        if let selectedSourceID {
            featured = featured.filter { $0.sourceID == selectedSourceID }
        }
        return featured
    }

    private var isInitialLoading: Bool {
        store.allApps.isEmpty && store.states.contains { $0.isLoading }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                // Sheet up: render nothing behind it. Rebuilding the
                // (potentially thousands-long) app list on every manager
                // publish during sheet presentation froze the app when
                // tapping the top-left Sources button.
                if showSources {
                    Color.clear.frame(height: 1)
                } else {
                LazyVStack(alignment: .leading, spacing: 14) {
                    sourceChips
                    errorBanners
                    if isInitialLoading {
                        loadingCard
                    } else if visibleApps.isEmpty {
                        emptyCard
                    } else {
                        if !visibleFeatured.isEmpty {
                            featuredSection
                        }
                        allAppsSection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                }
            }
            .contentMargins(.bottom, GimmeLayout.tabBarClearance, for: .scrollContent)
            .background(GimmeBackground())
            .navigationTitle("Store")
            .searchable(text: $searchText, prompt: "Search apps")
            .refreshable { await store.refreshAll() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSources = true
                    } label: {
                        Image(systemName: "list.bullet.rectangle")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Sources")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await store.refreshAll() }
                    } label: {
                        Group {
                            if store.isRefreshingAll {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .disabled(store.isRefreshingAll)
                    .accessibilityLabel("Refresh sources")
                }
            }
            .sheet(isPresented: $showSources) {
                StoreSourcesSheet(store: store)
                    .presentationDetents([.large])
            }
            .sheet(item: $detailApp) { app in
                StoreAppDetailSheet(app: app,
                                    onDownloadStarted: onDownloadStarted)
            }
            .task { await store.loadIfNeeded() }
            .onChange(of: searchText) { _, _ in renderLimit = 120 }
            .onChange(of: selectedSourceID) { _, _ in renderLimit = 120 }
        }
    }

    private var sourceChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(title: "All Sources", selected: selectedSourceID == nil) {
                    selectedSourceID = nil
                }
                ForEach(store.states) { state in
                    chip(title: state.displayName,
                         selected: selectedSourceID == state.id) {
                        selectedSourceID = state.id
                    }
                }
                Button {
                    showSources = true
                } label: {
                    Label("Add Source", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .gimmeCardCapsule()
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 2)
        }
    }

    private func chip(title: String, selected: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .gimmeCardCapsule(tint: selected ? accent : nil)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var errorBanners: some View {
        ForEach(store.states.filter { $0.errorMessage != nil }) { state in
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.displayName)
                        .font(.subheadline.weight(.semibold))
                    Text(state.errorMessage ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await store.refresh(sourceID: state.id) }
                } label: {
                    Text("Retry")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 8)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .disabled(state.isLoading)
            }
            .padding(14)
            .gimmeCard(cornerRadius: 18)
        }
    }

    private var loadingCard: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Loading sources…")
                .font(.subheadline.weight(.semibold))
            Text(store.states.map { $0.displayName }.joined(separator: ", "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .gimmeGlass(cornerRadius: 24)
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "storefront")
                .font(.largeTitle)
                .foregroundStyle(accent)
            Text(searchText.isEmpty ? "No apps yet" : "No matches")
                .font(.headline)
            Text(searchText.isEmpty
                 ? "Add an IPA repo source link and its apps show up here."
                 : "Try a different search or source.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if searchText.isEmpty {
                Button {
                    showSources = true
                } label: {
                    Text("Add Source")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .frame(minHeight: 44)
                        .foregroundStyle(.white)
                        .gimmeGlassCapsule(tint: accent)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .gimmeGlass(cornerRadius: 24)
    }

    private var featuredSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Featured")
                .font(.title3.weight(.bold))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(visibleFeatured) { app in
                        Button {
                            detailApp = app
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                StoreIconView(url: app.iconURL, size: 64,
                                              name: app.name)
                                Text(app.name)
                                    .font(.headline)
                                    .lineLimit(1)
                                Text(app.subtitle ?? app.developerName ?? app.sourceName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            .frame(width: 150, alignment: .leading)
                            .padding(14)
                            .gimmeCard(cornerRadius: 22)
                            .contentShape(RoundedRectangle(cornerRadius: 22,
                                                           style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var allAppsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("All Apps")
                    .font(.title3.weight(.bold))
                Spacer()
                Text("\(visibleApps.count)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(visibleApps.prefix(renderLimit))) { app in
                StoreAppRow(app: app) {
                    detailApp = app
                } onGet: {
                    if let version = app.latestVersion {
                        download(app: app, version: version)
                    }
                }
            }
            if visibleApps.count > renderLimit {
                Button("Show More (\(visibleApps.count - renderLimit) more)") {
                    renderLimit += 200
                }
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.vertical, 12)
                .gimmeCardCapsule()
                .contentShape(Capsule())
            }
        }
    }

    private func download(app: StoreApp, version: StoreVersion) {
        if DownloadManager.shared.addDownload(url: version.downloadURL,
                               suggestedName: app.ipaFilename(for: version),
                               allowDuplicate: true) {
            onDownloadStarted()
        }
    }
}

private struct StoreAppRow: View {
    @Environment(\.gimmeAccent) private var accent
    let app: StoreApp
    var onOpen: () -> Void
    var onGet: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    StoreIconView(url: app.iconURL, size: 56, name: app.name)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.name)
                            .font(.headline)
                            .lineLimit(1)
                        Text(app.subtitle ?? app.developerName ?? app.sourceName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let version = app.latestVersion {
                            Text(versionLine(version))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44,
                       alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer(minLength: 4)
            Button(action: onGet) {
                Text("GET")
                    .font(.subheadline.weight(.bold))
                    .padding(.horizontal, 18)
                    .frame(minWidth: 44, minHeight: 44)
                    .foregroundStyle(.white)
                    .gimmeCardCapsule(tint: app.tintColor ?? accent)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityLabel("Download \(app.name)")
        }
        .padding(12)
        .gimmeCard(cornerRadius: 22)
    }

    private func versionLine(_ version: StoreVersion) -> String {
        var parts = ["v\(version.displayVersion)"]
        if let size = version.size { parts.append(Format.bytes(size)) }
        parts.append(app.sourceName)
        return parts.joined(separator: " · ")
    }
}

/// Icon cache: AsyncImage re-fetched/re-decoded repo icons as rows
/// recycled during scroll (hundreds of apps in a big source).
private enum StoreIconCache {
    static let shared: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 300
        return cache
    }()
}

struct StoreIconView: View {
    @Environment(\.gimmeAccent) private var accent
    let url: URL?
    var size: CGFloat
    var name: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        .task(id: url) {
            guard let url else { return }
            if let cached = StoreIconCache.shared.object(forKey: url as NSURL) {
                image = cached
                return
            }
            image = nil
            var request = URLRequest(url: url)
            request.cachePolicy = .returnCacheDataElseLoad
            guard let (data, _) = try? await URLSession.shared.data(for: request)
            else { return }
            // Decode off-main: full-size icon decode in the view task
            // (main actor) stalled scrolling/sheet presentation.
            let loaded = await Task.detached(priority: .utility) {
                UIImage(data: data)?.preparingThumbnail(
                    of: CGSize(width: 180, height: 180))
            }.value
            guard let loaded else { return }
            StoreIconCache.shared.setObject(loaded, forKey: url as NSURL)
            if !Task.isCancelled { image = loaded }
        }
    }

    private var placeholder: some View {
        ZStack {
            accent.opacity(0.22)
            Text(String(name.prefix(1)).uppercased())
                .font(.system(size: size * 0.42, weight: .bold))
                .foregroundStyle(accent)
        }
    }
}

extension StoreApp {
    /// Repo-provided tint (hex), when present and parseable.
    var tintColor: Color? {
        guard let tintHex else { return nil }
        var hex = tintHex.trimmingCharacters(in: .whitespaces)
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6 || hex.count == 8,
              let value = UInt64(hex, radix: 16) else { return nil }
        if hex.count == 8 {
            return Color(red: Double((value >> 24) & 0xFF) / 255,
                         green: Double((value >> 16) & 0xFF) / 255,
                         blue: Double((value >> 8) & 0xFF) / 255,
                         opacity: Double(value & 0xFF) / 255)
        }
        return Color(red: Double((value >> 16) & 0xFF) / 255,
                     green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }
}

// MARK: - App detail

struct StoreAppDetailSheet: View {
    @Environment(\.gimmeAccent) private var accent
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var manager: DownloadManager
    let app: StoreApp
    var onDownloadStarted: () -> Void

    @State private var shareItem: ShareItem?
    @State private var installHelpVersion: StoreVersion?
    @State private var copiedLink = false

    private var tint: Color { app.tintColor ?? accent }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if let version = app.latestVersion {
                        actionButtons(version)
                        metaChips(version)
                    }
                    if !app.screenshots.isEmpty {
                        screenshotsSection
                    }
                    if let description = app.description {
                        section(title: "About") {
                            Text(description)
                                .font(.subheadline)
                                .textSelection(.enabled)
                        }
                    }
                    versionsSection
                }
                .padding(16)
            }
            .background(GimmeBackground())
            .navigationTitle(app.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $shareItem) { item in
                ShareSheet(url: item.url)
            }
            .confirmationDialog(
                "Install \(app.name)",
                isPresented: Binding(
                    get: { installHelpVersion != nil },
                    set: { if !$0 { installHelpVersion = nil } }),
                titleVisibility: .visible
            ) {
                if let version = installHelpVersion {
                    Button("Download IPA") {
                        installHelpVersion = nil
                        download(version)
                    }
                    Button("Copy IPA Link") {
                        UIPasteboard.general.string = version.downloadURL.absoluteString
                        copiedLink = true
                        installHelpVersion = nil
                    }
                }
                Button("Cancel", role: .cancel) { installHelpVersion = nil }
            } message: {
                Text("No AltStore, SideStore, or Feather found on this "
                     + "device. Download the IPA here, then open it with "
                     + "your sideload app — or copy the link into one.")
            }
            .alert("Link copied", isPresented: $copiedLink) {
                Button("OK", role: .cancel) {}
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            StoreIconView(url: app.iconURL, size: 88, name: app.name)
            VStack(alignment: .leading, spacing: 4) {
                Text(app.name)
                    .font(.title2.weight(.bold))
                if let subtitle = app.subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let developer = app.developerName {
                    Text(developer)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(tint)
                }
                Text(app.sourceName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private func actionButtons(_ version: StoreVersion) -> some View {
        HStack(spacing: 10) {
            Button {
                install(version)
            } label: {
                Label("Install", systemImage: "arrow.down.app.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .foregroundStyle(.white)
                    .gimmeGlassCapsule(tint: tint)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            Button {
                download(version)
            } label: {
                Label("IPA", systemImage: "arrow.down.circle")
                    .font(.headline)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 13)
                    .gimmeGlassCapsule()
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Download IPA")
        }
    }

    private func metaChips(_ version: StoreVersion) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                metaChip("Version", version.displayVersion)
                if let size = version.size {
                    metaChip("Size", Format.bytes(size))
                }
                if let minOS = version.minOSVersion {
                    metaChip("Requires", "iOS \(minOS)+")
                }
                if let category = app.category {
                    metaChip("Category", category)
                }
                if let bundle = app.bundleIdentifier {
                    metaChip("Bundle ID", bundle)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func metaChip(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title.uppercased())
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .gimmeGlass(cornerRadius: 14)
    }

    private var screenshotsSection: some View {
        section(title: "Screenshots") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(app.screenshots, id: \.absoluteString) { url in
                        AsyncImage(url: url) { phase in
                            switch phase {
                            case .success(let image):
                                image.resizable().scaledToFit()
                            default:
                                ZStack {
                                    Color.secondary.opacity(0.15)
                                    ProgressView()
                                }
                            }
                        }
                        .frame(height: 340)
                        .frame(minWidth: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 20,
                                                    style: .continuous))
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var versionsSection: some View {
        section(title: "Version History") {
            VStack(spacing: 0) {
                ForEach(app.versions) { version in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("v\(version.displayVersion)")
                                .font(.subheadline.weight(.bold))
                            Text(versionDetailLine(version))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let notes = version.notes,
                               notes != app.description {
                                Text(notes)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(4)
                            }
                        }
                        Spacer()
                        Button {
                            download(version)
                        } label: {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.title2)
                                .foregroundStyle(tint)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Download version \(version.version)")
                    }
                    .padding(.vertical, 10)
                    if version.id != app.versions.last?.id {
                        Divider()
                    }
                }
            }
            .padding(.horizontal, 14)
            .gimmeCard(cornerRadius: 20)
        }
    }

    private func versionDetailLine(_ version: StoreVersion) -> String {
        var parts: [String] = []
        if let date = version.date {
            parts.append(date.formatted(date: .abbreviated, time: .omitted))
        }
        if let size = version.size { parts.append(Format.bytes(size)) }
        if let minOS = version.minOSVersion { parts.append("iOS \(minOS)+") }
        return parts.isEmpty ? "IPA" : parts.joined(separator: " · ")
    }

    private func section<Content: View>(title: String,
                                        @ViewBuilder content: () -> Content)
        -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.title3.weight(.bold))
            content()
        }
    }

    private func download(_ version: StoreVersion) {
        if DownloadManager.shared.addDownload(url: version.downloadURL,
                               suggestedName: app.ipaFilename(for: version),
                               allowDuplicate: true) {
            dismiss()
            onDownloadStarted()
        }
    }

    /// Hand the IPA link to a sideload app if one is installed; otherwise
    /// share an already-downloaded copy, or offer download/copy-link.
    private func install(_ version: StoreVersion) {
        let installers = ["altstore", "sidestore", "feather"]
        for scheme in installers {
            var components = URLComponents()
            components.scheme = scheme
            components.host = "install"
            components.queryItems = [
                URLQueryItem(name: "url",
                             value: version.downloadURL.absoluteString)
            ]
            if let url = components.url,
               UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url)
                return
            }
        }
        // Already downloaded? Share the local IPA to the sideload app.
        if let record = manager.records.first(where: {
            $0.urlString == version.downloadURL.absoluteString
                && $0.state == .completed
        }), let fileURL = manager.fileURL(for: record),
           FileManager.default.fileExists(atPath: fileURL.path) {
            shareItem = ShareItem(url: fileURL)
            return
        }
        installHelpVersion = version
    }
}

// MARK: - Sources manager

struct StoreSourcesSheet: View {
    @Environment(\.gimmeAccent) private var accent
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: StoreManager

    @State private var newSourceText = ""
    @State private var isAdding = false
    @State private var addError: String?

    var body: some View {
        NavigationStack {
            List {
                Section("Add Source") {
                    HStack(spacing: 8) {
                        TextField("Repo link (…/repo.json)", text: $newSourceText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        Button {
                            if let pasted = UIPasteboard.general.string {
                                newSourceText = pasted
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Paste link")
                    }
                    Button {
                        Task { await addSource() }
                    } label: {
                        if isAdding {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("Adding…")
                            }
                        } else {
                            Label("Add Source", systemImage: "plus.circle.fill")
                        }
                    }
                    .disabled(isAdding
                              || newSourceText.trimmingCharacters(
                                    in: .whitespaces).isEmpty)
                    if let addError {
                        Text(addError)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                Section("Sources") {
                    if store.states.isEmpty {
                        Text("No sources. Add a repo link above.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.states) { state in
                        sourceRow(state)
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { store.states[$0].id }
                        for id in ids {
                            store.removeSource(id: id)
                        }
                    }
                }

                Section {
                    Button {
                        Task { await store.refreshAll() }
                    } label: {
                        Label("Refresh All Sources",
                              systemImage: "arrow.clockwise")
                    }
                    .disabled(store.isRefreshingAll)
                    if !store.hasDefaultSource {
                        Button {
                            Task { await store.restoreDefaultSource() }
                        } label: {
                            Label("Restore Default Source (FastSign)",
                                  systemImage: "arrow.counterclockwise")
                        }
                    }
                }
            }
            .navigationTitle("Sources")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func sourceRow(_ state: StoreSourceState) -> some View {
        HStack(spacing: 12) {
            StoreIconView(url: state.repo?.iconURL, size: 44,
                          name: state.displayName)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(state.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    if state.source.isDefault {
                        Text("DEFAULT")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .foregroundStyle(.white)
                            .background(accent, in: Capsule())
                    }
                }
                Text(state.source.urlString)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(statusLine(state))
                    .font(.caption)
                    .foregroundStyle(state.errorMessage == nil
                                     ? Color.secondary : Color.orange)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            if state.isLoading {
                ProgressView()
            } else {
                Button {
                    Task { await store.refresh(sourceID: state.id) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Refresh \(state.displayName)")
            }
        }
        .padding(.vertical, 2)
    }

    private func statusLine(_ state: StoreSourceState) -> String {
        if let error = state.errorMessage { return error }
        if state.isLoading { return "Loading…" }
        var parts = ["\(state.appCount) apps"]
        if let updated = state.lastUpdated {
            parts.append("updated \(updated.formatted(date: .abbreviated, time: .shortened))")
        }
        return parts.joined(separator: " · ")
    }

    private func addSource() async {
        isAdding = true
        addError = nil
        let error = await store.addSource(from: newSourceText)
        isAdding = false
        if let error {
            addError = error
        } else {
            newSourceText = ""
        }
    }
}
