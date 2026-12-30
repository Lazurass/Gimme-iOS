import SwiftUI
import AVKit
import UIKit

private enum DownloadSort: String, CaseIterable {
    case newest = "Newest"
    case name = "Name"
    case size = "Size"
}

private enum TransferFilter: String, CaseIterable {
    case all = "All"
    case active = "Active"
    case completed = "Completed"
    case paused = "Paused"
    case failed = "Failed"

    func matches(_ record: DownloadRecord) -> Bool {
        switch self {
        case .all: return true
        case .active: return record.isActive || record.state == .scheduled
        case .completed: return record.state == .completed
        case .paused: return record.state == .paused
        case .failed: return record.state == .failed
        }
    }
}

struct DownloadsView: View {
    @Environment(\.gimmeAccent) private var accent
    @AppStorage("gimmeAppearanceV2") private var appearanceRaw = "void"
    @EnvironmentObject private var manager: DownloadManager
    @EnvironmentObject private var torrents: TorrentManager
    @EnvironmentObject private var social: SocialCoordinator
    @AppStorage("gimmeThreads") private var threads = 4

    @State private var urlText = ""
    @State private var searchText = ""
    @State private var sort: DownloadSort = .newest
    @State private var filter: TransferFilter = .all
    @State private var selection: Set<UUID> = []
    @State private var shareItem: ShareItem?
    @State private var previewRecord: DownloadRecord?
    @State private var playerRecord: DownloadRecord?
    @State private var renamingRecord: DownloadRecord?
    @State private var renameText = ""
    @State private var inputError: String?
    @State private var infoMessage: String?
    @State private var extractRecord: DownloadRecord?
    @State private var checksumRecord: DownloadRecord?
    @State private var audioRecord: DownloadRecord?
    @State private var pdfRecord: DownloadRecord?
    @State private var splitRecord: DownloadRecord?
    @State private var pendingDuplicate: (url: URL, name: String)?
    @Environment(\.editMode) private var editMode

    private var isEditing: Bool { editMode?.wrappedValue.isEditing == true }

    private var visibleRecords: [DownloadRecord] {
        var list = manager.records.filter { filter.matches($0) }
        if !searchText.isEmpty {
            list = list.filter {
                $0.filename.localizedCaseInsensitiveContains(searchText)
                    || $0.urlString.localizedCaseInsensitiveContains(searchText)
            }
        }
        switch sort {
        case .newest:
            list.sort { $0.createdAt > $1.createdAt }
        case .name:
            list.sort { $0.filename.localizedCaseInsensitiveCompare($1.filename) == .orderedAscending }
        case .size:
            list.sort { max($0.totalBytes, $0.bytesDownloaded) > max($1.totalBytes, $1.bytesDownloaded) }
        }
        return list
    }

    var body: some View {
        // Computed once per render: these used to re-filter/re-sort the
        // whole record list several times per body evaluation.
        let visible = visibleRecords
        let stats = computeStats()
        let counts = filterCounts
        return NavigationStack {
            List(selection: $selection) {
                if appearanceRaw == "minimalist" { headerRow(minimalistHero) }
                headerRow(pasteBar)
                if appearanceRaw == "minimalist" { headerRow(worksWith) }
                else if ["void","lavenderHaze","obsidian","dark","purple"].contains(appearanceRaw) { headerRow(ringHeader(stats)) }
                else if ["paper","tidal"].contains(appearanceRaw) { headerRow(Text("Your downloads, calmly.").font(.title2.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading)) }
                else if ["graphite","signal"].contains(appearanceRaw) { headerRow(compactStatsRow(stats)) }
                headerRow(EmptyView())
                if appearanceRaw != "minimalist" && !["graphite","signal"].contains(appearanceRaw) { headerRow(compactStatsRow(stats)) }
                headerRow(transfersHeader)
                headerRow(filterChips(counts))

                if visible.isEmpty {
                    headerRow(emptyCard)
                }
                ForEach(visible) { record in
                    downloadRow(record)
                }

                headerRow(footerLine)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .contentMargins(.bottom, GimmeLayout.tabBarClearance, for: .scrollContent)
            .searchable(text: $searchText, prompt: "Search downloads")
            .background(GimmeBackground())
            // Edit-mode Delete lives in a safe-area inset, NOT a
            // .bottomBar toolbar: the toolbar renders at the very
            // bottom of the screen, underneath the floating tab bar.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isEditing {
                    Button(role: .destructive) {
                        for record in manager.records where selection.contains(record.id) {
                            manager.delete(record)
                        }
                        selection = []
                        editMode?.wrappedValue = .inactive
                    } label: {
                        Text(selection.isEmpty ? "Delete" : "Delete (\(selection.count))")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .gimmeCardCapsule(tint: .red)
                            .foregroundStyle(.white)
                            .contentShape(Capsule())
                            .opacity(selection.isEmpty ? 0.45 : 1)
                    }
                    .buttonStyle(.plain)
                    .disabled(selection.isEmpty)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }
            }
            .navigationTitle(appearanceRaw == "minimalist" ? "" : "Downloads")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                        .disabled(manager.records.isEmpty && !isEditing)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Sort", selection: $sort) {
                            ForEach(DownloadSort.allCases, id: \.self) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        Divider()
                        Button {
                            selection = Set(manager.records.filter { $0.state == .completed }.map { $0.id })
                            editMode?.wrappedValue = .active
                        } label: {
                            Label("Select All Completed", systemImage: "checkmark.circle")
                        }
                        .disabled(!manager.records.contains { $0.state == .completed })
                        Button(role: .destructive) {
                            manager.clearCompleted()
                        } label: {
                            Label("Clear Completed", systemImage: "trash")
                        }
                        .disabled(!manager.records.contains { $0.state == .completed })
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Sort and more options")
                }
            }
            .sheet(item: $shareItem) { item in
                ShareSheet(url: item.url)
            }
            .sheet(item: $previewRecord) { record in
                if let url = manager.fileURL(for: record) {
                    QuickLookPreview(url: url)
                        .ignoresSafeArea()
                }
            }
            .sheet(item: $playerRecord) { record in
                if let url = manager.fileURL(for: record) {
                    PlayerSheet(url: url, title: record.filename)
                }
            }
            .sheet(item: $extractRecord) { record in
                if let url = manager.fileURL(for: record) {
                    ExtractSheet(url: url)
                }
            }
            .sheet(item: $checksumRecord) { record in
                if let url = manager.fileURL(for: record) {
                    ChecksumSheet(url: url, filename: record.filename) { hash in
                        manager.setSHA256(hash, for: record.id)
                    }
                }
            }
            .sheet(item: $audioRecord) { record in
                if let url = manager.fileURL(for: record) {
                    AudioExtractSheet(url: url, filename: record.filename)
                }
            }
            .sheet(item: $pdfRecord) { record in
                if let url = manager.fileURL(for: record) {
                    PDFToolsSheet(url: url, filename: record.filename)
                }
            }
            .sheet(item: $splitRecord) { record in
                if let url = manager.fileURL(for: record) {
                    VideoSplitSheet(initialURL: url,
                                    initialFilename: record.filename)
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
                    if let pending = pendingDuplicate {
                        _ = manager.addDownload(url: pending.url, allowDuplicate: true)
                        urlText = ""
                    }
                    pendingDuplicate = nil
                }
                Button("Cancel", role: .cancel) { pendingDuplicate = nil }
            } message: {
                Text("\(pendingDuplicate?.name ?? "This file") is already in your downloads.")
            }
            .alert("Rename", isPresented: Binding(
                get: { renamingRecord != nil },
                set: { if !$0 { renamingRecord = nil } }
            )) {
                TextField("Filename", text: $renameText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) { renamingRecord = nil }
                Button("Rename") {
                    if let record = renamingRecord {
                        _ = manager.rename(record, to: renameText)
                    }
                    renamingRecord = nil
                }
                .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || renameText == renamingRecord?.filename)
            } message: {
                Text("Keep the file extension so other apps can open it.")
            }
            .alert("Gimme", isPresented: Binding(
                get: { inputError != nil },
                set: { if !$0 { inputError = nil } }
            )) {
                Button("OK", role: .cancel) { inputError = nil }
            } message: {
                Text(inputError ?? "")
            }
            .alert("Gimme", isPresented: Binding(
                get: { infoMessage != nil },
                set: { if !$0 { infoMessage = nil } }
            )) {
                Button("OK", role: .cancel) { infoMessage = nil }
            } message: {
                Text(infoMessage ?? "")
            }
        }
    }

    /// One transfer row + its swipe/context actions, extracted from
    /// `body` to keep the List expression type-checkable.
    private func downloadRow(_ record: DownloadRecord) -> some View {
        DownloadRow(
            record: record,
            speed: manager.speeds[record.id] ?? 0,
            accent: accent,
            isEditing: isEditing,
            onOpen: { open(record) },
            onPause: { manager.pause(record) },
            onResume: { record.state == .scheduled ? manager.startNow(record) : manager.resume(record) },
            onRetry: { manager.retry(record) },
            onShare: {
                if let url = manager.fileURL(for: record) {
                    manager.beginAccessForFile()
                    shareItem = ShareItem(url: url)
                } else {
                    infoMessage = "That file is missing from storage."
                }
            }
        )
        .equatable()
        .tag(record.id)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                manager.delete(record)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .contextMenu {
            if record.state == .completed {
                Button {
                    open(record)
                } label: {
                    Label("Open", systemImage: "play.circle")
                }
                Button {
                    if let url = manager.fileURL(for: record) {
                        manager.beginAccessForFile()
                        shareItem = ShareItem(url: url)
                    } else {
                        infoMessage = "That file is missing from storage."
                    }
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                Button {
                    renameText = record.filename
                    renamingRecord = record
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                if ArchiveFormat.isArchive(filename: record.filename) {
                    Button {
                        if manager.fileURL(for: record) != nil {
                            extractRecord = record
                        } else {
                            infoMessage = "That file is missing from storage."
                        }
                    } label: {
                        Label("Extract", systemImage: "archivebox")
                    }
                }
                if record.filename.lowercased().hasSuffix(".pdf") {
                    Button {
                        if manager.fileURL(for: record) != nil {
                            pdfRecord = record
                        } else {
                            infoMessage = "That file is missing from storage."
                        }
                    } label: {
                        Label("PDF Tools", systemImage: "doc.richtext")
                    }
                }
                if FileKind.of(filename: record.filename) == .video {
                    Button {
                        if manager.fileURL(for: record) != nil {
                            splitRecord = record
                        } else {
                            infoMessage = "That file is missing from storage."
                        }
                    } label: {
                        Label("Split Video", systemImage: "scissors")
                    }
                    Button {
                        if manager.fileURL(for: record) != nil {
                            audioRecord = record
                        } else {
                            infoMessage = "That file is missing from storage."
                        }
                    } label: {
                        Label("Extract Audio (.m4a)", systemImage: "waveform")
                    }
                }
                Button {
                    if manager.fileURL(for: record) != nil {
                        checksumRecord = record
                    } else {
                        infoMessage = "That file is missing from storage."
                    }
                } label: {
                    Label("Verify Checksum", systemImage: "checkmark.shield")
                }
                Button {
                    if !manager.cleanName(record) {
                        infoMessage = "That name is already clean."
                    }
                } label: {
                    Label("Clean Name", systemImage: "sparkles")
                }
                Button {
                    infoMessage = manager.lockRecord(record)
                        ? "File locked. Open it from Library > Locked."
                        : "Couldn't lock that file."
                } label: {
                    Label("Lock File", systemImage: "lock")
                }
            }
            if record.state == .scheduled || record.state == .paused {
                Button {
                    manager.startNow(record)
                } label: {
                    Label("Start Now", systemImage: "play.circle")
                }
            }
            if record.state == .downloading || record.state == .queued {
                Button {
                    manager.pause(record)
                } label: {
                    Label("Pause", systemImage: "pause.circle")
                }
            }
            if record.state == .failed {
                Button {
                    manager.retry(record)
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise.circle")
                }
            }
            Button {
                UIPasteboard.general.string = record.urlString
            } label: {
                Label("Copy Link", systemImage: "doc.on.doc")
            }
            Button(role: .destructive) {
                manager.delete(record)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    /// Full-width, non-selectable header content inside the List so the
    /// whole tab scrolls as one page.
    private func headerRow<Content: View>(_ content: Content) -> some View {
        content
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .selectionDisabled(true)
    }

    private var minimalistHero: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Paste anything.\nLet it cook.").font(.system(size: 32, weight: .bold))
            Text("Works with curl, wget and aria2c too.").foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 10)
    }
    private var worksWith: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Works with").font(.caption).foregroundStyle(.secondary)
            ForEach([("link","Link","https://…","URL"),("doc.on.clipboard","Copy as cURL","From your browser","curl"),("chevron.left.forwardslash.chevron.right","Command","wget · aria2c","wget"),("safari","Browse and catch","Built-in browser","WEB"),("list.bullet","Import a list","Paste many links, one per line","TXT")], id: \.0) { row in
                HStack { Image(systemName: row.0).foregroundStyle(accent).frame(width: 28); Text(row.1).fontWeight(.medium).lineLimit(1).fixedSize(); Text(row.2).foregroundStyle(.secondary).lineLimit(1); Spacer(); Text(row.3).font(.caption2.weight(.bold)).padding(.horizontal,8).padding(.vertical,4).background(Color.white.opacity(0.08), in: Capsule()) }
            }
        }.padding(16).background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 22))
    }
    // MARK: - Paste bar

    private var pasteBar: some View {
        HStack(spacing: 10) {
            Button {
                if let pasted = UIPasteboard.general.string {
                    urlText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    inputError = "Nothing on the clipboard to paste."
                }
            } label: {
                Image(systemName: "link")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(accent)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Paste from clipboard")

            TextField("Paste a link (YouTube, TikTok, IG…)", text: $urlText)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 44)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .onSubmit { startFromTextField() }

            Button {
                startFromTextField()
            } label: {
                Image(systemName: "arrow.down")
                    .font(.body.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(accent, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .layoutPriority(1)
            .accessibilityLabel("Download")
            .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .opacity(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
        }
        // Leading 8 (was 16): paste button grew 28 -> 44 wide, so the
        // icon's visual center stays put.
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .gimmeGlass(cornerRadius: 28)
    }

    // MARK: - Stats cards

    private struct Stats {
        var completedCount = 0
        var failedCount = 0
        var totalSpeed = 0.0
        /// Bytes still to fetch across active/queued downloads.
        var remainingBytes: Int64 = 0
        var overallProgress = 0.0
    }

    /// One pass over records (was five separate filter/reduce passes,
    /// re-run on every progress publish).
    private func computeStats() -> Stats {
        var stats = Stats()
        stats.totalSpeed = manager.speeds.values.reduce(0, +)
        var knownTotal: Int64 = 0
        var knownDone: Int64 = 0
        for record in manager.records {
            switch record.state {
            case .completed: stats.completedCount += 1
            case .failed: stats.failedCount += 1
            default: break
            }
            if record.isActive && record.totalBytes > 0 {
                stats.remainingBytes += max(0, record.totalBytes - record.bytesDownloaded)
                knownTotal += record.totalBytes
                knownDone += min(record.bytesDownloaded, record.totalBytes)
            }
        }
        if knownTotal > 0 {
            stats.overallProgress = min(1, Double(knownDone) / Double(knownTotal))
        }
        return stats
    }

    private var filterCounts: [TransferFilter: Int] {
        var counts: [TransferFilter: Int] = [:]
        for record in manager.records {
            for option in TransferFilter.allCases where option.matches(record) {
                counts[option, default: 0] += 1
            }
        }
        return counts
    }


    private func ringHeader(_ stats: Stats) -> some View {
        VStack(spacing: 10) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.12), lineWidth: 14)
                Circle().trim(from: 0, to: max(0.02, stats.overallProgress))
                    .stroke(accent, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 2) {
                    Text(Format.speedOrZero(stats.totalSpeed)).font(.system(size: 30, weight: .bold, design: .rounded))
                    Text(manager.activeCount == 0 ? "idle" : "\(manager.activeCount) active").font(.caption).foregroundStyle(.secondary)
                }
            }.frame(width: 190, height: 190).padding(.top, 8)
            HStack(spacing: 18) {
                Label("\(manager.activeCount) Active", systemImage: "arrow.down.circle.fill")
                Label("\(stats.completedCount) Done", systemImage: "checkmark.circle.fill")
                Label(Format.gigabytes(manager.freeSpace()) + " free", systemImage: "internaldrive")
            }.font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity)
    }

    private func storageCard(_ stats: Stats) -> some View {
        let free = manager.freeSpace()
        let remaining = stats.remainingBytes
        let notEnough = remaining > free
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "internaldrive.fill")
                    .font(.title3)
                    .foregroundStyle(accent)
                    .frame(width: 46, height: 46)
                    .background(accent.opacity(0.16),
                                in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Storage")
                        .font(.title3.weight(.bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text("Available space")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 8)
                Text(Format.gigabytes(free))
                    .font(.title2.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .layoutPriority(1)
            }
            HStack(spacing: 10) {
                innerTile(icon: "arrow.down", iconColor: accent,
                          label: "Remaining", value: Format.bytesOrZero(remaining))
                innerTile(icon: "square.3.layers.3d", iconColor: accent,
                          label: "In Gimme",
                          value: Format.bytesOrZero(manager.downloadsFolderSize()))
            }
            Text(notEnough
                 ? "Not enough space for queued downloads"
                 : "Space checked before every download.")
                .font(.footnote)
                .foregroundStyle(notEnough ? Color.orange : Color.secondary)
        }
        .padding(18)
        .gimmeGlass(cornerRadius: 28)
    }

    private func speedCard(_ stats: Stats) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .foregroundStyle(accent)
                Text("TOTAL SPEED")
                    .font(.subheadline.weight(.semibold))
                    .kerning(1.5)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Circle()
                        .fill(accent)
                        .frame(width: 7, height: 7)
                    Text(threads == 0 ? "AUTO" : "\(threads) THREADS")
                        .font(.caption.weight(.bold))
                        .kerning(0.8)
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .gimmeCardCapsule()
            }
            HStack(alignment: .center) {
                Text(Format.speedOrZero(stats.totalSpeed))
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                Image(systemName: "gauge.with.needle")
                    .font(.system(size: 38))
                    .foregroundStyle(accent)
                    .fixedSize()
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.12))
                    Capsule()
                        .fill(accent)
                        .frame(width: geometry.size.width * CGFloat(stats.overallProgress))
                }
            }
            .frame(height: 4)
            HStack(spacing: 10) {
                innerTile(icon: "arrow.down.circle.fill", iconColor: .green,
                          label: "Active", value: "\(manager.activeCount)")
                innerTile(icon: "checkmark.circle.fill", iconColor: accent,
                          label: "Completed", value: "\(stats.completedCount)")
                innerTile(icon: "doc.fill", iconColor: .secondary,
                          label: "Files", value: "\(manager.records.count)")
            }
        }
        .padding(18)
        .gimmeGlass(cornerRadius: 28)
    }

    private func innerTile(icon: String, iconColor: Color,
                           label: String, value: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(iconColor)
                .fixedSize()
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .minimumScaleFactor(0.7)
                Text(value)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .minimumScaleFactor(0.6)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    /// Failed + all-time + 7-day chart, kept compact under the big cards.
    private func compactStatsRow(_ stats: Stats) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                statChip(icon: "exclamationmark.circle.fill",
                         value: "\(stats.failedCount)", label: "Failed")
                statChip(icon: "arrow.down.circle.fill",
                         value: Format.bytes(manager.totalDownloadedBytes),
                         label: "All-time")
                weekChart
            }
            .padding(.vertical, 2)
        }
    }

    private func statChip(icon: String, value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(accent)
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .fixedSize(horizontal: true, vertical: false)
        .gimmeCard(cornerRadius: 16)
    }

    /// Completions per day for the last 7 days, oldest first.
    private var lastSevenDays: [(label: String, count: Int)] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let letters = ["S", "M", "T", "W", "T", "F", "S"]
        // Single pass bucketing by day offset (was a full filter per day).
        var counts = [Int](repeating: 0, count: 7)
        for record in manager.records {
            guard let completedAt = record.completedAt else { continue }
            let day = calendar.startOfDay(for: completedAt)
            if let offset = calendar.dateComponents([.day], from: day, to: today).day,
               (0..<7).contains(offset) {
                counts[6 - offset] += 1
            }
        }
        return (0..<7).map { index in
            let day = calendar.date(byAdding: .day, value: index - 6, to: today) ?? today
            let weekday = calendar.component(.weekday, from: day)
            return (label: letters[(weekday - 1) % 7], count: counts[index])
        }
    }

    private var weekChart: some View {
        let days = lastSevenDays
        let maxCount = max(1, days.map { $0.count }.max() ?? 1)
        return VStack(alignment: .leading, spacing: 4) {
            Text("Last 7 days")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(Array(days.enumerated()), id: \.offset) { index, day in
                    VStack(spacing: 2) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(accent.opacity(index == days.count - 1 ? 1 : 0.45))
                            .frame(width: 12,
                                   height: max(3, 26 * CGFloat(day.count) / CGFloat(maxCount)))
                        Text(day.label)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .fixedSize(horizontal: true, vertical: false)
        .gimmeCard(cornerRadius: 16)
    }

    // MARK: - Transfers header / filters / empty / footer

    private var transfersHeader: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Transfers")
                    .font(.title2.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text("Your recent activity")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 8)
            Button {
                openDownloadFolderInFiles()
            } label: {
                Image(systemName: "folder.fill")
                    .font(.body)
                    .foregroundStyle(accent)
                    .frame(width: 44, height: 44)
                    .gimmeGlassCircle()
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .layoutPriority(1)
            .accessibilityLabel("Open download folder in Files")
        }
    }

    private func openDownloadFolderInFiles() {
        let folder = manager.currentDownloadFolderURL()
        // shareddocuments:// opens the Files app at a folder path.
        guard let url = URL(string: "shareddocuments://" + folder.path) else {
            inputError = "Couldn't open the Files app."
            return
        }
        UIApplication.shared.open(url) { success in
            if !success {
                DispatchQueue.main.async {
                    inputError = "Couldn't open the Files app. Your files are in \(manager.savedInText)."
                }
            }
        }
    }

    private func filterChips(_ counts: [TransferFilter: Int]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(TransferFilter.allCases, id: \.self) { option in
                    let count = counts[option] ?? 0
                    Button {
                        filter = option
                    } label: {
                        HStack(spacing: 7) {
                            Text(option.rawValue)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text("\(count)")
                                .lineLimit(1)
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(
                                    filter == option
                                        ? Color.white.opacity(0.25)
                                        : Color.primary.opacity(0.10),
                                    in: Capsule()
                                )
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .frame(minHeight: 44)
                        .foregroundStyle(filter == option ? Color.white : Color.primary)
                        .fixedSize(horizontal: true, vertical: false)
                        .gimmeCardCapsule(tint: filter == option ? accent : nil)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.down.doc.fill")
                .font(.system(size: 44))
                .foregroundStyle(accent)
            Text(emptyTitle)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(emptySubtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .padding(.horizontal, 20)
        .gimmeGlass(cornerRadius: 28)
    }

    private var emptyTitle: String {
        if !searchText.isEmpty { return "Nothing matches" }
        switch filter {
        case .all: return "Your next download starts here"
        case .active: return "No active downloads"
        case .completed: return "No completed downloads"
        case .paused: return "No paused downloads"
        case .failed: return "No failed downloads"
        }
    }

    private var emptySubtitle: String {
        if !searchText.isEmpty { return "Try a different search." }
        return filter == .all
            ? "Paste a link or browse the web to download."
            : "Downloads in this state will show up here."
    }

    private var footerLine: some View {
        HStack(spacing: 7) {
            Image(systemName: "folder")
                .fixedSize()
            Text(manager.savedInText)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }

    // MARK: - Actions

    private func startFromTextField() {
        let text = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if text.lowercased().hasPrefix("magnet:") {
            if torrents.addMagnet(text) {
                urlText = ""
                infoMessage = "Magnet added to the Torrent tab."
            } else {
                inputError = "That magnet link doesn't look valid."
            }
            return
        }
        // curl/wget/aria2c + multi-link lists: pull every URL out.
        let found = text.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "'\"")))
            .filter { $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://") }
        if found.count > 1 || text.lowercased().hasPrefix("curl ") || text.lowercased().hasPrefix("wget ") || text.lowercased().contains("aria2c") {
            var added = 0
            for link in found { if let u = URL(string: link), manager.addDownload(url: u, allowDuplicate: true) { added += 1 } }
            if added > 0 { urlText = ""; infoMessage = "Added \(added) download\(added == 1 ? "" : "s")."; return }
            inputError = "No link found in that command."; return
        }
        var candidate = text
        if !candidate.lowercased().hasPrefix("http://")
            && !candidate.lowercased().hasPrefix("https://") {
            candidate = "https://" + candidate
        }
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            inputError = "That doesn't look like a valid http/https link."
            return
        }
        if SocialExtractor.isSocialPage(url) {
            social.handle(url)
            urlText = ""
            return
        }
        if let duplicate = manager.findDuplicate(url: url) {
            pendingDuplicate = (url, duplicate.filename)
            return
        }
        if manager.addDownload(url: url) {
            urlText = ""
        } else {
            inputError = "Only http/https links can be downloaded."
        }
    }

    private func open(_ record: DownloadRecord) {
        guard record.state == .completed else { return }
        guard manager.fileURL(for: record) != nil else {
            infoMessage = "That file is missing from storage."
            return
        }
        manager.beginAccessForFile()
        if record.extractedPath != nil {
            infoMessage = "Extracted folder — open it in the Files app under Downloads."
            return
        }
        switch FileKind.of(filename: record.filename) {
        case .video, .audio:
            playerRecord = record
        case .image, .other:
            previewRecord = record
        }
    }
}

// MARK: - Row

private struct DownloadRow: View, Equatable {
    @Environment(\.gimmeAppearance) private var appearance
    let record: DownloadRecord
    let speed: Double
    let accent: Color
    let isEditing: Bool

    // Closures are recreated every render; equality is about what's
    // drawn, so unchanged rows (e.g. completed ones during a download)
    // skip re-rendering entirely.
    static func == (lhs: DownloadRow, rhs: DownloadRow) -> Bool {
        lhs.record == rhs.record
            && lhs.speed == rhs.speed
            && lhs.accent == rhs.accent
            && lhs.isEditing == rhs.isEditing
    }
    let onOpen: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onRetry: () -> Void
    let onShare: () -> Void

    var body: some View {
        Group {
            if isEditing || record.state != .completed {
                rowContent
            } else {
                Button(action: onOpen) {
                    rowContent
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var rowContent: some View {
        HStack(spacing: 12) {
            Image(systemName: FileKind.of(filename: record.filename).systemImage)
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(appearance == .terminal || appearance == .mono ? record.filename.uppercased() : record.filename)
                        .font(appearance == .terminal || appearance == .blueprint || appearance == .mono ? .subheadline.monospaced().weight(.semibold) : .subheadline.weight(.medium))
                        .lineLimit(2)
                        .truncationMode(.middle)
                    if let connections = record.segmentedConnections {
                        Text("\(connections)×")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.2), in: Capsule())
                            .foregroundStyle(accent)
                            .fixedSize()
                    }
                    if record.archiveMode == "stream" {
                        Text("Stream-extract")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.2), in: Capsule())
                            .foregroundStyle(accent)
                            .fixedSize()
                    }
                    if record.duplicateOf != nil {
                        Text("Duplicate")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.2), in: Capsule())
                            .foregroundStyle(.orange)
                            .fixedSize()
                    }
                }
                statusLine
                if record.state == .downloading || record.state == .queued || record.state == .paused || record.state == .scheduled {
                    if let progress = record.progress {
                        GimmeThemedProgress(value: progress)
                    } else if record.state == .downloading {
                        ProgressView()
                            .controlSize(.small)
                            .tint(accent)
                    }
                }
                if let error = record.errorMessage, record.state == .failed {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 4)

            if !isEditing {
                actionButtons
                    .fixedSize()
                    .layoutPriority(1)
            }
        }
        .padding(.horizontal, appearance.theme == nil ? 14 : (appearance == .terminal || appearance == .mono ? 10 : 18))
        .padding(.vertical, appearance == .terminal || appearance == .mono ? 8 : 16)
        .gimmeCard(cornerRadius: appearance.theme?.radius ?? 20)
        .contentShape(Rectangle())
    }

    private var statusLine: some View {
        Text(statusText)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .minimumScaleFactor(0.8)
    }

    private var statusText: String {
        switch record.state {
        case .completed:
            let size = record.totalBytes > 0 ? record.totalBytes : record.bytesDownloaded
            return record.savedToPhotos == true
                ? "Done · \(Format.bytes(size)) · Saved to Photos"
                : "Done · \(Format.bytes(size))"
        case .downloading:
            var parts: [String] = []
            if record.totalBytes > 0 {
                let percent = Int((record.progress ?? 0) * 100)
                parts.append("\(percent)%")
                parts.append("\(Format.bytes(record.bytesDownloaded)) of \(Format.bytes(record.totalBytes))")
            } else {
                parts.append("\(Format.bytes(record.bytesDownloaded)) downloaded")
            }
            let speedText = Format.speed(speed)
            if !speedText.isEmpty { parts.append(speedText) }
            if speed > 0, record.totalBytes > record.bytesDownloaded {
                let secs = Int(Double(record.totalBytes - record.bytesDownloaded) / speed)
                parts.append(secs >= 3600 ? "~\(secs/3600)h \((secs%3600)/60)m left" : (secs >= 60 ? "~\(secs/60)m \(secs%60)s left" : "~\(secs)s left"))
            }
            return parts.joined(separator: " · ")
        case .queued:
            return "Queued"
        case .scheduled:
            return "Scheduled · window \(DownloadManager.shared.scheduleWindowText)"
        case .paused:
            if record.totalBytes > 0 {
                let percent = Int((record.progress ?? 0) * 100)
                return "Paused · \(percent)% · \(Format.bytes(record.bytesDownloaded)) of \(Format.bytes(record.totalBytes))"
            }
            return "Paused · \(Format.bytes(record.bytesDownloaded)) downloaded"
        case .failed:
            return "Failed"
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 14) {
            switch record.state {
            case .downloading, .queued:
                Button(action: onPause) {
                    Image(systemName: "pause.circle.fill")
                        .font(.title2)
                        .foregroundStyle(accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Pause")
            case .scheduled:
                Button(action: onResume) {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Start now")
            case .paused:
                Button(action: onResume) {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Resume")
            case .failed:
                Button(action: onRetry) {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.title2)
                        .foregroundStyle(accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry")
            case .completed:
                Button(action: onShare) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.title3)
                        .foregroundStyle(accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share")
            }
        }
    }
}

