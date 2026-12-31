import SwiftUI
import UIKit
import WebKit

struct WebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private enum BrowserSheet: Identifiable {
    case media([MediaItem])
    case bookmarks
    case history
    case tabs

    var id: String {
        switch self {
        case .media: return "media"
        case .bookmarks: return "bookmarks"
        case .history: return "history"
        case .tabs: return "tabs"
        }
    }
}

struct BrowserView: View {
    @ObservedObject var tabs: BrowserTabs
    var body: some View {
        BrowserTabView(model: tabs.current, tabs: tabs)
            .id(tabs.current.tabID)
    }
}

private struct BrowserTabView: View {
    @Environment(\.gimmeAccent) private var accent
    @ObservedObject var model: BrowserModel
    @ObservedObject var tabs: BrowserTabs

    @State private var addressText = ""
    @State private var sheet: BrowserSheet?
    @State private var scanning = false
    @FocusState private var addressFocused: Bool
    @State private var findText = ""
    @State private var showFind = false
    @AppStorage("gimmeSearchEngine") private var searchEngine = "google"

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                addressBar
                if showFind {
                    HStack(spacing: 8) {
                        TextField("Find in page", text: $findText)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .submitLabel(.search)
                            .onSubmit { model.findInPage(findText) }
                        Button("Find") { model.findInPage(findText) }
                        Button { showFind = false } label: { Image(systemName: "xmark") }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                }
                if model.isLoading {
                    ProgressView(value: model.progress)
                        .progressViewStyle(.linear)
                        .tint(accent)
                        .padding(.horizontal, 16)
                }
                ZStack {
                    WebViewRepresentable(webView: model.webView)
                    if model.currentURL == nil {
                        startPage
                    }
                }
                bottomBar
            }
            .navigationTitle(model.pageTitle.isEmpty ? "Gimme" : model.pageTitle)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $sheet) { sheet in
                switch sheet {
                case .media(let items):
                    MediaPickerSheet(items: items, currentURL: model.currentURL) { item in
                        if let url = item.url {
                            model.requestDownload(url: url)
                        }
                    }
                case .bookmarks:
                    BookmarksSheet(model: model)
                case .history:
                    HistorySheet(model: model)
                case .tabs:
                    TabsSheet(tabs: tabs)
                }
            }
            .alert("Gimme", isPresented: Binding(
                get: { model.alertMessage != nil },
                set: { if !$0 { model.alertMessage = nil } }
            )) {
                Button("OK", role: .cancel) { model.alertMessage = nil }
            } message: {
                Text(model.alertMessage ?? "")
            }
            .onAppear {
                if addressText.isEmpty {
                    addressText = model.currentURL?.absoluteString ?? ""
                }
            }
            .onChange(of: model.currentURL) { _, newValue in
                if !addressFocused {
                    addressText = newValue?.absoluteString ?? ""
                }
            }
        }
    }

    private var addressBar: some View {
        HStack(spacing: 10) {
            Image(systemName: model.currentURL?.scheme == "https" ? "lock.fill" : "magnifyingglass")
                .font(.footnote)
                .foregroundStyle(accent)
            TextField("Search or enter address", text: $addressText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.webSearch)
                .submitLabel(.go)
                .focused($addressFocused)
                .onSubmit {
                    model.load(addressText: addressText)
                    addressFocused = false
                }
            if addressFocused && !addressText.isEmpty {
                Button { addressText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Clear address")
            } else if model.currentURL != nil {
                Button { model.isLoading ? model.stop() : model.reload() } label: {
                    Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                        .contentTransition(.symbolEffect(.replace))
                }
                .accessibilityLabel(model.isLoading ? "Stop loading" : "Reload")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
        .background(Color.primary.opacity(0.08), in: Capsule())
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private var bottomBar: some View {
        HStack {
            barButton("chevron.left", "Back", enabled: model.canGoBack) { model.goBack() }
            barButton("chevron.right", "Forward", enabled: model.canGoForward) { model.goForward() }
            Spacer()
            Button { scanAndShowMedia() } label: {
                Group {
                    if scanning {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "arrow.down").font(.title2.weight(.bold))
                    }
                }
                .foregroundStyle(.white)
                .frame(width: 58, height: 58)
                .background(accent, in: Circle())
            }
            .buttonStyle(PressStyle())
            .disabled(model.currentURL == nil || scanning)
            .opacity(model.currentURL == nil ? 0.4 : 1)
            .accessibilityLabel("Download from this page")
            Spacer()
            Button { sheet = .tabs } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "square.on.square").font(.title3)
                        .frame(width: 44, height: 44)
                    Text("\(tabs.tabs.count)")
                        .font(.caption2.weight(.bold)).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(accent, in: Capsule())
                }
            }
            .accessibilityLabel("Tabs, \(tabs.tabs.count) open")
            barButton("bookmark", "Bookmarks", enabled: true) { sheet = .bookmarks }
            moreMenu
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func barButton(_ icon: String, _ label: String, enabled: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.title3).frame(width: 44, height: 44)
        }
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    private var moreMenu: some View {
                    Menu {
                        if model.currentURL != nil {
                            Button(model.isCurrentPageBookmarked ? "Remove bookmark" : "Add bookmark",
                                   systemImage: model.isCurrentPageBookmarked ? "star.fill" : "star") {
                                model.toggleBookmarkForCurrentPage()
                            }
                            Button("Start page", systemImage: "house") {
                                model.goHome()
                                addressText = ""
                            }
                        }
                        Button { tabs.newTab() } label: {
                            Label("New Tab", systemImage: "plus.square.on.square")
                        }
                        Button { tabs.close(model) } label: {
                            Label("Close Tab", systemImage: "xmark.square")
                        }
                        Divider()
                        Button {
                            sheet = .history
                        } label: {
                            Label("History", systemImage: "clock")
                        }
                        Divider()
                        Button { model.reload() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                        Button { showFind.toggle() } label: { Label("Find in Page", systemImage: "magnifyingglass") }
                        Button { model.toggleDesktopMode() } label: {
                            Label(model.desktopMode ? "Mobile Site" : "Desktop Site", systemImage: "desktopcomputer")
                        }
                        Button { model.zoom(by: 0.25) } label: { Label("Zoom In", systemImage: "plus.magnifyingglass") }
                        Button { model.zoom(by: -0.25) } label: { Label("Zoom Out", systemImage: "minus.magnifyingglass") }
                        if let url = model.currentURL {
                            ShareLink(item: url) { Label("Share Page", systemImage: "square.and.arrow.up") }
                            Button { UIPasteboard.general.url = url } label: { Label("Copy Link", systemImage: "link") }
                        }
                        Divider()
                        Picker("Search Engine", selection: $searchEngine) {
                            Text("Google").tag("google")
                            Text("DuckDuckGo").tag("duckduckgo")
                            Text("Bing").tag("bing")
                        }
                    } label: {
                        Image(systemName: "ellipsis").font(.title3).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("More")
    }

    private var startPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("Where to?")
                    .font(.system(size: 34, weight: .bold))
                    .padding(.top, 30)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 18) {
                    ForEach(model.bookmarks) { bookmark in
                        Button {
                            if let url = URL(string: bookmark.urlString) { model.load(url: url) }
                        } label: {
                            VStack(spacing: 8) {
                                Text(String(bookmark.title.prefix(1)).uppercased())
                                    .font(.title2.weight(.bold))
                                    .foregroundStyle(accent)
                                    .frame(width: 60, height: 60)
                                    .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 18))
                                Text(bookmark.title).font(.caption).lineLimit(1)
                            }
                        }
                        .buttonStyle(PressStyle())
                        .foregroundStyle(.primary)
                    }
                }
                Text(model.bookmarks.isEmpty
                     ? "Type an address above. Pages you bookmark show up here."
                     : "Open a page, then tap the purple button to save what's on it.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 22)
        }
        .background(GimmeBackground())
    }

    private func scanAndShowMedia() {
        scanning = true
        model.scanPageForMedia { items in
            scanning = false
            sheet = .media(items)
        }
    }
}

// MARK: - Sheets

private struct MediaPickerSheet: View {
    @Environment(\.gimmeAccent) private var accent
    let items: [MediaItem]
    let currentURL: URL?
    let onPick: (MediaItem) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let currentURL {
                    Section {
                        Button {
                            dismiss()
                            onPick(MediaItem(
                                urlString: currentURL.absoluteString,
                                label: "This page",
                                kind: "page"
                            ))
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Download this page link")
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                    Text(currentURL.absoluteString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            } icon: {
                                Image(systemName: "link")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section(items.isEmpty ? "Found on this page" : "Found on this page (\(items.count))") {
                    if items.isEmpty {
                        Text("No direct media or file links found. Some sites hide their files or stream them in a way that can't be grabbed — you can still download the page link above.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(items) { item in
                            Button {
                                dismiss()
                                onPick(item)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: icon(for: item))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.label)
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                            .truncationMode(.middle)
                                        Text("\(item.fileExtension) · \(item.host)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer(minLength: 8)
                                    Image(systemName: "arrow.down.circle.fill")
                                        .foregroundStyle(accent)
                                        .fixedSize()
                                        .layoutPriority(1)
                                }
                            }
                            // url == nil would dismiss and silently
                            // do nothing in the parent's onPick.
                            .disabled(item.url == nil)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(GimmeBackground())
            .navigationTitle("Download")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func icon(for item: MediaItem) -> String {
        if item.isBlobOrData { return "lock" }
        switch item.kind {
        case "video": return "film"
        case "audio": return "music.note"
        default: return FileKind.of(filename: item.url?.lastPathComponent ?? "").systemImage
        }
    }
}

private struct BookmarksSheet: View {
    @ObservedObject var model: BrowserModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.bookmarks.isEmpty {
                    Text("No bookmarks yet. Tap the star while browsing to save a page.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.bookmarks) { bookmark in
                    Button {
                        if let url = URL(string: bookmark.urlString) {
                            model.load(url: url)
                        }
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(bookmark.title)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text(bookmark.urlString)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .disabled(URL(string: bookmark.urlString) == nil)
                }
                .onDelete { offsets in
                    model.deleteBookmarks(at: offsets)
                }
            }
            .scrollContentBackground(.hidden)
            .background(GimmeBackground())
            .navigationTitle("Bookmarks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    EditButton()
                        .disabled(model.bookmarks.isEmpty)
                }
            }
        }
    }
}

private struct HistorySheet: View {
    @ObservedObject var model: BrowserModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.history.isEmpty {
                    Text("No history yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.history) { entry in
                    Button {
                        if let url = URL(string: entry.urlString) {
                            model.load(url: url)
                        }
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text(entry.urlString)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .disabled(URL(string: entry.urlString) == nil)
                }
            }
            .scrollContentBackground(.hidden)
            .background(GimmeBackground())
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Clear", role: .destructive) {
                        model.clearHistory()
                    }
                    .disabled(model.history.isEmpty)
                }
            }
        }
    }
}
