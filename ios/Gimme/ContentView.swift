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


/// Obvious screen-open animation: fade + slide up + slight scale, spring.
/// Replays every time the screen is opened (fresh identity per tab).
struct ScreenEntrance: ViewModifier {
    var delay: Double = 0
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 36)
            .scaleEffect(shown ? 1 : 0.96)
            .onAppear {
                shown = false
                withAnimation(reduceMotion ? .easeOut(duration: 0.15)
                              : .spring(response: 0.5, dampingFraction: 0.78).delay(delay)) {
                    shown = true
                }
            }
    }
}
extension View {
    func screenEntrance(delay: Double = 0) -> some View { modifier(ScreenEntrance(delay: delay)) }
}

struct ContentView: View {
    // Deliberately NOT @EnvironmentObject: subscribing here re-evaluated
    // the entire tab hierarchy (and tab bar) on every download-progress
    // publish, which read as app-wide lag and a resume freeze when the
    // backlog landed. Handlers use the singletons; only the tab bar's
    // badges observe them (see GimmeTabBar).
    private var manager: DownloadManager { DownloadManager.shared }
    private var torrents: TorrentManager { TorrentManager.shared }
    @StateObject private var browserTabs = BrowserTabs()
    @State private var selectedTab: AppTab = .downloads
    @State private var showAllDownloads = false
    @AppStorage("gimmeDidSetup") private var didSetup = false
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("gimmeClipboardWatcher") private var clipboardWatcher = true
    @State private var clipboardLink: String?
    @State private var browserFile: (url: URL, headers: [String: String], name: String?)?
    @StateObject private var social = SocialCoordinator()
    @StateObject private var store = StoreManager()
    @State private var pendingDuplicate: (url: URL, headers: [String: String], name: String)?
    @State private var showSplash = true
    @State private var splashScale: CGFloat = 0.7
    @State private var splashOpacity = 0.0
    @Environment(\.gimmeAccent) private var accent

    var body: some View {
        ZStack {
            GimmeBackground()
            Group {
                if selectedTab == .downloads && !showAllDownloads {
                    HomeView(
                        onOpenTab: { selectedTab = $0 },
                        onShowAll: { showAllDownloads = true },
                        onSubmit: handleInput)
                        .environmentObject(manager)
                        .screenEntrance()
                        .id("home")
                } else {
                    VStack(spacing: 0) {
                        HStack {
                            Button {
                                showAllDownloads = false
                                selectedTab = .downloads
                            } label: {
                                Label("Home", systemImage: "chevron.left").font(.headline)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        tabContent
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            if showSplash && didSetup {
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
                        Text("Catch it. Keep it.").font(.subheadline)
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
        .overlay {
            if !didSetup {
                SetupView { didSetup = true; showSplash = false }
                    .environmentObject(manager)
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.65, dampingFraction: 0.72)) {
                splashScale = 1.0; splashOpacity = 1.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.15) {
                withAnimation(.easeOut(duration: 0.45)) { showSplash = false }
            }
            UIApplication.shared.isIdleTimerDisabled = UserDefaults.standard.bool(forKey: "gimmeKeepScreenOn")
            social.onPick = { option, result in
                startSocialDownload(option, from: result)
            }
            browserTabs.downloadHandler = { url, headers, name in
                if SocialExtractor.isSocialPage(url) {
                    social.handle(url)
                } else {
                    browserFile = (url, headers, name)
                }
            }
            browserTabs.completedDownloadHandler = { fileURL, filename in
                manager.registerCompletedFile(at: fileURL, filename: filename)
                selectedTab = .downloads
            }
            browserTabs.magnetHandler = { magnet in
                if torrents.addMagnet(magnet) {
                    selectedTab = .torrent
                }
            }
        }
        .alert("Direct link", isPresented: Binding(
            get: { browserFile != nil },
            set: { if !$0 { browserFile = nil } })) {
            Button("Download") {
                guard let file = browserFile else { return }
                if let duplicate = manager.findDuplicate(url: file.url) {
                    // Let this alert close before asking about the duplicate.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        pendingDuplicate = (file.url, file.headers, duplicate.filename)
                    }
                } else if manager.addDownload(url: file.url, headers: file.headers,
                                              suggestedName: file.name) {
                    selectedTab = .downloads
                }
            }
            Button("Copy link") { UIPasteboard.general.string = browserFile?.url.absoluteString }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(browserFile?.url.absoluteString ?? "")
        }
        .onOpenURL { url in
            handleIncoming(url)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // Defer well past the resume frame: reading the
                // pasteboard can stall (and pops the system paste
                // banner). Resume must paint first; nothing else runs.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    guard didSetup, UIApplication.shared.applicationState == .active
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
                        browserTabs.current.load(url: url)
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


    @ViewBuilder private var tabContent: some View {
        Group {
            switch selectedTab {
            case .browser: BrowserView(tabs: browserTabs)
            case .downloads: DownloadsView().screenEntrance().id("downloads")
            case .library: LibraryView().screenEntrance().id("library")
            case .store: StoreView(store: store) { selectedTab = .downloads }
            case .torrent: TorrentView().screenEntrance().id("torrent")
            case .settings: SettingsView(browserTabs: browserTabs)
            }
        }
        .frame(maxWidth: selectedTab == .browser ? .infinity : 1100,
               maxHeight: .infinity)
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

    /// Text from the add sheet: one link, a magnet, or a command/list.
    private func handleInput(_ text: String) {
        let lower = text.lowercased()
        if lower.hasPrefix("magnet:") {
            downloadClipboardLink(text)
            return
        }
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "'\""))
        let links = text.components(separatedBy: separators).filter {
            $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://")
        }
        if links.count > 1 {
            for link in links {
                if let url = URL(string: link) {
                    _ = manager.addDownload(url: url, allowDuplicate: true)
                }
            }
        } else if let link = links.first {
            downloadClipboardLink(link)
        } else if !text.contains(" "), text.contains("."), URL(string: "https://" + text)?.host != nil {
            downloadClipboardLink("https://" + text)
        } else {
            social.errorMessage = "No link found in that."
        }
    }

    /// gimme://download?url=<percent-encoded direct link>
    /// gimme://torrent?magnet=<percent-encoded magnet link>
    private func handleIncoming(_ url: URL) {
        guard url.scheme?.lowercased() == "gimme",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return
        }
        if url.host == "clipboard" {
            if let raw = UIPasteboard.general.string { handleInput(raw) }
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
