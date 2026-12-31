import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Each theme picks one of these home screen arrangements.
private enum HomeLayout {
    case list, grid, console, editorial, minimal, tiles

    init(_ appearance: GimmeAppearance) {
        switch appearance {
        case .dark, .purple, .void, .obsidian: self = .list
        case .lavenderHaze, .tidal: self = .grid
        case .terminal, .mono, .signal: self = .console
        case .paper, .light: self = .editorial
        case .minimalist: self = .minimal
        case .graphite, .blueprint: self = .tiles
        }
    }

    var fontDesign: Font.Design {
        switch self {
        case .console: return .monospaced
        case .editorial: return .serif
        case .grid: return .rounded
        default: return .default
        }
    }
}

/// Clean home screen: active downloads, saved files, one add button.
struct HomeView: View {
    let onOpenTab: (AppTab) -> Void
    let onShowAll: () -> Void
    let onSubmit: (String) -> Void

    @Environment(\.gimmeAccent) private var accent
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.gimmeAppearance) private var appearance
    private var layout: HomeLayout { HomeLayout(appearance) }

    @State private var linkRecord: DownloadRecord?
    @State private var linkText = ""
    @State private var showingAdd = false
    @State private var pendingInput: String?
    @State private var pendingTab: AppTab?
    @State private var previewRecord: DownloadRecord?
    @State private var playerRecord: DownloadRecord?
    @State private var shareItem: ShareItem?
    @State private var message: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var rowTransition: AnyTransition {
        .asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                    removal: .scale(scale: 0.9).combined(with: .opacity))
    }

    private var active: [DownloadRecord] {
        manager.records.filter { $0.state != .completed }.sorted { $0.createdAt > $1.createdAt }
    }
    private var saved: [DownloadRecord] {
        manager.records.filter { $0.state == .completed && $0.isLocked != true }
            .sorted { ($0.completedAt ?? $0.createdAt) > ($1.completedAt ?? $1.createdAt) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            GeometryReader { space in
                // Wide screens (unfolded iPhone Duo, iPad): two columns.
                if space.size.width > 600 && !manager.records.isEmpty {
                    HStack(alignment: .top, spacing: 0) {
                        column { nowList }
                        column { savedList }
                    }
                } else {
                    column {
                        nowList
                        savedList
                        if manager.records.isEmpty { emptyState }
                    }
                }
            }
            Button { showingAdd = true } label: { addLabel }
            .buttonStyle(PressStyle())
            .accessibilityLabel("Add download")
            .padding(.vertical, 10)
        }
        .fontDesign(layout.fontDesign)
        .background(GimmeBackground())
        .sheet(isPresented: $showingAdd, onDismiss: runPending) {
            AddSheet(
                onSubmit: { pendingInput = $0; showingAdd = false },
                onBrowse: { pendingTab = .browser; showingAdd = false },
                onTorrents: { pendingTab = .torrent; showingAdd = false })
                .presentationDetents([.height(220)])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $previewRecord) { record in
            if let url = manager.fileURL(for: record) {
                QuickLookPreview(url: url).ignoresSafeArea()
            }
        }
        .sheet(item: $playerRecord) { record in
            if let url = manager.fileURL(for: record) {
                PlayerSheet(url: url, title: record.filename)
            }
        }
        .sheet(item: $shareItem) { ShareSheet(url: $0.url) }
        .updateLinkAlert($linkRecord, text: $linkText, manager: manager)
        .alert("Gimme", isPresented: Binding(
            get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    private func column<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) { content() }
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
                .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.85),
                           value: active.map(\.id) + saved.map(\.id))
        }
    }

    @ViewBuilder private var nowList: some View {
        if !active.isEmpty {
            heading("NOW")
            ForEach(active) { activeRow($0).transition(rowTransition) }
        }
    }

    @ViewBuilder private var savedList: some View {
        if !saved.isEmpty {
            heading("SAVED")
            switch layout {
            case .grid, .tiles:
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12),
                                         count: layout == .grid ? 2 : 3), spacing: 12) {
                    ForEach(saved) { savedRow($0).transition(rowTransition) }
                }
            default:
                ForEach(saved) { savedRow($0).transition(rowTransition) }
            }
        }
    }

    /// Shown before the first download: shortcuts instead of blank space.
    private var emptyState: some View {
        VStack(spacing: 14) {
            Image("GimmeLogo").resizable().scaledToFit()
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 22))
                .padding(.top, 8)
            Text("Ready when you are").font(.title2.weight(.bold))
            Text("Copy a link, then pick how to start.")
                .font(.subheadline).foregroundStyle(.secondary)
                .padding(.bottom, 8)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible())], spacing: 12) {
                shortcut("doc.on.clipboard", "Paste link", "Download what you copied") {
                    let copied = copiedWebLink()
                    if copied.isEmpty { message = "Copy a link first, then tap again." }
                    else { onSubmit(copied) }
                }
                shortcut("safari", "Browse", "Find files on the web") { onOpenTab(.browser) }
                shortcut("globe", "Torrents", "Open a magnet or file") { onOpenTab(.torrent) }
                shortcut("square.stack.fill", "Library", "See your files") { onOpenTab(.library) }
            }
            Label("\(Format.gigabytes(manager.freeSpace())) free on this iPhone", systemImage: "internaldrive")
                .font(.footnote).foregroundStyle(.secondary)
                .padding(.top, 10)
        }
        .frame(maxWidth: 500)
        .frame(maxWidth: .infinity)
    }

    private func shortcut(_ icon: String, _ title: String, _ detail: String,
                          _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: icon).font(.title2).foregroundStyle(accent)
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(PressStyle())
        .foregroundStyle(.primary)
    }

    /// Runs after the add sheet is gone, so later dialogs can present.
    private func runPending() {
        if let input = pendingInput { onSubmit(input) }
        if let tab = pendingTab { onOpenTab(tab) }
        pendingInput = nil
        pendingTab = nil
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(layout == .console ? "gimme_" : "Gimme")
                .font(.system(size: layout == .editorial ? 42 : (layout == .minimal ? 22 : 32),
                              weight: layout == .minimal ? .medium : .bold))
            Spacer()
            Menu {
                Button("All downloads", systemImage: "arrow.down.circle") { onShowAll() }
                ForEach([AppTab.library, .store, .torrent], id: \.self) { tab in
                    Button(tab.label, systemImage: tab.icon) { onOpenTab(tab) }
                }
            } label: {
                circleIcon("ellipsis")
            }
            .accessibilityLabel("More")
            Button { onOpenTab(.settings) } label: { circleIcon("gearshape.fill") }
                .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 22)
        .padding(.top, 8)
    }

    private func circleIcon(_ name: String) -> some View {
        Image(systemName: name)
            .contentTransition(.symbolEffect(.replace))
            .foregroundStyle(accent)
            .frame(width: 42, height: 42)
            .background(accent.opacity(0.14), in: Circle())
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.caption.weight(.bold)).tracking(2).foregroundStyle(.secondary)
    }

    @ViewBuilder private var addLabel: some View {
        switch layout {
        case .editorial, .console:
            Text(layout == .console ? "[ + add ]" : "Add a download")
                .font(.headline)
                .foregroundStyle(layout == .console ? accent : Color.white)
                .frame(maxWidth: 420, minHeight: 52)
                .background(layout == .console ? accent.opacity(0.12) : accent,
                            in: RoundedRectangle(cornerRadius: layout == .console ? 6 : 26))
                .padding(.horizontal, 22)
        default:
            Image(systemName: "plus")
                .font(.system(size: 28, weight: layout == .minimal ? .light : .medium))
                .foregroundStyle(layout == .minimal ? accent : Color.white)
                .frame(width: 64, height: 64)
                .background(layout == .minimal ? Color.clear : accent,
                            in: RoundedRectangle(cornerRadius: layout == .tiles ? 16 : 32))
        }
    }

    private func activeRow(_ record: DownloadRecord) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(record.filename).font(.subheadline.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle)
                GimmeThemedProgress(value: record.progress ?? 0)
                    .animation(.easeOut(duration: 0.3), value: record.progress)
                Text(status(record)).font(.caption).foregroundStyle(.secondary)
            }
            Button { toggle(record) } label: { circleIcon(toggleIcon(record.state)) }
                .accessibilityLabel(record.isActive ? "Pause" : "Resume")
        }
        .padding(layout == .grid || layout == .tiles ? 14 : 0)
        .background(layout == .grid || layout == .tiles ? Color.primary.opacity(0.06) : Color.clear,
                    in: RoundedRectangle(cornerRadius: layout == .grid ? 22 : 10))
        .contextMenu {
            OrderAndLinkMenu(record: record) {
                linkText = copiedWebLink()
                linkRecord = record
            }
            Button("Delete", systemImage: "trash", role: .destructive) { manager.delete(record) }
        }
    }

    private func status(_ record: DownloadRecord) -> String {
        guard record.state == .downloading else {
            if let other = manager.waitingOn(record) { return "Starts after \(other.filename)" }
            return record.errorMessage ?? record.state.label
        }
        let speed = Format.speed(manager.speeds[record.id] ?? 0)
        let done = Format.bytes(record.bytesDownloaded)
        return speed.isEmpty ? done : "\(speed) · \(done)"
    }

    private func toggleIcon(_ state: DownloadState) -> String {
        switch state {
        case .downloading, .queued: return "pause.fill"
        case .failed: return "arrow.clockwise"
        default: return "play.fill"
        }
    }

    private func toggle(_ record: DownloadRecord) {
        switch record.state {
        case .downloading, .queued: manager.pause(record)
        case .paused: manager.resume(record)
        case .failed: manager.retry(record)
        case .scheduled: manager.startNow(record)
        case .completed: break
        }
    }

    private func savedRow(_ record: DownloadRecord) -> some View {
        Button { open(record) } label: {
            savedLabel(record).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let url = manager.fileURL(for: record) {
                Button("Share", systemImage: "square.and.arrow.up") {
                    manager.beginAccessForFile()
                    shareItem = ShareItem(url: url)
                }
            }
            Button("Delete", systemImage: "trash", role: .destructive) { manager.delete(record) }
        }
    }

    @ViewBuilder private func savedLabel(_ record: DownloadRecord) -> some View {
        let name = Text(record.filename)
        let size = Text(Format.bytes(max(record.totalBytes, record.bytesDownloaded)))
            .font(.caption).foregroundStyle(.secondary)
        let icon = Image(systemName: FileKind.of(filename: record.filename).systemImage)
            .foregroundStyle(accent)
        switch layout {
        case .list:
            HStack(spacing: 14) {
                icon.frame(width: 44, height: 44)
                    .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 3) {
                    name.font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    size
                }
                Spacer()
            }
        case .grid:
            VStack(spacing: 10) {
                icon.font(.system(size: 34)).frame(maxWidth: .infinity, minHeight: 90)
                    .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 18))
                name.font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                size
            }
            .padding(10)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 24))
        case .tiles:
            VStack(alignment: .leading, spacing: 8) {
                icon.font(.title2)
                Spacer(minLength: 0)
                name.font(.caption2.weight(.semibold)).lineLimit(2)
                size
            }
            .frame(maxWidth: .infinity, minHeight: 100, alignment: .leading)
            .padding(10)
            .overlay(RoundedRectangle(cornerRadius: 8)
                .stroke(accent.opacity(0.45),
                        style: StrokeStyle(lineWidth: 1, dash: appearance == .blueprint ? [4, 3] : [])))
        case .console:
            HStack(spacing: 8) {
                Text(">").foregroundStyle(accent)
                name.font(.footnote).lineLimit(1).truncationMode(.middle)
                Spacer()
                size
            }
        case .editorial:
            VStack(alignment: .leading, spacing: 4) {
                name.font(.title3.weight(.semibold)).lineLimit(2)
                size
                Divider().padding(.top, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .minimal:
            name.font(.body).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
        }
    }

    private func open(_ record: DownloadRecord) {
        guard manager.fileURL(for: record) != nil else {
            message = "That file is missing from storage."
            return
        }
        manager.beginAccessForFile()
        if record.extractedPath != nil {
            message = "Extracted folder: open it in the Files app."
            return
        }
        switch FileKind.of(filename: record.filename) {
        case .video, .audio: playerRecord = record
        case .image, .other: previewRecord = record
        }
    }
}

/// Paste field plus icon-only shortcuts.
private struct AddSheet: View {
    let onSubmit: (String) -> Void
    let onBrowse: () -> Void
    let onTorrents: () -> Void

    @Environment(\.gimmeAccent) private var accent
    @State private var text = ""
    @State private var importing = false
    @State private var hint: String?
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                TextField("Paste a link", text: $text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .submitLabel(.go)
                    .onSubmit { submit(text) }
                Button { text = UIPasteboard.general.string ?? text } label: {
                    Image(systemName: "doc.on.clipboard")
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 46)
                        .background(accent, in: RoundedRectangle(cornerRadius: 13))
                }
                .accessibilityLabel("Paste")
            }
            .padding(.leading, 16)
            .padding(6)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))

            HStack {
                icon(delay: 0.00, "link", "Paste and download") { fromClipboard() }
                Spacer()
                icon(delay: 0.05, "safari", "Browser", onBrowse)
                Spacer()
                icon(delay: 0.10, "doc.text", "Import a list") { importing = true }
                Spacer()
                icon(delay: 0.15, "globe", "Torrents", onTorrents)
            }
            if let hint {
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(22)
        .onAppear { shown = true }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText]) { result in
            guard let url = try? result.get() else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            submit((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        }
    }

    private func fromClipboard() {
        let copied = UIPasteboard.general.string ?? ""
        if copied.isEmpty { hint = "Copy a link first, then tap again." } else { submit(copied) }
    }

    private func submit(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { focused = true } else { onSubmit(trimmed) }
    }

    private func icon(delay: Double, _ name: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 20))
                .foregroundStyle(accent)
                .frame(width: 54, height: 54)
                .background(accent.opacity(0.14), in: Circle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(label)
        .scaleEffect(shown ? 1 : 0.5)
        .opacity(shown ? 1 : 0)
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.7).delay(delay), value: shown)
    }
}

/// Buttons shrink slightly while held.
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
    }
}
