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
    ]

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
            forIdentifier: "gimme-adblock-3", encodedContentRuleList: rules
        ) { list, _ in
            DispatchQueue.main.async {
                if let list, isOn { controller.add(list) }
                completion?()
            }
        }
    }
}
