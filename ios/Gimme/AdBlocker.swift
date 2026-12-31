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

    static func isAdHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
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

    private static var rules: String {
        var list: [[String: Any]] = hosts.map { host in
            let escaped = host.replacingOccurrences(of: ".", with: "\\.")
            return ["trigger": ["url-filter": "^https?://([^/:]+\\.)?\(escaped)([/:?#]|$)",
                                "load-type": ["third-party"]],
                    "action": ["type": "block"]]
        }
        list.append(["trigger": ["url-filter": ".*"],
                     "action": ["type": "css-display-none",
                                "selector": "ins.adsbygoogle, [id^='google_ads_'], [id^='div-gpt-ad'], .ad-banner, .adsbox, [class^='taboola'], .OUTBRAIN"]])
        let data = (try? JSONSerialization.data(withJSONObject: list)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static func apply(to webView: WKWebView, completion: (() -> Void)? = nil) {
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically = !isOn
        guard isOn else { completion?(); return }
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "gimme-adblock-4", encodedContentRuleList: rules
        ) { list, _ in
            DispatchQueue.main.async {
                if let list, isOn { controller.add(list) }
                completion?()
            }
        }
    }
}
