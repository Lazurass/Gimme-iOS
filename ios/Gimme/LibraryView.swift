import SwiftUI
import AVFoundation
import ImageIO
import LocalAuthentication
import UIKit

/// Where finished downloads live: completed records whose file is on disk,
/// plus any other files found in the current download folder (orphans —
/// e.g. copied there in the Files app, or left after deleting a record).
private enum LibraryCategory: String, CaseIterable {
    case all = "All"
    case videos = "Videos"
    case images = "Images"
    case audio = "Audio"
    case archives = "Archives"
    case docs = "Docs"
    case other = "Other"

    static func of(filename: String) -> LibraryCategory {
        let ext = (filename as NSString).pathExtension.lowercased()
        if ["zip","rar","7z","tar","gz","bz2","xz","zst"].contains(ext) { return .archives }
        switch FileKind.of(filename: filename) {
        case .video: return .videos
        case .image: return .images
        case .audio: return .audio
        case .other:
            let docs = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
                        "txt", "md", "rtf", "csv", "epub", "mobi", "pages",
                        "numbers", "key", "odt"]
            return docs.contains(ext) ? .docs : .other
        }
    }

    var systemImage: String {
        switch self {
        case .all: return "folder"
        case .videos: return "film"
        case .images: return "photo"
        case .audio: return "music.note"
        case .archives: return "archivebox.fill"
        case .docs: return "doc.text"
        case .other: return "archivebox"
        }
    }
}

private struct LibraryItem: Identifiable {
    let url: URL
    let filename: String
    let size: Int64
    let date: Date
    /// Backing download record, nil for orphan files found on disk.
    let record: DownloadRecord?

    var id: String { url.path }
    var category: LibraryCategory { LibraryCategory.of(filename: filename) }
    var fileExtension: String {
        let ext = (filename as NSString).pathExtension
        return ext.isEmpty ? "FILE" : ext.uppercased()
    }
}

private enum LibrarySort: String, CaseIterable {
    case newest = "Newest"
    case name = "Name"
    case size = "Size"
}

struct LibraryView: View {
    @Environment(\.gimmeAccent) private var accent
    @Environment(\.gimmeAppearance) private var appearance
    @EnvironmentObject private var manager: DownloadManager

    @State private var items: [LibraryItem] = []
    @State private var category: LibraryCategory = .all
    @State private var searchText = ""
    @State private var sort: LibrarySort = .newest
    @State private var shareItem: ShareItem?
    @State private var previewItem: LibraryItem?
    @State private var playerItem: LibraryItem?
    @State private var renamingItem: LibraryItem?
    @State private var renameText = ""
    @State private var extractItem: LibraryItem?
    @State private var checksumItem: LibraryItem?
    @State private var audioItem: LibraryItem?
    @State private var pdfItem: LibraryItem?
    @State private var splitItem: LibraryItem?
    @State private var showingSplitter = false
    @State private var showingWifiTransfer = false
    @State private var showingLocked = false
    @State private var lockedCount = 0
    @State private var authError: String?

    private var visibleItems: [LibraryItem] {
        var list = items.filter { category == .all || $0.category == category }
        if !searchText.isEmpty {
            list = list.filter { $0.filename.localizedCaseInsensitiveContains(searchText) }
        }
        switch sort {
        case .newest: list.sort { $0.date > $1.date }
        case .name:
            list.sort { $0.filename.localizedCaseInsensitiveCompare($1.filename) == .orderedAscending }
        case .size: list.sort { $0.size > $1.size }
        }
        return list
    }

    private var totalSize: Int64 { items.reduce(0) { $0 + $1.size } }

    /// Identity of everything the Library shows from records; progress
    /// updates to in-flight downloads don't change it.
    private var completedSignature: String {
        manager.records
            .filter { $0.state == .completed }
            .map { "\($0.id.uuidString)|\($0.filename)|\($0.isLocked == true)" }
            .joined(separator: ";")
    }

    @State private var rescanGeneration = 0

    var body: some View {
        let visible = visibleItems
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 14) {
                        ZStack { Circle().stroke(accent.opacity(0.25), lineWidth: 8); Circle().trim(from: 0, to: 0.72).stroke(accent, style: StrokeStyle(lineWidth: 8, lineCap: .round)).rotationEffect(.degrees(-90)); Image(systemName: "folder.fill").foregroundStyle(accent) }.frame(width: 64, height: 64)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Library")
                            .font(.largeTitle.weight(.bold))
                        Text(items.isEmpty
                             ? "Finished downloads live here."
                             : "\(items.count) file\(items.count == 1 ? "" : "s") · \(Format.bytes(totalSize)) · \(manager.savedInText)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                    }

                    storageBar.screenEntrance(delay: 0.08)
                    folderTiles.screenEntrance(delay: 0.16)

                    ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        Button {
                            showingSplitter = true
                        } label: {
                            Label("Split Video", systemImage: "scissors")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .gimmeCardCapsule()
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        Button {
                            showingWifiTransfer = true
                        } label: {
                            Label("Wi-Fi Transfer", systemImage: "wifi")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .gimmeCardCapsule()
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        Button {
                            authenticateLocked()
                        } label: {
                            Label("Locked (\(lockedCount))", systemImage: "lock.fill")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .gimmeCardCapsule()
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                    }

                    if visible.isEmpty {
                        emptyCard
                    } else {
                        VStack(spacing: 10) {
                            ForEach(Array(visible.enumerated()), id: \.element.id) { index, item in
                                recentRow(item).screenEntrance(delay: 0.05 * Double(min(index, 8)))
                                    .onTapGesture { open(item) }
                                    .contextMenu { contextMenu(for: item) }
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                            }
                        }
                        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: visible.map(\.id))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .contentMargins(.bottom, GimmeLayout.tabBarClearance, for: .scrollContent)
            .background(GimmeBackground())
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Search library")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Sort", selection: $sort) {
                            ForEach(LibrarySort.allCases, id: \.self) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        Divider()
                        Button {
                            rescan()
                        } label: {
                            Label("Rescan Folder", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
            }
            .sheet(item: $extractItem) { item in
                ExtractSheet(url: item.url) { rescan() }
            }
            .sheet(item: $checksumItem) { item in
                ChecksumSheet(url: item.url, filename: item.filename) { hash in
                    if let record = item.record {
                        manager.setSHA256(hash, for: record.id)
                    }
                }
            }
            .sheet(item: $audioItem) { item in
                AudioExtractSheet(url: item.url, filename: item.filename) { rescan() }
            }
            .sheet(item: $pdfItem) { item in
                PDFToolsSheet(url: item.url, filename: item.filename) { rescan() }
            }
            .sheet(item: $splitItem) { item in
                VideoSplitSheet(initialURL: item.url,
                                initialFilename: item.filename) { rescan() }
            }
            .sheet(isPresented: $showingSplitter) {
                VideoSplitSheet { rescan() }
            }
            .sheet(isPresented: $showingWifiTransfer) {
                WifiTransferSheet()
            }
            .sheet(isPresented: $showingLocked, onDismiss: { rescan() }) {
                LockedFilesSheet()
            }
            .alert("Locked", isPresented: Binding(
                get: { authError != nil },
                set: { if !$0 { authError = nil } }
            )) {
                Button("OK", role: .cancel) { authError = nil }
            } message: {
                Text(authError ?? "")
            }
            .refreshable { rescan() }
            .onAppear { rescan() }
            // Only when the finished/locked set changes — records also
            // change on every download progress tick, and rescanning
            // (directory scan + stat per file) on each one was a
            // main-thread hitch for the whole app.
            .onChange(of: completedSignature) { _, _ in rescan() }
            .onChange(of: manager.customFolderName) { _, _ in rescan() }
            .sheet(item: $shareItem) { item in
                ShareSheet(url: item.url)
            }
            .sheet(item: $previewItem) { item in
                QuickLookPreview(url: item.url)
                    .ignoresSafeArea()
            }
            .sheet(item: $playerItem) { item in
                PlayerSheet(url: item.url, title: item.filename)
            }
            .alert("Rename", isPresented: Binding(
                get: { renamingItem != nil },
                set: { if !$0 { renamingItem = nil } }
            )) {
                TextField("Filename", text: $renameText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) { renamingItem = nil }
                Button("Rename") {
                    if let item = renamingItem {
                        if let record = item.record {
                            _ = manager.rename(record, to: renameText)
                        } else {
                            _ = manager.renameOrphanFile(at: item.url, to: renameText)
                        }
                        rescan()
                    }
                    renamingItem = nil
                }
                .disabled(renameText
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: {
                Text("Keep the file extension so other apps can open it.")
            }
        }
    }


    private var storageBar: some View {
        let free = manager.freeSpace()
        let used = max(totalSize, 0)
        let frac = (used + free) > 0 ? Double(used) / Double(used + free) : 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack { Text("Storage").font(.subheadline.weight(.semibold)); Spacer()
                Text("\(Format.bytes(used)) used · \(Format.gigabytes(free)) free").font(.caption).foregroundStyle(.secondary) }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule().fill(accent).frame(width: max(6, geo.size.width * min(1, frac)))
                }
            }.frame(height: 8)
            .animation(.spring(response: 0.5, dampingFraction: 0.85), value: frac)
        }.padding(14).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
    }

    private var folderTiles: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible())], spacing: 12) {
            ForEach([LibraryCategory.videos, .images, .audio, .archives], id: \.self) { cat in
                Button { withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { category = category == cat ? .all : cat } } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: cat.systemImage).font(.title2).foregroundStyle(accent)
                        Text(cat.rawValue).font(.headline)
                        Text("\(categoryCounts[cat] ?? 0) files").font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    .background(category == cat ? accent.opacity(0.18) : Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 20))
                    .overlay(RoundedRectangle(cornerRadius: 20).stroke(category == cat ? accent : Color.clear, lineWidth: 1.5))
                }.buttonStyle(PressStyle()).foregroundStyle(.primary)
            }
        }
    }

    private func recentRow(_ item: LibraryItem) -> some View {
        HStack(spacing: 14) {
            Image(systemName: item.category.systemImage).foregroundStyle(accent)
                .frame(width: 44, height: 44)
                .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.filename).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text("\(Format.bytes(item.size)) · \(item.date.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }.padding(12).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 18))
        .contentShape(Rectangle())
    }

    private var categoryCounts: [LibraryCategory: Int] {
        var counts: [LibraryCategory: Int] = [.all: items.count]
        for item in items {
            counts[item.category, default: 0] += 1
        }
        return counts
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LibraryCategory.allCases, id: \.self) { option in
                    let count = categoryCounts[option] ?? 0
                    Button {
                        category = option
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
                                    category == option
                                        ? Color.white.opacity(0.25)
                                        : Color.primary.opacity(0.10),
                                    in: Capsule()
                                )
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .foregroundStyle(category == option ? Color.white : Color.primary)
                        .fixedSize(horizontal: true, vertical: false)
                        .gimmeCardCapsule(tint: category == option ? accent : nil)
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
            Image(systemName: "folder")
                .font(.system(size: 44))
                .foregroundStyle(accent)
            Text(searchText.isEmpty ? "Nothing here yet" : "Nothing matches")
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(searchText.isEmpty
                 ? "Nothing here yet — finished downloads live here."
                 : "Try a different search.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .padding(.horizontal, 20)
        .gimmeGlass(cornerRadius: 28)
    }

    @ViewBuilder
    private func contextMenu(for item: LibraryItem) -> some View {
        Button {
            open(item)
        } label: {
            Label("Open", systemImage: "play.circle")
        }
        Button {
            manager.beginAccessForFile()
            shareItem = ShareItem(url: item.url)
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        Button {
            renameText = item.filename
            renamingItem = item
        } label: {
            Label("Rename", systemImage: "pencil")
        }
        if ArchiveFormat.isArchive(filename: item.filename) {
            Button {
                extractItem = item
            } label: {
                Label("Extract", systemImage: "archivebox")
            }
        }
        if item.filename.lowercased().hasSuffix(".pdf") {
            Button {
                pdfItem = item
            } label: {
                Label("PDF Tools", systemImage: "doc.richtext")
            }
        }
        if FileKind.of(filename: item.filename) == .video {
            Button {
                splitItem = item
            } label: {
                Label("Split Video", systemImage: "scissors")
            }
            Button {
                audioItem = item
            } label: {
                Label("Extract Audio (.m4a)", systemImage: "waveform")
            }
        }
        Button {
            checksumItem = item
        } label: {
            Label("Verify Checksum", systemImage: "checkmark.shield")
        }
        Button {
            if let record = item.record {
                _ = manager.cleanName(record)
            } else {
                _ = manager.renameOrphanFile(
                    at: item.url, to: DownloadManager.cleanFilename(item.filename))
            }
            rescan()
        } label: {
            Label("Clean Name", systemImage: "sparkles")
        }
        Button {
            if let record = item.record {
                _ = manager.lockRecord(record)
            } else {
                _ = manager.lockOrphanFile(at: item.url)
            }
            rescan()
        } label: {
            Label("Lock File", systemImage: "lock")
        }
        if let record = item.record {
            Button {
                UIPasteboard.general.string = record.urlString
            } label: {
                Label("Copy Link", systemImage: "doc.on.doc")
            }
        }
        Button(role: .destructive) {
            delete(item)
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    private func authenticateLocked() {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            authError = "Face ID / passcode isn't available on this device."
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication,
                               localizedReason: "Unlock your locked Gimme files") { success, _ in
            DispatchQueue.main.async {
                if success {
                    showingLocked = true
                } else {
                    authError = "Authentication failed."
                }
            }
        }
    }

    private func open(_ item: LibraryItem) {
        manager.beginAccessForFile()
        switch FileKind.of(filename: item.filename) {
        case .video, .audio:
            playerItem = item
        case .image, .other:
            previewItem = item
        }
    }

    private func delete(_ item: LibraryItem) {
        if let record = item.record {
            manager.delete(record)
        } else {
            manager.deleteOrphanFile(at: item.url)
        }
        rescan()
    }

    /// Rebuild the item list: completed records with a file on disk, plus
    /// orphan files in the current download folder.
    private func rescan() {
        // Directory scans + per-file stats run off the main thread;
        // generation counter drops stale results if rescans overlap.
        rescanGeneration += 1
        let generation = rescanGeneration
        let records = manager.records
        let manager = manager
        Task.detached(priority: .userInitiated) {
            var result: [LibraryItem] = []
            var seenPaths: Set<String> = []

            let locked = manager.lockedFiles().count
            for record in records where record.state == .completed && record.isLocked != true {
                guard let url = manager.fileURL(for: record) else { continue }
                let exists = manager.withSecurityAccess {
                    FileManager.default.fileExists(atPath: url.path)
                }
                guard exists else { continue }
                seenPaths.insert(url.standardizedFileURL.path)
                let size = max(record.totalBytes, record.bytesDownloaded)
                result.append(LibraryItem(
                    url: url,
                    filename: record.filename,
                    size: size,
                    date: record.completedAt ?? record.createdAt,
                    record: record
                ))
            }

            for file in manager.scanCurrentFolder() {
                guard !seenPaths.contains(file.url.standardizedFileURL.path) else { continue }
                result.append(LibraryItem(
                    url: file.url,
                    filename: file.url.lastPathComponent,
                    size: file.size,
                    date: file.modifiedAt,
                    record: nil
                ))
            }

            let scanned = result
            await MainActor.run {
                guard generation == rescanGeneration else { return }
                lockedCount = locked
                items = scanned
            }
        }
    }
}

// MARK: - Card + thumbnails

private struct LibraryCard: View {
    @Environment(\.gimmeAccent) private var accent
    let item: LibraryItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ThumbnailView(item: item)
                .frame(maxWidth: .infinity)
                .frame(height: 170)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            Text(item.filename)
                .font(.subheadline.weight(.medium))
                .lineLimit(2, reservesSpace: true)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(Format.bytes(item.size)) · \(item.fileExtension)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.8)
        }
        .padding(12)
        .background(Color.white.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius:24)).overlay(RoundedRectangle(cornerRadius:24).stroke(accent.opacity(0.35)))
        .contentShape(Rectangle())
    }
}

private enum ThumbnailCache {
    static let shared: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 200
        return cache
    }()
}

private struct ThumbnailView: View {
    @Environment(\.gimmeAccent) private var accent
    let item: LibraryItem
    // Not @EnvironmentObject: every thumbnail subscribing to the manager
    // re-rendered the whole grid on each download-progress publish.
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.primary.opacity(0.07)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                VStack(spacing: 6) {
                    Image(systemName: item.category.systemImage)
                        .font(.system(size: 34))
                        .foregroundStyle(accent)
                    Text(item.fileExtension)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, 6)
                }
            }
            if item.category == .videos {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(radius: 4)
            }
        }
        .clipped()
        .task(id: item.id) {
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        guard image == nil else { return }
        let key = item.url.path as NSString
        if let cached = ThumbnailCache.shared.object(forKey: key) {
            image = cached
            return
        }
        DownloadManager.shared.beginAccessForFile()
        let loaded: UIImage?
        switch item.category {
        case .images:
            // ImageIO downsamples during decode, off the main thread;
            // UIImage(contentsOfFile:) decoded the full-size image on
            // main for every card, every time it scrolled into view.
            let url = item.url
            loaded = await Task.detached(priority: .userInitiated) {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cgImage = CGImageSourceCreateThumbnailAtIndex(
                        source, 0,
                        [kCGImageSourceCreateThumbnailFromImageAlways: true,
                         kCGImageSourceThumbnailMaxPixelSize: 400,
                         kCGImageSourceCreateThumbnailWithTransform: true]
                            as CFDictionary)
                else { return nil as UIImage? }
                return UIImage(cgImage: cgImage)
            }.value
        case .videos:
            let asset = AVURLAsset(url: item.url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 400, height: 300)
            let time = CMTime(seconds: 0.5, preferredTimescale: 600)
            if let generated = try? await generator.image(at: time) {
                loaded = UIImage(cgImage: generated.image)
            } else {
                loaded = nil
            }
        default:
            loaded = nil
        }
        if let loaded {
            ThumbnailCache.shared.setObject(loaded, forKey: key)
            image = loaded
        }
    }
}


// MARK: - Locked files (auth-gated by caller)

private struct LockedFilesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gimmeAccent) private var accent
    @EnvironmentObject private var manager: DownloadManager
    @State private var files: [DownloadManager.FolderFile] = []
    @State private var previewItem: ShareItem?
    @State private var playerItem: LibraryItem?

    var body: some View {
        NavigationStack {
            List {
                if files.isEmpty {
                    Text("No locked files. Long-press a Library file and choose Lock File.")
                        .foregroundStyle(.secondary)
                }
                ForEach(files, id: \.url.path) { file in
                    HStack(spacing: 12) {
                        Image(systemName: "lock.fill")
                            .foregroundStyle(accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.url.lastPathComponent)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            Text(Format.bytes(file.size))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            unlock(file)
                        } label: {
                            Text("Unlock")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 8)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { open(file) }
                    .swipeActions {
                        Button(role: .destructive) {
                            delete(file)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("Locked")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { reload() }
            .sheet(item: $previewItem) { item in
                QuickLookPreview(url: item.url).ignoresSafeArea()
            }
            .sheet(item: $playerItem) { item in
                PlayerSheet(url: item.url, title: item.filename)
            }
        }
    }

    private func reload() {
        files = manager.lockedFiles()
    }

    private func record(for file: DownloadManager.FolderFile) -> DownloadRecord? {
        manager.records.first {
            $0.isLocked == true
                && manager.fileURL(for: $0)?.standardizedFileURL.path
                    == file.url.standardizedFileURL.path
        }
    }

    private func unlock(_ file: DownloadManager.FolderFile) {
        if let record = record(for: file) {
            _ = manager.unlockRecord(record)
        } else {
            _ = manager.unlockOrphanFile(at: file.url)
        }
        reload()
    }

    private func delete(_ file: DownloadManager.FolderFile) {
        if let record = record(for: file) {
            manager.delete(record)
        } else {
            try? FileManager.default.removeItem(at: file.url)
        }
        reload()
    }

    private func open(_ file: DownloadManager.FolderFile) {
        let name = file.url.lastPathComponent
        switch FileKind.of(filename: name) {
        case .video, .audio:
            playerItem = LibraryItem(url: file.url, filename: name,
                                     size: file.size, date: file.modifiedAt,
                                     record: record(for: file))
        case .image, .other:
            previewItem = ShareItem(url: file.url)
        }
    }
}
