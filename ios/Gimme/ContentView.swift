import SwiftUI

extension Color {
    /// Gimme purple (default accent; user can recolor in Settings).
    static let gimmePurple = Color(red: 0x7C / 255.0, green: 0x3A / 255.0, blue: 0xED / 255.0)
}

private enum AppTab: Hashable {
    case browser
    case downloads
    case library
    case torrent
    case settings
}

struct ContentView: View {
    @EnvironmentObject private var manager: DownloadManager
    @EnvironmentObject private var torrents: TorrentManager
    @StateObject private var browser = BrowserModel()
    @State private var selectedTab: AppTab = .browser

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
        .onAppear {
            browser.downloadHandler = { url, headers in
                if manager.addDownload(url: url, headers: headers) {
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
        if manager.addDownload(url: target) {
            selectedTab = .downloads
        }
    }
}
