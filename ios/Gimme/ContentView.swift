import SwiftUI
import UIKit

extension Color {
    /// Gimme purple (default accent; user can recolor in Settings).
    static let gimmePurple = Color(red: 0x7C / 255.0, green: 0x3A / 255.0, blue: 0xED / 255.0)
}

/// Shared layout metrics. The tab bar sits in layout below the tab
/// content (see ContentView), so nothing can render under it;
/// tabBarClearance is just breathing room at the end of scroll
/// content. Bar height: 50pt buttons + 5+5 capsule padding + 4+4
/// outer padding = 68.
enum GimmeLayout {
    static let tabBarHeight: CGFloat = 68
    static let tabBarClearance: CGFloat = 16
}

enum AppTab: Hashable, CaseIterable {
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
    // Deliberately NOT @EnvironmentObject: subscribing here re-evaluated
    // the entire tab hierarchy (and tab bar) on every download-progress
    // publish, which read as app-wide lag and a resume freeze when the
    // backlog landed. Handlers use the singletons; only the tab bar's
    // badges observe them (see GimmeTabBar).
    private var manager: DownloadManager { DownloadManager.shared }
    private var torrents: TorrentManager { TorrentManager.shared }
    @StateObject private var browser = BrowserModel()
    @State private var selectedTab: AppTab = .browser
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("gimmeClipboardWatcher") private var clipboardWatcher = true
    @AppStorage("gimmeAppearanceV2") private var appearanceRaw = "void"
    @AppStorage("gimmeTabPositionV2") private var tabPositionRaw = GimmeTabPosition.left.rawValue
    @State private var clipboardLink: String?
    @StateObject private var social = SocialCoordinator()
    @StateObject private var store = StoreManager()
    @State private var pendingDuplicate: (url: URL, headers: [String: String], name: String)?
    @State private var keyboardVisible = false
    @State private var showSplash = true
    @State private var splashScale: CGFloat = 0.7
    @State private var splashOpacity = 0.0
    @Environment(\.gimmeAccent) private var accent

    var body: some View {
        // The tab bar is IN LAYOUT (VStack), not a safeAreaInset
        // overlay: safeAreaInset does not propagate into each tab's
        // NavigationStack, so the bar rendered on top of the Browser
        // bottom toolbar/Download button and the Downloads search
        // field. In layout, every tab's frame ends above the bar —
        // browser toolbar, searchable fields, lists, and bottom
        // toolbars all clear it by construction.
        ZStack {
            GimmeBackground()
            Group {
              if appearanceRaw == "minimalist" {
                VStack(spacing: 0) {
                    HStack {
                        Image("GimmeLogo").resizable().scaledToFit().frame(width: 28, height: 28).clipShape(RoundedRectangle(cornerRadius: 7))
                        Text("Gimme").font(.headline)
                        Spacer()
                        Button { selectedTab = .library } label: { Image(systemName: "folder").frame(width: 40, height: 40).background(Color.white.opacity(0.08), in: Circle()) }
                        Menu {
                            ForEach(AppTab.allCases, id: \.self) { tab in Button(tab.label, systemImage: tab.icon) { selectedTab = tab } }
                        } label: { Image(systemName: "ellipsis").frame(width: 40, height: 40).background(Color.white.opacity(0.08), in: Circle()) }
                    }.padding(.horizontal, 16).padding(.vertical, 8).foregroundStyle(.white)
                    tabContent
                }
              } else if tabPosition == .left || tabPosition == .right {
                HStack(spacing: 0) {
                    if tabPosition == .left && !keyboardVisible { GimmeTabBar(selectedTab: $selectedTab, vertical: true) }
                    tabContent
                    if tabPosition == .right && !keyboardVisible { GimmeTabBar(selectedTab: $selectedTab, vertical: true) }
                }
              } else {
                VStack(spacing: 0) {
                    if tabPosition == .top && !keyboardVisible { GimmeTabBar(selectedTab: $selectedTab, vertical: false) }
                    tabContent
                    if tabPosition == .bottom && !keyboardVisible { GimmeTabBar(selectedTab: $selectedTab, vertical: false) }
                }
              }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if false {
                // Only the selected tab is in the hierarchy. Keeping
                // all visited tabs alive meant Downloads/Library/
                // Store/Settings bodies re-rendered on every progress
                // publish even while hidden, and resume repainted six
                // glass-heavy hierarchies. The WKWebView itself lives
                // in BrowserModel, so the page survives tab switches
                // without keeping BrowserView mounted.
                Group {
                    switch selectedTab {
                    case .browser:
                        BrowserView(model: browser)
                    case .downloads:
                        DownloadsView()
                    case .library:
                        LibraryView()
                    case .store:
                        StoreView(store: store) { selectedTab = .downloads }
                    case .torrent:
                        TorrentView()
                    case .settings:
                        SettingsView(browser: browser)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // No animation/transition on the bar: animating it in/out
        // relayouts the whole tab on every keyboard toggle and could
        // leave it stuck mid-transition. didHide + tab/scene
        // resets cover the cases where willHide never fires (web-view
        // keyboard, tab switch with keyboard up, LiveContainer).
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardVisible = false
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardDidHideNotification)) { _ in
            keyboardVisible = false
        }
        .onChange(of: selectedTab) { _, _ in
            keyboardVisible = false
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
            if showSplash {
                ZStack {
                    Color.black.ignoresSafeArea()
                    RadialGradient(colors: [accent.opacity(0.45), .clear],
                                   center: .center, startRadius: 0, endRadius: 340)
                        .ignoresSafeArea()
                    VStack(spacing: 14) {
                        Image("GimmeLogo")
                            .resizable().scaledToFit().frame(width: 120, height: 120)
                            .clipShape(RoundedRectangle(cornerRadius: 28))
                            .shadow(color: accent.opacity(0.8), radius: 34)
                        Text("GIMME").font(.system(size: 40, weight: .black, design: .rounded))
                            .foregroundStyle(.white).tracking(6)
                        Text("downloads, but pretty").font(.subheadline)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    .scaleEffect(splashScale).opacity(splashOpacity)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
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
            withAnimation(.spring(response: 0.65, dampingFraction: 0.72)) {
                splashScale = 1.0; splashOpacity = 1.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.15) {
                withAnimation(.easeOut(duration: 0.45)) { showSplash = false }
            }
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
                keyboardVisible = false
                // Defer well past the resume frame: reading the
                // pasteboard can stall (and pops the system paste
                // banner). Resume must paint first; nothing else runs.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    guard UIApplication.shared.applicationState == .active
                    else { return }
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


    private var tabPosition: GimmeTabPosition {
        GimmeTabPosition(rawValue: tabPositionRaw) ?? .left
    }
    @ViewBuilder private var tabContent: some View {
        Group {
            switch selectedTab {
            case .browser: BrowserView(model: browser)
            case .downloads: DownloadsView()
            case .library: LibraryView()
            case .store: StoreView(store: store) { selectedTab = .downloads }
            case .torrent: TorrentView()
            case .settings: SettingsView(browser: browser)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

/// Custom Liquid Glass icon-only tab bar: all six tabs always visible
/// (stock TabView hides tabs 5-6 behind "More" on iPhone). Isolated in
/// its own view so badge updates don't re-render the tab content.
private struct GimmeTabBar: View {
    @Binding var selectedTab: AppTab
    var vertical = false
    @EnvironmentObject private var manager: DownloadManager
    @EnvironmentObject private var torrents: TorrentManager
    @Environment(\.gimmeAccent) private var accent
    @Environment(\.gimmeAppearance) private var appearance

    var body: some View {
        Group {
          if vertical { VStack(spacing: 2) { buttons } } else { HStack(spacing: 2) { buttons } }
        }
        .padding(.horizontal, vertical ? 5 : 8)
        .padding(.vertical, vertical ? 8 : 5)
        .background(appearance.theme?.card ?? (appearance.colorScheme == .light ? Color.white : Color(red: 0.05, green: 0.04, blue: 0.09)), in: RoundedRectangle(cornerRadius: appearance.theme?.radius ?? 28))
        .overlay { RoundedRectangle(cornerRadius: appearance.theme?.radius ?? 28).stroke(appearance.theme?.border ?? accent.opacity(0.45), lineWidth: 1).allowsHitTesting(false) }
        .shadow(color: accent.opacity(0.35), radius: 16, y: 4)
        .padding(.horizontal, vertical ? 6 : 14)
        .padding(.vertical, vertical ? 14 : 4)
    }
    @ViewBuilder private var buttons: some View {
            ForEach(AppTab.allCases, id: \.self) { tab in
                Button {
                    if selectedTab != tab {
                        selectedTab = tab
                    }
                } label: {
                    Image(systemName: tab.icon)
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(selectedTab == tab ? Color.white : Color.primary.opacity(0.75))
                        .frame(width: vertical ? 50 : nil)
                        .frame(maxWidth: vertical ? nil : .infinity)
                        .frame(height: 50)
                        .background {
                            if selectedTab == tab {
                                Capsule()
                                    .fill(LinearGradient(
                                        colors: [accent, accent.opacity(0.75)],
                                        startPoint: .top, endPoint: .bottom))
                                    .overlay {
                                        Capsule()
                                            .stroke(.white.opacity(0.45), lineWidth: 1)
                                            .allowsHitTesting(false)
                                    }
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
                                    .allowsHitTesting(false)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.label)
                .accessibilityAddTraits(selectedTab == tab ? [.isSelected] : [])
            }
    }

    private func badgeCount(for tab: AppTab) -> Int {
        switch tab {
        case .downloads: return manager.activeCount
        case .torrent: return torrents.records.filter { $0.state.isActive }.count
        default: return 0
        }
    }
}
