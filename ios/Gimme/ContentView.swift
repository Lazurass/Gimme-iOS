import SwiftUI
import UIKit

extension Color {
    /// Gimme purple (default accent; user can recolor in Settings).
    static let gimmePurple = Color(red: 0x7C / 255.0, green: 0x3A / 255.0, blue: 0xED / 255.0)
}

private enum AppTab: Hashable {
    case browser
    case downloads
    case library
    case store
    case torrent
    case settings
}

struct ContentView: View {
    @EnvironmentObject private var manager: DownloadManager
    @EnvironmentObject private var torrents: TorrentManager
    @StateObject private var browser = BrowserModel()
    @State private var selectedTab: AppTab = .browser
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("gimmeClipboardWatcher") private var clipboardWatcher = true
    @State private var clipboardLink: String?
    @StateObject private var social = SocialCoordinator()
    @StateObject private var store = StoreManager()
    @State private var pendingDuplicate: (url: URL, headers: [String: String], name: String)?

    var body: some View {
        TabView(selection: $selectedTab) {
            BrowserView(model: browser)
                .tabItem {
                    Image(systemName: "safari")
                }
                .accessibilityLabel("Browser")
                .tag(AppTab.browser)

            DownloadsView()
                .tabItem {
                    Image(systemName: "arrow.down.circle.fill")
                }
                .accessibilityLabel("Downloads")
                .badge(manager.activeCount)
                .tag(AppTab.downloads)

            LibraryView()
                .tabItem {
                    Image(systemName: "folder.fill")
                }
                .accessibilityLabel("Library")
                .tag(AppTab.library)

            StoreView(store: store) {
                selectedTab = .downloads
            }
                .tabItem {
                    Image(systemName: "storefront.fill")
                }
                .accessibilityLabel("Store")
                .tag(AppTab.store)

            TorrentView()
                .tabItem {
                    Image(systemName: "globe")
                }
                .accessibilityLabel("Torrent")
                .badge(torrents.records.filter { $0.state == .queued }.count)
                .tag(AppTab.torrent)

            SettingsView(browser: browser)
                .tabItem {
                    Image(systemName: "gearshape.fill")
                }
                .accessibilityLabel("Settings")
                .tag(AppTab.settings)
        }
        .environmentObject(social)
        .sheet(item: $social.result) { result in
            SocialPickerSheet(result: result) { option in
                startSocialDownload(option, from: result)
            }
        }
        .alert("Gimme", isPresented: Binding(
            get: { social.errorMessage != nil },
            set: { if !$0 { social.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { social.errorMessage = nil }
        } message: {
            Text(social.errorMessage ?? "")
        }
        .overlay {
            if let platform = social.resolvingPlatform {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Grabbing from \(platform.rawValue)…")
                        .font(.subheadline.weight(.semibold))
                }
                .padding(24)
                .gimmeGlass(cornerRadius: 24)
            }
        }
        .onAppear {
            social.onPick = { option, result in
                startSocialDownload(option, from: result)
            }
            browser.downloadHandler = { url, headers in
                if SocialExtractor.isSocialPage(url) {
                    social.handle(url)
                } else if let duplicate = manager.findDuplicate(url: url) {
                    pendingDuplicate = (url, headers, duplicate.filename)
                } else if manager.addDownload(url: url, headers: headers) {
                    selectedTab = .downloads
                }
            }
            browser.magnetHandler = { magnet in
                if torrents.addMagnet(magnet) {
                    selectedTab = .torrent
                }
            }
        }
        .onOpenURL { url in
            handleIncoming(url)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { checkClipboard() }
        }
        .confirmationDialog(
            "Already downloaded / downloading",
            isPresented: Binding(
                get: { pendingDuplicate != nil },
                set: { if !$0 { pendingDuplicate = nil } }),
            titleVisibility: .visible
        ) {
            Button("Download Anyway") {
                if let pending = pendingDuplicate,
                   manager.addDownload(url: pending.url, headers: pending.headers,
                                       allowDuplicate: true) {
                    selectedTab = .downloads
                }
                pendingDuplicate = nil
            }
            Button("Cancel", role: .cancel) { pendingDuplicate = nil }
        } message: {
            Text("\(pendingDuplicate?.name ?? "This file") is already in your downloads.")
        }
        .confirmationDialog(
            "Link copied — Download?",
            isPresented: Binding(
                get: { clipboardLink != nil },
                set: { if !$0 { clipboardLink = nil } }),
            titleVisibility: .visible
        ) {
            Button("Download") {
                if let link = clipboardLink { downloadClipboardLink(link) }
                clipboardLink = nil
            }
            if clipboardLink?.lowercased().hasPrefix("magnet:") != true {
                Button("Open in Browser") {
                    if let link = clipboardLink, let url = URL(string: link) {
                        browser.load(url: url)
                        selectedTab = .browser
                    }
                    clipboardLink = nil
                }
            }
            Button("Dismiss", role: .cancel) { clipboardLink = nil }
        } message: {
            Text(clipboardLink ?? "")
        }
    }

    /// Clipboard watcher: on becoming active, prompt once per copied link.
    /// No background polling (iOS forbids it); reading the pasteboard may
    /// show the system paste banner.
    private func checkClipboard() {
        guard clipboardWatcher else { return }
        let pasteboard = UIPasteboard.general
        let defaults = UserDefaults.standard
        let lastCount = defaults.integer(forKey: "gimmePasteboardChangeCount")
        guard pasteboard.changeCount != lastCount else { return }
        defaults.set(pasteboard.changeCount, forKey: "gimmePasteboardChangeCount")
        guard let raw = pasteboard.string?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty, !raw.contains(" "), !raw.contains("\n") else { return }
        let lower = raw.lowercased()
        let isMagnet = lower.hasPrefix("magnet:")
        let isWeb = (lower.hasPrefix("http://") || lower.hasPrefix("https://"))
            && URL(string: raw)?.host != nil
        guard isMagnet || isWeb else { return }
        guard defaults.string(forKey: "gimmeLastPromptedLink") != raw else { return }
        defaults.set(raw, forKey: "gimmeLastPromptedLink")
        clipboardLink = raw
    }

    private func downloadClipboardLink(_ link: String) {
        if link.lowercased().hasPrefix("magnet:") {
            if torrents.addMagnet(link) { selectedTab = .torrent }
            return
        }
        guard let url = URL(string: link) else { return }
        if SocialExtractor.isSocialPage(url) {
            social.handle(url)
        } else if let duplicate = manager.findDuplicate(url: url) {
            pendingDuplicate = (url, [:], duplicate.filename)
        } else if manager.addDownload(url: url) {
            selectedTab = .downloads
        }
    }

    /// gimme://download?url=<percent-encoded direct link>
    /// gimme://torrent?magnet=<percent-encoded magnet link>
    private func handleIncoming(_ url: URL) {
        guard url.scheme?.lowercased() == "gimme",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return
        }
        if let magnet = components.queryItems?.first(where: { $0.name == "magnet" })?.value {
            if torrents.addMagnet(magnet) {
                selectedTab = .torrent
            }
            return
        }
        guard let raw = components.queryItems?.first(where: { $0.name == "url" })?.value else {
            return
        }
        if raw.lowercased().hasPrefix("magnet:") {
            if torrents.addMagnet(raw) {
                selectedTab = .torrent
            }
            return
        }
        guard let target = URL(string: raw) else { return }
        if SocialExtractor.isSocialPage(target) {
            social.handle(target)
        } else if manager.addDownload(url: target) {
            selectedTab = .downloads
        }
    }
}


extension ContentView {
    fileprivate func startSocialDownload(_ option: SocialMediaOption,
                                         from result: SocialResult) {
        let name = result.suggestedFilename(for: option)
        if manager.addDownload(url: option.url, headers: option.headers,
                               suggestedName: name, allowDuplicate: true,
                               isSocial: true) {
            selectedTab = .downloads
        }
    }
}
