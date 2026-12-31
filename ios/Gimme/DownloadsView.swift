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
    case completed = "Done"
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
    @EnvironmentObject private var manager: DownloadManager

    @State private var linkRecord: DownloadRecord?
    @State private var linkText = ""
    @State private var searchText = ""
    @State private var sort: DownloadSort = .newest
    @State private var filter: TransferFilter = .all
    @State private var editMode: EditMode = .inactive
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

    private var visibleRecords: [DownloadRecord] {
        var list = manager.records.filter { filter.matches($0) && $0.isLocked != true }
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
        let visible = visibleRecords
        return NavigationStack {
            List(selection: $selection) {
                plain(summary)
                plain(chips)
                if visible.isEmpty {
                    plain(Text(searchText.isEmpty ? "Nothing here yet." : "Nothing matches.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80))
                }
                ForEach(visible) { record in
                    row(record)
                }
            }
            .listStyle(.plain)
            .environment(\.editMode, $editMode)
            .scrollContentBackground(.hidden)
            .background(GimmeBackground())
            .searchable(text: $searchText, prompt: "Search")
            .animation(.spring(response: 0.4, dampingFraction: 0.85), value: visible.map(\.id))
            .navigationTitle("All downloads")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(editMode.isEditing ? "Done" : "Select") {
                        withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                        selection = []
                    }
                    .disabled(manager.records.isEmpty)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Sort by", selection: $sort) {
                            ForEach(DownloadSort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        Divider()
                        Button("Open folder in Files", systemImage: "folder") { openDownloadFolderInFiles() }
                        Button("Clear finished (deletes files)", systemImage: "trash", role: .destructive) {
                            manager.clearCompleted()
                        }
                        .disabled(!manager.records.contains { $0.state == .completed })
                    } label: {
                        Image(systemName: "arrow.up.arrow.down.circle")
                    }
                    .accessibilityLabel("Sort and more")
                }
            }
            .safeAreaInset(edge: .bottom) {
                if editMode.isEditing {
                    Button(role: .destructive) {
                        for record in manager.records where selection.contains(record.id) {
                            manager.delete(record)
                        }
                        selection = []
                        editMode = .inactive
                    } label: {
                        Text("Delete (\(selection.count))").frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(selection.isEmpty)
                    .padding()
                }
            }
            .updateLinkAlert($linkRecord, text: $linkText, manager: manager)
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

    private var summary: some View {
        let speed = manager.speeds.values.reduce(0, +)
        let hasPaused = manager.records.contains { $0.state == .paused }
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(manager.activeCount == 0 ? "All quiet" : "\(manager.activeCount) downloading")
                    .font(.title3.weight(.bold))
                Text(manager.activeCount == 0
                     ? "\(Format.gigabytes(manager.freeSpace())) free"
                     : Format.speedOrZero(speed))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Pause all") {
                for record in manager.records where record.isActive { manager.pause(record) }
            }
            .disabled(manager.activeCount == 0)
            Button("Resume all") {
                for record in manager.records where record.state == .paused { manager.resume(record) }
            }
            .disabled(!hasPaused)
        }
        .buttonStyle(.bordered)
        .font(.subheadline)
        .padding(16)
        .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 20))
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(TransferFilter.allCases, id: \.self) { option in
                    Button {
                        withAnimation(.spring(response: 0.3)) { filter = option }
                    } label: {
                        Text(option.rawValue)
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .foregroundStyle(filter == option ? Color.white : Color.primary)
                            .background(filter == option ? accent : Color.primary.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func plain<Content: View>(_ content: Content) -> some View {
        content
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .selectionDisabled(true)
    }

    private func row(_ record: DownloadRecord) -> some View {
        HStack(spacing: 12) {
            Button { open(record) } label: {
                HStack(spacing: 12) {
                    Image(systemName: FileKind.of(filename: record.filename).systemImage)
                        .foregroundStyle(accent)
                        .frame(width: 44, height: 44)
                        .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 13))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.filename).font(.subheadline.weight(.semibold))
                            .lineLimit(1).truncationMode(.middle)
                        Text(detail(record)).font(.caption)
                            .foregroundStyle(record.state == .failed ? Color.red : Color.secondary)
                            .lineLimit(2)
                        if record.state != .completed, let progress = record.progress {
                            ProgressView(value: progress).tint(accent)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.primary)
            .disabled(editMode.isEditing)

            if !editMode.isEditing {
                Button { primary(record) } label: {
                    Image(systemName: primaryIcon(record.state))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 36, height: 36)
                        .background(accent.opacity(0.14), in: Circle())
                }
                .buttonStyle(.borderless)
                Menu { actions(record) } label: {
                    Image(systemName: "ellipsis").frame(width: 28, height: 36)
                }
                .accessibilityLabel("More actions")
            }
        }
        .tag(record.id)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive) { manager.delete(record) }
        }
        .contextMenu { actions(record) }
    }

    private func detail(_ record: DownloadRecord) -> String {
        let size = Format.bytes(max(record.totalBytes, record.bytesDownloaded))
        switch record.state {
        case .completed: return size
        case .failed: return record.errorMessage ?? "Failed"
        case .downloading:
            let rawSpeed = manager.speeds[record.id] ?? 0
            let eta = Format.eta(bytesLeft: record.totalBytes - record.bytesDownloaded, speed: rawSpeed)
            return ["\(Format.bytes(record.bytesDownloaded)) / \(Format.bytes(max(record.totalBytes, record.bytesDownloaded)))",
                    Format.speed(rawSpeed), eta].filter { !$0.isEmpty }.joined(separator: " · ")
        default:
            if let other = manager.waitingOn(record) { return "Starts after \(other.filename)" }
            return record.state.label
        }
    }

    private func primaryIcon(_ state: DownloadState) -> String {
        switch state {
        case .downloading, .queued: return "pause.fill"
        case .paused, .scheduled: return "play.fill"
        case .failed: return "arrow.clockwise"
        case .completed: return "square.and.arrow.up"
        }
    }

    private func primary(_ record: DownloadRecord) {
        switch record.state {
        case .downloading, .queued: manager.pause(record)
        case .paused: manager.resume(record)
        case .scheduled: manager.startNow(record)
        case .failed: manager.retry(record)
        case .completed:
            if let url = manager.fileURL(for: record) {
                manager.beginAccessForFile()
                shareItem = ShareItem(url: url)
            } else {
                infoMessage = "That file is missing from storage."
            }
        }
    }

    private func openDownloadFolderInFiles() {
        let folder = manager.currentDownloadFolderURL()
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

    @ViewBuilder
    private func actions(_ record: DownloadRecord) -> some View {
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
            OrderAndLinkMenu(record: record) {
                linkText = copiedWebLink()
                linkRecord = record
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
