import SwiftUI
import UIKit

extension Color {
    /// Gimme purple (default accent; user can recolor in Settings).
    static let gimmePurple = Color(red: 0x7C / 255.0, green: 0x3A / 255.0, blue: 0xED / 255.0)
}

private enum AppTab: Hashable, CaseIterable {
    case browser
    case downloads
    case library
    case store
    case torrent
    case settings

    var icon: String {
        switch self {
        case .browser: return "safari"
        case .downloads: return "arrow.down.circle.fill"
        case .library: return "folder.fill"
        case .store: return "storefront.fill"
        case .torrent: return "globe"
        case .settings: return "gearshape.fill"
        }
    }

    var label: String {
        switch self {
        case .browser: return "Browser"
        case .downloads: return "Downloads"
        case .library: return "Library"
        case .store: return "Store"
        case .torrent: return "Torrent"
        case .settings: return "Settings"
        }
    }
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
    /// Tabs are built lazily on first visit and kept alive afterwards.
    /// Building all six at launch (Store cache parse, Library scan,
    /// Settings form…) blocked the first frame and watchdog-killed the
    /// app on reopen; stock TabView also collapses 6 tabs into "More".
    @State private var visitedTabs: Set<AppTab> = [.browser]
    @State private var keyboardVisible = false
    @Environment(\.gimmeAccent) private var accent

    var body: some View {
        ZStack {
            tabContent(.browser) { BrowserView(model: browser) }
            tabContent(.downloads) { DownloadsView() }
            tabContent(.library) { LibraryView() }
            tabContent(.store) {
                StoreView(store: store) { selectedTab = .downloads }
            }
            tabContent(.torrent) { TorrentView() }
            tabContent(.settings) { SettingsView(browser: browser) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !keyboardVisible {
                tabBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillShowNotification)) { _ in
            withAnimation(.easeOut(duration: 0.2)) { keyboardVisible = true }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(.easeOut(duration: 0.2)) { keyboardVisible = false }
        }
        .onChange(of: selectedTab) { _, tab in
            visitedTabs.insert(tab)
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
            if phase == .active {
                // Defer: reading the pasteboard during the launch/resume
                // frame can stall (and pops the system paste banner over
                // a black screen). Let the UI settle first.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    checkClipboard()
                }
            }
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


    /// One tab's content: built on first visit, kept alive (state, scroll,
    /// web view) but hidden + non-interactive while another tab is selected.
    @ViewBuilder
    private func tabContent<Content: View>(_ tab: AppTab,
                                           @ViewBuilder content: () -> Content) -> some View {
        if visitedTabs.contains(tab) || selectedTab == tab {
            content()
                .opacity(selectedTab == tab ? 1 : 0)
                .allowsHitTesting(selectedTab == tab)
                .accessibilityHidden(selectedTab != tab)
                .zIndex(selectedTab == tab ? 1 : 0)
        }
    }

    private func badgeCount(for tab: AppTab) -> Int {
        switch tab {
        case .downloads: return manager.activeCount
        case .torrent: return torrents.records.filter { $0.state == .queued }.count
        default: return 0
        }
    }

    /// Custom Liquid Glass icon-only tab bar: all six tabs always visible
    /// (stock TabView hides tabs 5-6 behind "More" on iPhone).
    private var tabBar: some View {
        HStack(spacing: 2) {
            ForEach(AppTab.allCases, id: \.self) { tab in
                Button {
                    if selectedTab != tab {
                        selectedTab = tab
                    }
                } label: {
                    Image(systemName: tab.icon)
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(selectedTab == tab ? accent : Color.primary.opacity(0.75))
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background {
                            if selectedTab == tab {
                                Capsule()
                                    .fill(accent.opacity(0.18))
                                    .padding(.horizontal, 2)
                                    .padding(.vertical, 3)
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            let count = badgeCount(for: tab)
                            if count > 0 {
                                Text(count > 99 ? "99+" : "\(count)")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.red, in: Capsule())
                                    .offset(x: -8, y: 2)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.label)
                .accessibilityAddTraits(selectedTab == tab ? [.isSelected] : [])
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .gimmeGlassCapsule(interactive: true)
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 4)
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
