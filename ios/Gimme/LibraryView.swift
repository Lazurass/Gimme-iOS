import SwiftUI
import AVFoundation
import UIKit

/// Where finished downloads live: completed records whose file is on disk,
/// plus any other files found in the current download folder (orphans —
/// e.g. copied there in the Files app, or left after deleting a record).
private enum LibraryCategory: String, CaseIterable {
    case all = "All"
    case videos = "Videos"
    case images = "Images"
    case audio = "Audio"
    case docs = "Docs"
    case other = "Other"

    static func of(filename: String) -> LibraryCategory {
        let ext = (filename as NSString).pathExtension.lowercased()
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

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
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

                    categoryChips

                    if visibleItems.isEmpty {
                        emptyCard
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)],
                                  spacing: 12) {
                            ForEach(visibleItems) { item in
                                LibraryCard(item: item)
                                    .onTapGesture { open(item) }
                                    .contextMenu { contextMenu(for: item) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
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
                    }
                }
            }
            .refreshable { rescan() }
            .onAppear { rescan() }
            .onChange(of: manager.records) { _, _ in rescan() }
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
            } message: {
                Text("Keep the file extension so other apps can open it.")
            }
        }
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LibraryCategory.allCases, id: \.self) { option in
                    let count = items.filter {
                        option == .all || $0.category == option
                    }.count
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
                        .padding(.vertical, 9)
                        .foregroundStyle(category == option ? Color.white : Color.primary)
                        .fixedSize(horizontal: true, vertical: false)
                        .gimmeGlassCapsule(tint: category == option ? accent : nil,
                                           interactive: true)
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
        var result: [LibraryItem] = []
        var seenPaths: Set<String> = []

        for record in manager.records where record.state == .completed {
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

        items = result
    }
}

// MARK: - Card + thumbnails

private struct LibraryCard: View {
    let item: LibraryItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ThumbnailView(item: item)
                .frame(maxWidth: .infinity)
                .frame(height: 110)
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
        .gimmeGlass(cornerRadius: 22)
        .contentShape(Rectangle())
    }
}

private struct ThumbnailView: View {
    @Environment(\.gimmeAccent) private var accent
    let item: LibraryItem
    @EnvironmentObject private var manager: DownloadManager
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
        manager.beginAccessForFile()
        switch item.category {
        case .images:
            if let full = UIImage(contentsOfFile: item.url.path) {
                image = await full.byPreparingThumbnail(ofSize: CGSize(width: 400, height: 300))
            }
        case .videos:
            let asset = AVURLAsset(url: item.url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 400, height: 300)
            let time = CMTime(seconds: 0.5, preferredTimescale: 600)
            if let generated = try? await generator.image(at: time) {
                image = UIImage(cgImage: generated.image)
            }
        default:
            break
        }
    }
}
