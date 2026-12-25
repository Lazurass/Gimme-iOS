import UIKit
import UniformTypeIdentifiers

/// Share-sheet entry point: grab the first URL (or a URL inside shared text),
/// hand it to the main app via gimme://download?url=..., and get out of the way.
/// No app group needed, which keeps sideload signing simple.
final class ShareViewController: UIViewController {
    private let label = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.05, green: 0.03, blue: 0.10, alpha: 1)
        label.text = "Sending to Gimme…"
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .headline)
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        ])
        extractURL()
    }

    private func extractURL() {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            finish(message: "No link found.")
            return
        }
        let providers = items.flatMap { $0.attachments ?? [] }
        // Prefer a real URL attachment, fall back to plain text containing one.
        if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }) {
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { [weak self] item, _ in
                DispatchQueue.main.async {
                    if let url = item as? URL {
                        self?.openInGimme(url)
                    } else if let string = item as? String, let magnet = Self.magnetLink(in: string) {
                        self?.openMagnetInGimme(magnet)
                    } else if let string = item as? String, let url = Self.firstURL(in: string) {
                        self?.openInGimme(url)
                    } else {
                        self?.finish(message: "No link found.")
                    }
                }
            }
            return
        }
        if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }) {
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { [weak self] item, _ in
                DispatchQueue.main.async {
                    if let string = item as? String, let magnet = Self.magnetLink(in: string) {
                        self?.openMagnetInGimme(magnet)
                    } else if let string = item as? String, let url = Self.firstURL(in: string) {
                        self?.openInGimme(url)
                    } else {
                        self?.finish(message: "No link found in that text.")
                    }
                }
            }
            return
        }
        finish(message: "No link found.")
    }

    private static func firstURL(in text: String) -> URL? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..., in: text)
        if let match = detector?.firstMatch(in: text, options: [], range: range),
           let url = match.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return url
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return url
        }
        return nil
    }

    private static func magnetLink(in text: String) -> String? {
        guard let range = text.range(of: "magnet:?", options: .caseInsensitive) else {
            return nil
        }
        let candidate = String(text[range.lowerBound...])
            .components(separatedBy: .whitespacesAndNewlines).first ?? ""
        return candidate.lowercased().contains("xt=urn:btih:") ? candidate : nil
    }

    private func openMagnetInGimme(_ magnet: String) {
        var components = URLComponents()
        components.scheme = "gimme"
        components.host = "torrent"
        components.queryItems = [URLQueryItem(name: "magnet", value: magnet)]
        guard let url = components.url else {
            finish(message: "Couldn't build the Gimme link.")
            return
        }
        extensionContext?.open(url) { [weak self] success in
            DispatchQueue.main.async {
                if !success {
                    self?.openViaResponderChain(url)
                }
                self?.complete()
            }
        }
    }

    private func openInGimme(_ target: URL) {
        var components = URLComponents()
        components.scheme = "gimme"
        components.host = "download"
        components.queryItems = [URLQueryItem(name: "url", value: target.absoluteString)]
        guard let url = components.url else {
            finish(message: "Couldn't build the Gimme link.")
            return
        }
        extensionContext?.open(url) { [weak self] success in
            DispatchQueue.main.async {
                if !success {
                    // Share extensions can't always use extensionContext.open;
                    // walk the responder chain to UIApplication as a fallback.
                    self?.openViaResponderChain(url)
                }
                self?.complete()
            }
        }
    }

    private func openViaResponderChain(_ url: URL) {
        var responder: UIResponder? = self
        let selector = Selector("openURL:")
        while let current = responder {
            if current.responds(to: selector) {
                current.perform(selector, with: url)
                return
            }
            responder = current.next
        }
    }

    private func finish(message: String) {
        label.text = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            self?.complete()
        }
    }

    private func complete() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
