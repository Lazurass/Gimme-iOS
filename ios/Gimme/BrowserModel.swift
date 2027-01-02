import Foundation
import UIKit
import WebKit

struct BrowserUserAgentPreset: Identifiable {
    let id: String
    let name: String
    let value: String
}

struct MediaItem: Identifiable, Equatable {
    let id = UUID()
    let urlString: String
    let label: String
    let kind: String

    var url: URL? { URL(string: urlString) }
    var host: String { url?.host ?? "" }
    var fileExtension: String {
        let ext = url.map { ($0.lastPathComponent as NSString).pathExtension } ?? ""
        return ext.isEmpty ? kind : ext.uppercased()
    }
    var isBlobOrData: Bool {
        let lower = urlString.lowercased()
        return lower.hasPrefix("blob:") || lower.hasPrefix("data:")
    }
}

/// Owns the WKWebView, navigation state, bookmarks/history, media scanning,
/// and turning browser downloads into background downloads (with cookies).
final class BrowserModel: NSObject, ObservableObject {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    static let userAgentPresets: [BrowserUserAgentPreset] = [
        BrowserUserAgentPreset(
            id: "iphone-safari", name: "Safari · iPhone",
            value: userAgent),
        BrowserUserAgentPreset(
            id: "iphone-chrome", name: "Chrome · iPhone",
            value: "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) CriOS/131.0.0.0 Mobile/15E148 Safari/604.1"),
        BrowserUserAgentPreset(
            id: "android-chrome", name: "Chrome · Android",
            value: "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"),
        BrowserUserAgentPreset(
            id: "mac-safari", name: "Safari · macOS",
            value: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"),
        BrowserUserAgentPreset(
            id: "mac-chrome", name: "Chrome · macOS",
            value: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"),
        BrowserUserAgentPreset(
            id: "windows-chrome", name: "Chrome · Windows",
            value: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
    ]

    static let downloadableExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "avi", "mpg", "mpeg", "3gp",
        "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus",
        "pdf", "zip", "rar", "7z", "tar", "gz", "bz2", "xz",
        "dmg", "iso", "apk", "ipa", "epub", "mobi",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx",
        "jpg", "jpeg", "png", "gif", "webp", "heic", "svg",
        "txt", "csv", "json", "bin", "exe", "msi",
    ]

    let webView: WKWebView
    let tabID = UUID()
    var openInNewTab: ((URL) -> Void)?

    // Shared between tabs so one tab can't overwrite another's saves.
    private static var cachedBookmarks: [Bookmark]?
    private static var cachedHistory: [HistoryEntry]?

    func refreshLists() {
        bookmarks = Self.cachedBookmarks ?? bookmarks
        history = Self.cachedHistory ?? history
    }

    @Published var currentURL: URL?
    @Published var pageTitle: String = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var bookmarks: [Bookmark] = []
    @Published var history: [HistoryEntry] = []
    @Published var alertMessage: String?
    /// A pop-up or forced redirect the ad blocker stopped.
    @Published var blockedURL: URL?
    @Published var downloadActionURL: URL?
    @Published var downloadActionName: String?
    @Published var userAgentPreset = "iphone-safari"
    @Published var tabPreview: UIImage?

    /// True while a navigation we allowed is still waiting for its page,
    /// so server redirects along the way are let through.
    private var isProvisional = false
    /// True for loads the app itself started (address bar, bookmarks).
    private var appLoad = false
    /// A suspicious redirect we are letting run just far enough to see
    /// whether it is a file (download it) or a web page (block it).
    private var checkingRedirect = false
    /// HTTP method of the main-frame navigation in flight, so a POST
    /// download is never retried as a bare GET (which loses the body).
    private var pendingMethod = "GET"
    /// Native WKDownloads (blob/data/POST) kept alive until they finish.
    private var nativeDownloads: [ObjectIdentifier: WKDownload] = [:]
    private var nativeDestinations: [ObjectIdentifier: URL] = [:]

    /// Set by ContentView: starts the background download and switches tabs.
    var downloadHandler: ((URL, [String: String], String?) -> Void)?
    /// Set by ContentView: a native WKDownload finished on disk.
    var completedDownloadHandler: ((URL, String) -> Void)?
    /// Set by ContentView: queues a magnet link in the Torrent tab.
    var magnetHandler: ((String) -> Void)?

    private var observations: [NSKeyValueObservation] = []

    private static var bookmarksURL: URL {
        DownloadManager.documentsURL.appendingPathComponent("bookmarks.json")
    }
    private static var historyURL: URL {
        DownloadManager.documentsURL.appendingPathComponent("history.json")
    }

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = true
        config.suppressesIncrementalRendering = false
        config.dataDetectorTypes = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        // Keep direct video/audio pages playable inline, matching Downstream's browser.
        let inlineMediaScript = """
        (function() {
          function enableInlineMedia() {
            if (!/^(video|audio)\\//.test(document.contentType || '')) return false;
            const video = document.querySelector('video');
            if (!video) return false;
            video.setAttribute('playsinline', '');
            video.setAttribute('webkit-playsinline', '');
            return true;
          }
          if (!enableInlineMedia()) {
            const observer = new MutationObserver(function() {
              if (enableInlineMedia()) observer.disconnect();
            });
            observer.observe(document, { childList: true, subtree: true });
            setTimeout(function() { observer.disconnect(); }, 10000);
          }
        })();
        """
        config.userContentController.addUserScript(WKUserScript(
            source: inlineMediaScript, injectionTime: .atDocumentEnd, forMainFrameOnly: false
        ))
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()

        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        userAgentPreset = UserDefaults.standard.string(forKey: "gimmeBrowserUserAgent") ?? "iphone-safari"
        webView.customUserAgent = Self.userAgentPresets.first(where: { $0.id == userAgentPreset })?.value ?? Self.userAgent
        webView.scrollView.decelerationRate = .normal
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        AdBlocker.apply(to: webView)

        bookmarks = Self.cachedBookmarks ?? Self.load([Bookmark].self, from: Self.bookmarksURL) ?? []
        history = Self.cachedHistory ?? Self.load([HistoryEntry].self, from: Self.historyURL) ?? []
        Self.cachedBookmarks = bookmarks
        Self.cachedHistory = history

        observations = [
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                // KVO fires constantly while loading; only publish real
                // movement so the browser UI doesn't re-render per tick.
                let value = view.estimatedProgress
                DispatchQueue.main.async {
                    guard let self else { return }
                    if value <= 0 || value >= 1
                        || abs(value - self.progress) >= 0.01 {
                        self.progress = value
                    }
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                DispatchQueue.main.async { self?.isLoading = view.isLoading }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                DispatchQueue.main.async { self?.canGoBack = view.canGoBack }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                DispatchQueue.main.async { self?.canGoForward = view.canGoForward }
            },
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                DispatchQueue.main.async { self?.pageTitle = view.title ?? "" }
            },
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let url = view.url, url.scheme == "http" || url.scheme == "https" {
                        self.currentURL = url
                    } else if view.url?.absoluteString == "about:blank" {
                        self.currentURL = nil
                        self.pageTitle = ""
                    }
                }
            },
        ]
    }

    // MARK: - Navigation

    /// Accepts a full URL, a bare domain, or a search query.
    func load(addressText raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let lower = text.lowercased()
        if lower.hasPrefix("magnet:") {
            magnetHandler?(text)
            return
        }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://"),
           let url = URL(string: text) {
            load(url: url)
            return
        }
        let looksLikeDomain = !text.contains(" ")
            && text.contains(".")
            && !text.hasPrefix(".")
            && !text.hasSuffix(".")
        if looksLikeDomain, let url = URL(string: "https://" + text) {
            load(url: url)
            return
        }
        let engine = UserDefaults.standard.string(forKey: "gimmeSearchEngine") ?? "google"
        let base = engine == "duckduckgo" ? "https://duckduckgo.com/"
            : engine == "bing" ? "https://www.bing.com/search"
            : "https://www.google.com/search"
        var components = URLComponents(string: base)
        components?.queryItems = [URLQueryItem(name: "q", value: text)]
        if let url = components?.url {
            load(url: url)
        }
    }

    func load(url: URL) {
        appLoad = true
        blockedURL = nil
        webView.load(URLRequest(url: url))
    }

    func captureTabPreview() {
        guard currentURL != nil, !webView.isLoading else { return }
        webView.takeSnapshot(with: nil) { [weak self] image, _ in
            guard let image else { return }
            DispatchQueue.main.async { self?.tabPreview = image }
        }
    }

    var desktopMode: Bool {
        userAgentPreset == "mac-safari" || userAgentPreset == "mac-chrome"
            || userAgentPreset == "windows-chrome"
    }

    func setUserAgentPreset(_ id: String) {
        guard let preset = Self.userAgentPresets.first(where: { $0.id == id }),
              userAgentPreset != id else { return }
        userAgentPreset = id
        UserDefaults.standard.set(id, forKey: "gimmeBrowserUserAgent")
        webView.customUserAgent = preset.value
        webView.reload()
    }

    func toggleDesktopMode() {
        setUserAgentPreset(desktopMode ? "iphone-safari" : "mac-safari")
    }
    func findInPage(_ text: String) {
        guard !text.isEmpty else { return }
        webView.find(text, configuration: WKFindConfiguration()) { _ in }
    }
    func zoom(by delta: CGFloat) {
        webView.pageZoom = min(3, max(0.5, webView.pageZoom + delta))
    }
    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }
    func stop() { webView.stopLoading() }

    func goHome() {
        appLoad = true
        webView.load(URLRequest(url: URL(string: "about:blank")!))
        currentURL = nil
        pageTitle = ""
    }

    // MARK: - Bookmarks / history

    var isCurrentPageBookmarked: Bool {
        guard let currentURL else { return false }
        return bookmarks.contains { $0.urlString == currentURL.absoluteString }
    }

    func toggleBookmarkForCurrentPage() {
        refreshLists()
        guard let currentURL else { return }
        if let index = bookmarks.firstIndex(where: { $0.urlString == currentURL.absoluteString }) {
            bookmarks.remove(at: index)
        } else {
            let title = pageTitle.isEmpty ? (currentURL.host ?? currentURL.absoluteString) : pageTitle
            bookmarks.insert(
                Bookmark(id: UUID(), title: title, urlString: currentURL.absoluteString, createdAt: Date()),
                at: 0
            )
        }
        saveBookmarks()
    }

    func deleteBookmarks(at offsets: IndexSet) {
        refreshLists()
        bookmarks.remove(atOffsets: offsets)
        saveBookmarks()
    }

    func clearHistory() {
        history = []
        saveHistory()
    }

    private func recordHistory(url: URL, title: String) {
        refreshLists()
        if history.first?.urlString == url.absoluteString {
            // Same page again (reload / title arrived late): refresh title.
            if !title.isEmpty {
                history[0].title = title
                saveHistory()
            }
            return
        }
        history.insert(
            HistoryEntry(
                id: UUID(),
                title: title.isEmpty ? (url.host ?? url.absoluteString) : title,
                urlString: url.absoluteString,
                visitedAt: Date()
            ),
            at: 0
        )
        if history.count > 100 {
            history = Array(history.prefix(100))
        }
        saveHistory()
    }

    private func saveBookmarks() {
        Self.cachedBookmarks = bookmarks
        save(bookmarks, to: Self.bookmarksURL)
    }

    private func saveHistory() {
        Self.cachedHistory = history
        save(history, to: Self.historyURL)
    }

    private static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        // Cap launch IO: bookmarks/history are small by design.
        let size = (try? FileManager.default.attributesOfItem(
            atPath: url.path))?[.size] as? NSNumber
        guard (size?.int64Value ?? 0) <= 4 * 1024 * 1024,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func save<T: Encodable>(_ value: T, to url: URL) {
        DispatchQueue.global(qos: .utility).async {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    func clearCookiesAndCache(completion: @escaping () -> Void) {
        let store = WKWebsiteDataStore.default()
        store.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: .distantPast
        ) {
            DispatchQueue.main.async { completion() }
        }
    }

    // MARK: - Downloading from the browser

    func presentDownloadActions(for url: URL, suggestedName: String? = nil) {
        DispatchQueue.main.async {
            self.downloadActionName = suggestedName
            self.downloadActionURL = url
        }
    }

    /// Download inside the web view itself: the only route that works for
    /// blob:/data: links and POST-triggered files, and it keeps the site's
    /// cookies because WebKit makes the request.
    func startNativeDownload(request: URLRequest) {
        webView.startDownload(using: request) { [weak self] download in
            guard let self else { return }
            download.delegate = self
            self.nativeDownloads[ObjectIdentifier(download)] = download
        }
    }

    /// Entry point for every browser-triggered download. Attaches the site's
    /// cookies, the current page as Referer, and the browser User-Agent so
    /// logged-in / hotlink-protected files still download in the background.
    func requestDownload(url: URL, suggestedName: String? = nil) {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "blob" || scheme == "data" {
            startNativeDownload(request: URLRequest(url: url))
            return
        }
        guard scheme == "http" || scheme == "https" else {
            alertMessage = "Only http/https links can be downloaded."
            return
        }
        let referer = currentURL?.absoluteString
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self else { return }
            var headers: [String: String] = ["User-Agent": self.webView.customUserAgent ?? Self.userAgent]
            if let referer, referer != url.absoluteString {
                headers["Referer"] = referer
            }
            let cookieHeader = Self.cookieHeader(from: cookies, for: url)
            if !cookieHeader.isEmpty {
                headers["Cookie"] = cookieHeader
            }
            DispatchQueue.main.async {
                self.downloadHandler?(url, headers, suggestedName)
            }
        }
    }

    static func cookieHeader(from cookies: [HTTPCookie], for url: URL) -> String {
        guard let host = url.host?.lowercased() else { return "" }
        let path = url.path.isEmpty ? "/" : url.path
        let matching = cookies.filter { cookie in
            var domain = cookie.domain.lowercased()
            if domain.hasPrefix(".") { domain.removeFirst() }
            let domainMatches = host == domain || host.hasSuffix("." + domain)
            let pathMatches = cookie.path.isEmpty || path.hasPrefix(cookie.path)
            let secureOK = !cookie.isSecure || url.scheme?.lowercased() == "https"
            return domainMatches && pathMatches && secureOK
        }
        return matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    /// Scan the loaded page for downloadable media and file links.
    func scanPageForMedia(completion: @escaping ([MediaItem]) -> Void) {
        let extensions = Self.downloadableExtensions.sorted().joined(separator: "|")
        let script = """
        (function() {
          var out = [];
          var seen = {};
          function add(u, label, kind) {
            if (!u) return;
            var abs = u;
            try { abs = new URL(u, location.href).href; } catch (e) {}
            if (seen[abs]) return;
            seen[abs] = 1;
            out.push({url: abs, label: label || abs, kind: kind || 'file'});
          }
          var title = document.title || location.hostname;
          document.querySelectorAll('video').forEach(function(v) {
            add(v.currentSrc || v.src, title, 'video');
            v.querySelectorAll('source').forEach(function(s) { add(s.src, title, 'video'); });
          });
          document.querySelectorAll('audio').forEach(function(a) {
            add(a.currentSrc || a.src, title, 'audio');
            a.querySelectorAll('source').forEach(function(s) { add(s.src, title, 'audio'); });
          });
          var og = document.querySelector('meta[property="og:video"], meta[property="og:video:url"], meta[name="twitter:player:stream"]');
          if (og) add(og.getAttribute('content'), title, 'video');
          var re = new RegExp('\\\\.(' + '\(extensions)' + ')(\\\\?|#|$)', 'i');
          document.querySelectorAll('a[href]').forEach(function(a) {
            if (re.test(a.href)) {
              var label = (a.textContent || '').trim();
              add(a.href, label || a.href.split('/').pop(), 'file');
            }
          });
          return out;
        })()
        """
        webView.evaluateJavaScript(script) { result, _ in
            var items: [MediaItem] = []
            if let array = result as? [[String: Any]] {
                for entry in array {
                    guard let url = entry["url"] as? String, !url.isEmpty else { continue }
                    let label = (entry["label"] as? String) ?? url
                    let kind = (entry["kind"] as? String) ?? "file"
                    items.append(MediaItem(
                        urlString: url,
                        label: label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? url : label,
                        kind: kind
                    ))
                }
            }
            DispatchQueue.main.async { completion(items) }
        }
    }
}

// MARK: - WKNavigationDelegate

extension BrowserModel: WKNavigationDelegate {
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        #if DEBUG
        print("[GimmeBrowser] NAV action type=\(navigationAction.navigationType.rawValue) main=\(navigationAction.targetFrame?.isMainFrame.description ?? "nil") popup=\(navigationAction.targetFrame == nil) download=\(navigationAction.shouldPerformDownload) host=\(url.host ?? "nil") path=\(url.path)")
        #endif
        if scheme == "magnet" {
            decisionHandler(.cancel)
            magnetHandler?(url.absoluteString)
            return
        }
        if scheme != "http" && scheme != "https" && scheme != "about"
            && scheme != "data" && scheme != "blob" {
            // tel:, mailto:, App Store links, other apps: hand off to iOS.
            decisionHandler(.cancel)
            // Ads bounce people into the App Store and other apps.
            if !AdBlocker.isOn || navigationAction.navigationType == .linkActivated {
                UIApplication.shared.open(url)
            }
            return
        }
        // Link catcher: tapped file links download instead of navigating.
        let tappedExt = (url.lastPathComponent as NSString).pathExtension.lowercased()
        let catchExts: Set<String> = ["zip","rar","7z","tar","gz","bz2","xz","dmg","iso","apk","ipa","epub","exe","msi","bin"]
        if navigationAction.navigationType == .linkActivated,
           navigationAction.targetFrame?.isMainFrame == true,
           catchExts.contains(tappedExt) {
            decisionHandler(.cancel)
            presentDownloadActions(for: url)
            return
        }
        if navigationAction.shouldPerformDownload {
            // blob:/data:/POST files only exist inside this web view or
            // need the request body: hand them to native WKDownload.
            // Plain http(s) GET files keep the confirm sheet so they can
            // run segmented in the background.
            let method = navigationAction.request.httpMethod?.uppercased() ?? "GET"
            if scheme == "blob" || scheme == "data" || method != "GET" {
                decisionHandler(.download)
            } else {
                decisionHandler(.cancel)
                presentDownloadActions(for: url)
            }
            return
        }
        if navigationAction.targetFrame == nil {
            // target="_blank" / window.open: download files, load pages here.
            let ext = (url.lastPathComponent as NSString).pathExtension.lowercased()
            decisionHandler(.cancel)
            if scheme == "blob" || scheme == "data" {
                startNativeDownload(request: navigationAction.request)
            } else if Self.downloadableExtensions.contains(ext) {
                presentDownloadActions(for: url)
            } else if AdBlocker.isOn, isPopup(url) {
                // Download buttons often open the file server in a new
                // window: try it here, where only a file gets through.
                if !AdBlocker.isAdHost(url) {
                    checkingRedirect = true
                    pendingMethod = navigationAction.request.httpMethod?.uppercased() ?? "GET"
                    webView.load(navigationAction.request)
                } else {
                    blockedURL = url
                }
            } else if let openInNewTab {
                openInNewTab(url)
            } else {
                webView.load(navigationAction.request)
            }
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true {
            pendingMethod = navigationAction.request.httpMethod?.uppercased() ?? "GET"
            let fromApp = appLoad
            appLoad = false
            // Redirect hops of one already being checked stay checked.
            if fromApp || !isProvisional { checkingRedirect = false }
            if AdBlocker.isOn, !fromApp, isForced(url, navigationAction.navigationType) {
                if AdBlocker.isAdHost(url) {
                    decisionHandler(.cancel)
                    if navigationAction.navigationType == .linkActivated { blockedURL = url }
                    return
                }
                checkingRedirect = true
            }
        }
        decisionHandler(.allow)
    }

    /// A new window pointing at another website.
    private func isPopup(_ url: URL) -> Bool {
        if AdBlocker.isAdHost(url) { return true }
        guard let page = webView.url, page.host != nil else { return false }
        return !AdBlocker.isSameSite(page, url)
    }

    /// The page sending you somewhere you didn't ask to go.
    private func isForced(_ url: URL, _ type: WKNavigationType) -> Bool {
        if AdBlocker.isAdHost(url) { return true }
        // Taps, forms, back and reload are yours; .other is scripts.
        guard type == .other, !isProvisional,
              let page = webView.url, page.host != nil, url.host != nil
        else { return false }
        return !AdBlocker.isSameSite(page, url)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isProvisional = true
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        isProvisional = false
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let response = navigationResponse.response
        #if DEBUG
        print("[GimmeBrowser] NAV response main=\(navigationResponse.isForMainFrame) mime=\(response.mimeType ?? "nil") canShow=\(navigationResponse.canShowMIMEType) host=\(response.url?.host ?? "nil") status=\((response as? HTTPURLResponse)?.statusCode ?? -1)")
        #endif
        let isAttachment = (response as? HTTPURLResponse)
            .flatMap { $0.value(forHTTPHeaderField: "Content-Disposition") }?
            .lowercased().contains("attachment") == true
        let isFile = isAttachment || !navigationResponse.canShowMIMEType
        if checkingRedirect, navigationResponse.isForMainFrame, let url = response.url {
            checkingRedirect = false
            let type = response.mimeType?.lowercased() ?? ""
            if !isFile, type == "text/html" || type == "application/xhtml+xml" {
                decisionHandler(.cancel)
                blockedURL = url
            } else if pendingMethod != "GET" {
                decisionHandler(.download)
            } else {
                decisionHandler(.cancel)
                presentDownloadActions(
                    for: url,
                    suggestedName: DownloadManager.filename(from: response, fallbackURL: url))
            }
            return
        }
        if isFile, let url = response.url {
            // POST-triggered files must stay in WebKit (body + cookies);
            // GET files go to the background engine with the real
            // Content-Disposition filename preserved.
            if pendingMethod != "GET" || url.scheme == "blob" || url.scheme == "data" {
                decisionHandler(.download)
            } else {
                decisionHandler(.cancel)
                presentDownloadActions(
                    for: url,
                    suggestedName: DownloadManager.filename(from: response, fallbackURL: url))
            }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let url = webView.url, url.scheme == "http" || url.scheme == "https" {
            recordHistory(url: url, title: webView.title ?? "")
        }
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        isProvisional = false
        checkingRedirect = false
        let nsError = error as NSError
        // -999 = cancelled (we intercepted it as a download, or user stopped).
        if nsError.code == NSURLErrorCancelled { return }
        let ns = error as NSError
        // 102 frame load interrupted = download navigation we cancelled; -999 cancelled.
        if ns.code == 102 || ns.code == NSURLErrorCancelled { return }
        alertMessage = error.localizedDescription
    }

    func webView(_ webView: WKWebView,
                 navigationAction: WKNavigationAction,
                 didBecome download: WKDownload) {
        download.delegate = self
        nativeDownloads[ObjectIdentifier(download)] = download
    }

    func webView(_ webView: WKWebView,
                 navigationResponse: WKNavigationResponse,
                 didBecome download: WKDownload) {
        download.delegate = self
        nativeDownloads[ObjectIdentifier(download)] = download
    }
}

// MARK: - WKDownloadDelegate

extension BrowserModel: WKDownloadDelegate {
    func download(_ download: WKDownload,
                  decideDestinationUsing response: URLResponse,
                  suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let folder = DownloadManager.downloadsURL
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        var name = DownloadManager.sanitizeFilename(suggestedFilename)
        if name.isEmpty {
            name = DownloadManager.filename(from: response, fallbackURL: response.url)
        }
        name = DownloadManager.ensuringExtension(
            name, mimeType: response.mimeType, url: response.url)
        let unique = DownloadManager.dedupedFilename(name, in: folder)
        let destination = folder.appendingPathComponent(unique)
        nativeDestinations[ObjectIdentifier(download)] = destination
        completionHandler(destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        nativeDownloads[key] = nil
        guard let destination = nativeDestinations.removeValue(forKey: key) else { return }
        completedDownloadHandler?(destination, destination.lastPathComponent)
    }

    func download(_ download: WKDownload,
                  didFailWithError error: Error,
                  resumeData: Data?) {
        let key = ObjectIdentifier(download)
        nativeDownloads[key] = nil
        nativeDestinations[key] = nil
        alertMessage = "Download failed: \(error.localizedDescription)"
    }
}

// MARK: - WKUIDelegate

extension BrowserModel: WKUIDelegate {
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        // window.open() lands here, NOT in decidePolicyFor. Returning nil
        // without acting made download buttons on file hosts do nothing.
        #if DEBUG
        print("[GimmeBrowser] UI createWebView popup host=\(navigationAction.request.url?.host ?? "nil") type=\(navigationAction.navigationType.rawValue) targetFrameNil=\(navigationAction.targetFrame == nil)")
        #endif
        guard let url = navigationAction.request.url else { return nil }
        let scheme = url.scheme?.lowercased() ?? ""
        let method = navigationAction.request.httpMethod?.uppercased() ?? "GET"
        if scheme == "magnet" {
            magnetHandler?(url.absoluteString)
        } else if scheme == "blob" || scheme == "data" || method != "GET" {
            startNativeDownload(request: navigationAction.request)
        } else if scheme == "http" || scheme == "https" {
            let ext = (url.lastPathComponent as NSString).pathExtension.lowercased()
            if navigationAction.shouldPerformDownload
                || Self.downloadableExtensions.contains(ext) {
                presentDownloadActions(for: url)
            } else if AdBlocker.isAdHost(url) {
                blockedURL = url
            } else if AdBlocker.isOn, isPopup(url) {
                // Cross-site window: file servers get through, ad pages
                // get stopped by the response check.
                checkingRedirect = true
                pendingMethod = method
                webView.load(navigationAction.request)
            } else if let openInNewTab {
                openInNewTab(url)
            } else {
                webView.load(navigationAction.request)
            }
        }
        return nil
    }

    func webView(_ webView: WKWebView,
                 contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                 completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        guard let linkURL = elementInfo.linkURL else {
            completionHandler(nil)
            return
        }
        let configuration = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            let download = UIAction(
                title: "Download Link",
                image: UIImage(systemName: "arrow.down.circle")
            ) { _ in
                self?.requestDownload(url: linkURL)
            }
            let copy = UIAction(
                title: "Copy Link",
                image: UIImage(systemName: "doc.on.doc")
            ) { _ in
                UIPasteboard.general.url = linkURL
            }
            let newTab = UIAction(
                title: "Open in New Tab",
                image: UIImage(systemName: "plus.square.on.square")
            ) { _ in
                self?.openInNewTab?(linkURL)
            }
            return UIMenu(title: linkURL.absoluteString, children: [newTab, download, copy])
        }
        completionHandler(configuration)
    }
}
