import WebKit

/// Blocks requests to common ad and tracker hosts and hides ad slots.
enum AdBlocker {
    static var isOn: Bool {
        UserDefaults.standard.object(forKey: "gimmeAdBlock") as? Bool ?? true
    }

    private static let hosts = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com",
        "google-analytics.com", "googletagservices.com", "adservice.google.com",
        "amazon-adsystem.com", "adsrvr.org", "adnxs.com", "taboola.com",
        "outbrain.com", "criteo.com", "criteo.net", "scorecardresearch.com",
        "quantserve.com", "pubmatic.com", "rubiconproject.com", "openx.net",
        "casalemedia.com", "smartadserver.com", "advertising.com", "moatads.com",
        "adsafeprotected.com", "hotjar.com", "popads.net", "popcash.net",
        "propellerads.com", "adsterra.com", "exoclick.com", "juicyads.com",
        "mgid.com", "revcontent.com", "zedo.com", "adform.net", "bidswitch.net",
        "onclickads.net", "onclickmega.com", "clickadu.com", "hilltopads.net",
        "highperformanceformat.com", "profitablecpmrate.com", "effectivecpmgate.com",
        "monetag.com", "adcash.com", "clickaine.com", "bidvertiser.com", "a-ads.com",
        "exdynsrv.com", "magsrv.com", "realsrv.com", "tsyndicate.com", "trafficjunky.net",
    ]

    private static let builtIn = Set(hosts)

    /// File hosts whose download buttons/APIs must never be blocked,
    /// even if a public filter list names one of their subdomains.
    private static let fileHosts: Set<String> = [
        "gofile" + ".io", "mediafire" + ".com", "mega" + ".nz",
        "pixeldrain" + ".com", "wetransfer" + ".com",
        "buzzheavier" + ".com",
    ]

    static func isFileHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return fileHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    static func isAdHost(_ url: URL) -> Bool {
        if isFileHost(url) { return false }
        guard let host = url.host?.lowercased() else { return false }
        let labels = host.split(separator: ".")
        guard labels.count > 1 else { return false }
        return (0..<(labels.count - 1)).contains { index in
            let domain = labels[index...].joined(separator: ".")
            return builtIn.contains(domain) || listHosts.contains(domain)
        }
    }

    /// Same website, ignoring subdomains: m.example.com == example.com.
    static func isSameSite(_ a: URL, _ b: URL) -> Bool {
        site(a) == site(b)
    }

    private static func site(_ url: URL) -> String {
        let parts = (url.host?.lowercased() ?? "").split(separator: ".")
        // example.co.uk keeps three labels, example.com keeps two.
        let short: Set<Substring> = ["co", "com", "net", "org", "gov", "edu", "ac"]
        let keep = parts.count > 2 && parts[parts.count - 1].count == 2
            && short.contains(parts[parts.count - 2]) ? 3 : 2
        return parts.suffix(keep).joined(separator: ".")
    }

    private static func blockRule(_ host: String) -> [String: Any] {
        // Content blockers have no "|" in patterns; one bad rule drops them all.
        let escaped = host.replacingOccurrences(of: ".", with: "\\.")
        return ["trigger": ["url-filter": "^https?://([^/:]+\\.)?\(escaped)[:/]",
                            "load-type": ["third-party"]],
                "action": ["type": "block"]]
    }

    private static func json(_ list: [[String: Any]]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: list)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// ignore-previous-rules exceptions, appended last in each list so
    /// file-host download APIs/buttons are never blocked.
    private static var fileHostExceptions: [[String: Any]] {
        fileHosts.map { host in
            let escaped = host.replacingOccurrences(of: ".", with: "\\.")
            return ["trigger": ["url-filter": "^https?://([^/:]+\\.)?\(escaped)[:/]"],
                    "action": ["type": "ignore-previous-rules"]]
        }
    }

    private static var rules: String {
        var list = hosts.map(blockRule)
        list += fileHostExceptions
        list.append(["trigger": ["url-filter": ".*"],
                     "action": ["type": "css-display-none",
                                "selector": "ins.adsbygoogle, [id^='google_ads_'], [id^='div-gpt-ad'], .ad-banner, .adsbox, [class^='taboola'], .OUTBRAIN"]])
        return json(list)
    }

    // MARK: - Public filter lists (EasyList, uBlock Origin, Peter Lowe)

    private static let sources = [
        "https://easylist.to/easylist/easylist.txt",
        "https://ublockorigin.github.io/uAssets/filters/filters.txt",
        "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=nohtml&showintro=0&mimetype=plaintext",
    ]
    private static let listID = "gimme-lists-2"
    private static let webViews = NSHashTable<WKWebView>.weakObjects()
    private static var updating = false

    private static var cacheURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("adhosts.txt")
    }

    private static var listHosts: Set<String> = {
        let text = (try? String(contentsOf: cacheURL, encoding: .utf8)) ?? ""
        return Set(text.split(separator: "\n").map(String.init))
    }()

    /// Fetches the lists again when the saved copy is over three days old.
    private static func updateListsIfOld(force: Bool = false) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: cacheURL.path)
        let saved = attributes?[.modificationDate] as? Date ?? .distantPast
        guard !updating,
              force || Date().timeIntervalSince(saved) > 3 * 24 * 3600 else { return }
        updating = true
        Task.detached(priority: .utility) {
            var blocked: Set<String> = []
            var allowed: Set<String> = []
            for source in sources {
                guard let url = URL(string: source),
                      let (data, response) = try? await URLSession.shared.data(from: url),
                      (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
                parse(String(decoding: data, as: UTF8.self), &blocked, &allowed)
            }
            let found = Array(blocked.subtracting(allowed).prefix(60_000))
            await MainActor.run { save(found) }
        }
    }

    private static func save(_ found: [String]) {
        // Offline or a broken download: keep what we had and try again later.
        guard found.count > 500 else { updating = false; return }
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: listID,
            encodedContentRuleList: json(found.map(blockRule) + fileHostExceptions)
        ) { list, _ in
            DispatchQueue.main.async {
                updating = false
                guard list != nil else { return }
                listHosts = Set(found)
                try? FileManager.default.createDirectory(
                    at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? found.joined(separator: "\n").write(to: cacheURL, atomically: true, encoding: .utf8)
                for webView in webViews.allObjects { apply(to: webView) }
            }
        }
    }

    /// Keeps whole-domain rules only: "||host^" lines and bare host names.
    private static func parse(_ text: String, _ blocked: inout Set<String>,
                              _ allowed: inout Set<String>) {
        let options: Set<String> = ["third-party", "3p", "popup", "popunder", "all",
                                    "doc", "document", "important"]
        let letters = Set("abcdefghijklmnopqrstuvwxyz0123456789.-")
        func isHost(_ value: Substring) -> Bool {
            value.contains(".") && !value.hasPrefix(".") && !value.hasSuffix(".")
                && value.allSatisfy { letters.contains($0) }
        }
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = Substring(raw)
            let exception = line.hasPrefix("@@")
            if exception { line = line.dropFirst(2) }
            if line.hasPrefix("||") {
                line = line.dropFirst(2)
                guard let end = line.firstIndex(of: "^") else { continue }
                let host = line[..<end]
                let rest = line[line.index(after: end)...]
                guard isHost(host) else { continue }
                if exception {
                    allowed.insert(String(host))
                } else if rest.isEmpty || (rest.hasPrefix("$")
                    && rest.dropFirst().split(separator: ",").allSatisfy { options.contains(String($0)) }) {
                    blocked.insert(String(host))
                }
            } else if !exception, isHost(line) {
                blocked.insert(String(line))
            }
        }
    }

    // MARK: - Attaching to pages

    static func apply(to webView: WKWebView, completion: (() -> Void)? = nil) {
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        // Keep JS popups enabled so legitimate download handlers can call window.open().
        // WKUIDelegate + navigationDelegate still inspect and block ad popups.
        webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        webViews.add(webView)
        guard isOn else { completion?(); return }
        updateListsIfOld()
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "gimme-adblock-6", encodedContentRuleList: rules
        ) { list, _ in
            DispatchQueue.main.async {
                if let list, isOn { controller.add(list) }
                WKContentRuleListStore.default().lookUpContentRuleList(
                    forIdentifier: listID
                ) { extra, _ in
                    DispatchQueue.main.async {
                        if let extra, isOn {
                            controller.add(extra)
                        } else if isOn {
                            // No compiled list under this ID yet (first run
                            // or rule format changed): fetch and compile.
                            updateListsIfOld(force: true)
                        }
                        completion?()
                    }
                }
            }
        }
    }
}
