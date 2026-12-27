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

    var id: String {
        switch self {
        case .media: return "media"
        case .bookmarks: return "bookmarks"
        case .history: return "history"
        }
    }
}

struct BrowserView: View {
    @Environment(\.gimmeAccent) private var accent
    @ObservedObject var model: BrowserModel

    @State private var addressText = ""
    @State private var homeQuery = ""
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
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search or enter address", text: $addressText)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.webSearch)
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onSubmit {
                        model.load(addressText: addressText)
                        addressFocused = false
                    }
                if !addressText.isEmpty {
                    Button {
                        addressText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            // ~18pt glyph: expand hit area to 44pt
                            // without growing the capsule.
                            .contentShape(Rectangle().inset(by: -13))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear address")
                }
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44)
            .gimmeGlassCapsule()

            if model.isLoading {
                Button {
                    model.stop()
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 44, height: 44)
                        .gimmeGlassCircle()
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop loading")
            } else if model.currentURL != nil {
                Button {
                    model.reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 44, height: 44)
                        .gimmeGlassCircle()
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reload")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var bottomBar: some View {
        GimmeGlassContainer {
            HStack(spacing: 12) {
                HStack(spacing: 14) {
                    Button {
                        model.goBack()
                    } label: {
                        Image(systemName: "chevron.left")
                            .contentShape(Rectangle().inset(by: -11))
                    }
                    .disabled(!model.canGoBack)
                    .accessibilityLabel("Back")

                    Button {
                        model.goForward()
                    } label: {
                        Image(systemName: "chevron.right")
                            .contentShape(Rectangle().inset(by: -11))
                    }
                    .disabled(!model.canGoForward)
                    .accessibilityLabel("Forward")

                    Button {
                        model.goHome()
                        addressText = ""
                    } label: {
                        Image(systemName: "house")
                            .contentShape(Rectangle().inset(by: -11))
                    }
                    .disabled(model.currentURL == nil)
                    .accessibilityLabel("Home")

                    Button {
                        model.toggleBookmarkForCurrentPage()
                    } label: {
                        Image(systemName: model.isCurrentPageBookmarked ? "star.fill" : "star")
                            .foregroundStyle(model.isCurrentPageBookmarked ? accent : Color.primary)
                            .contentShape(Rectangle().inset(by: -11))
                    }
                    .disabled(model.currentURL == nil)
                    .accessibilityLabel(model.isCurrentPageBookmarked
                                        ? "Remove bookmark" : "Bookmark this page")

                    Menu {
                        Button {
                            sheet = .bookmarks
                        } label: {
                            Label("Bookmarks", systemImage: "star")
                        }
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
                        Image(systemName: "ellipsis.circle")
                            .contentShape(Rectangle().inset(by: -11))
                    }
                    .accessibilityLabel("Bookmarks and history")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .fixedSize(horizontal: true, vertical: false)
                // NOT interactive glass: an interactive glassEffect on
                // the container competes with the buttons inside it
                // for touches (same reason as the tab bar capsule).
                .gimmeGlassCapsule()

                Spacer(minLength: 8)

                Button {
                    scanAndShowMedia()
                } label: {
                    HStack(spacing: 6) {
                        if scanning {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.down.circle.fill")
                        }
                        Text("Download")
                            .fontWeight(.semibold)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .gimmeGlassCapsule(tint: accent, interactive: true)
                    .foregroundStyle(.white)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
                .disabled(model.currentURL == nil || scanning)
                .opacity(model.currentURL == nil ? 0.4 : 1)
            }
        }
        .font(.title3)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var startPage: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 6) {
                    Image("GimmeLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    Text("Gimme")
                        .font(.largeTitle.bold())
                    Text("Browse anything, tap Download, keep the file.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                }
                .padding(.top, 40)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search or enter address", text: $homeQuery)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.webSearch)
                        .submitLabel(.go)
                        .onSubmit {
                            model.load(addressText: homeQuery)
                        }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 3)
                .gimmeGlassCapsule()

                if !model.bookmarks.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Bookmarks")
                            .font(.headline)
                        ForEach(model.bookmarks) { bookmark in
                            Button {
                                if let url = URL(string: bookmark.urlString) {
                                    model.load(url: url)
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "star.fill")
                                        .foregroundStyle(.secondary)
                                        .fixedSize()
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
                                    Spacer(minLength: 0)
                                }
                                .padding(14)
                                .gimmeCard(cornerRadius: 18)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(URL(string: bookmark.urlString) == nil)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 30)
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
