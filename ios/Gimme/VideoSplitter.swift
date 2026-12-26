import AVFoundation
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import UIKit

// MARK: - Video splitter (BlackHole Spliter style)
//
// Pick a video (Library / Downloads context menu, Files, or Photos),
// split it into equal parts by length preset or part count, export the
// parts sequentially, and save them to Photos (add-only) with a Files
// copy always kept in Split/<name>/ inside the download folder.

private struct SplitVideoInfo {
    var duration: Double
    var displaySize: CGSize
    var fileSize: Int64
    var hasAudio: Bool
}

private struct SplitPart: Identifiable {
    let index: Int
    let start: Double
    let duration: Double
    var id: Int { index }
    var end: Double { start + duration }
}

/// Thread-safe handle so the Cancel button can reach the export session
/// that is currently running inside the async export loop.
private final class SplitExportBox {
    private let lock = NSLock()
    private var session: AVAssetExportSession?
    private var cancelledFlag = false

    func reset() {
        lock.lock()
        session = nil
        cancelledFlag = false
        lock.unlock()
    }

    func set(_ newSession: AVAssetExportSession) {
        lock.lock()
        session = newSession
        let cancelled = cancelledFlag
        lock.unlock()
        if cancelled { newSession.cancelExport() }
    }

    func cancel() {
        lock.lock()
        cancelledFlag = true
        let current = session
        lock.unlock()
        current?.cancelExport()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelledFlag
    }
}

/// PhotosPicker transferable: copies the picked movie into a temp folder
/// keeping its original filename.
private struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie, exporting: { movie in
            SentTransferredFile(movie.url)
        }, importing: { received in
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("SplitPick-\(UUID().uuidString)",
                                        isDirectory: true)
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
            let dest = folder.appendingPathComponent(
                received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        })
    }
}

struct VideoSplitSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gimmeAccent) private var accent
    @EnvironmentObject private var manager: DownloadManager

    let initialURL: URL?
    let initialFilename: String?
    var onDone: () -> Void = {}

    private enum Mode: String, CaseIterable {
        case length = "By length"
        case parts = "By parts"
    }

    @State private var sourceURL: URL?
    @State private var sourceName: String
    @State private var info: SplitVideoInfo?
    @State private var loadingInfo = false
    @State private var loadError: String?

    @State private var mode: Mode = .length
    @State private var presetSeconds: Double = 60
    @State private var customSelected = false
    @State private var customText = "45"
    @State private var partsCount = 4
    @State private var saveToPhotos = true

    @State private var showingFileImporter = false
    @State private var showingPhotosPicker = false
    @State private var photosItem: PhotosPickerItem?
    @State private var picking = false

    @State private var exporting = false
    @State private var exportFraction: Double = 0
    @State private var exportLabel = ""
    @State private var resultText: String?
    @State private var errorText: String?
    @State private var exportBox = SplitExportBox()

    init(initialURL: URL? = nil, initialFilename: String? = nil,
         onDone: @escaping () -> Void = {}) {
        self.initialURL = initialURL
        self.initialFilename = initialFilename
        self.onDone = onDone
        _sourceURL = State(initialValue: initialURL)
        _sourceName = State(initialValue: initialFilename
            ?? initialURL?.lastPathComponent ?? "")
    }

    // MARK: - Split maths

    private var customSeconds: Double? {
        let value = Double(customText.replacingOccurrences(of: ",", with: "."))
        guard let value, value >= 1 else { return nil }
        return value
    }

    private var partLength: Double? {
        guard let info else { return nil }
        switch mode {
        case .length:
            return customSelected ? customSeconds : presetSeconds
        case .parts:
            return info.duration / Double(max(2, partsCount))
        }
    }

    private var parts: [SplitPart] {
        guard let info, let length = partLength, length > 0 else { return [] }
        var count = Int(ceil(info.duration / length - 1e-9))
        count = max(1, count)
        var result: [SplitPart] = []
        for index in 0..<count {
            let start = Double(index) * length
            let duration = min(length, info.duration - start)
            guard duration > 0.05 else { break }
            result.append(SplitPart(index: index, start: start,
                                    duration: duration))
        }
        // A tiny tail (under a second) merges into the previous part
        // instead of becoming a useless sliver of a clip.
        if result.count > 1, let last = result.last, last.duration < 1.0 {
            let previous = result[result.count - 2]
            result[result.count - 2] = SplitPart(
                index: previous.index, start: previous.start,
                duration: previous.duration + last.duration)
            result.removeLast()
        }
        return result
    }

    private func estimatedSize(for part: SplitPart) -> Int64 {
        guard let info, info.duration > 0 else { return 0 }
        return Int64(Double(info.fileSize) * part.duration / info.duration)
    }

    private var canSplit: Bool {
        info != nil && !exporting && !loadingInfo && !picking
            && parts.count >= 2 && parts.count <= 200
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            Form {
                sourceSection
                if info != nil {
                    modeSection
                    previewSection
                    saveSection
                }
                actionSection
                if let resultText {
                    Section { Text(resultText).foregroundStyle(.secondary) }
                }
                if let errorText {
                    Section { Text(errorText).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Split Video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .disabled(exporting)
                }
            }
            .interactiveDismissDisabled(exporting)
            .fileImporter(isPresented: $showingFileImporter,
                          allowedContentTypes: [.movie, .video,
                                                .mpeg4Movie, .quickTimeMovie]) { result in
                handleFileImport(result)
            }
            .photosPicker(isPresented: $showingPhotosPicker,
                          selection: $photosItem, matching: .videos)
            .onChange(of: photosItem) { _, newItem in
                guard let newItem else { return }
                loadPhotosItem(newItem)
            }
            .onAppear {
                if sourceURL != nil, info == nil, !loadingInfo {
                    manager.beginAccessForFile()
                    loadInfo()
                }
            }
        }
    }

    @ViewBuilder
    private var sourceSection: some View {
        Section("Video") {
            if sourceURL == nil {
                Button {
                    showingPhotosPicker = true
                } label: {
                    Label("Choose from Photos", systemImage: "photo.on.rectangle")
                }
                .disabled(picking)
                Button {
                    showingFileImporter = true
                } label: {
                    Label("Choose from Files", systemImage: "folder")
                }
                .disabled(picking)
                if picking {
                    HStack(spacing: 10) {
                        ProgressView().tint(accent)
                        Text("Copying video…").foregroundStyle(.secondary)
                    }
                }
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "film")
                        .font(.title2)
                        .foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sourceName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                            .truncationMode(.middle)
                        if loadingInfo {
                            Text("Reading video…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if let info {
                            Text("\(Self.timeText(info.duration)) · "
                                 + "\(Int(info.displaySize.width))×\(Int(info.displaySize.height)) · "
                                 + "\(Format.bytes(info.fileSize)) · "
                                 + (info.hasAudio ? "with audio" : "no audio"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        } else if let loadError {
                            Text(loadError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
                if !exporting {
                    Menu {
                        Button {
                            showingPhotosPicker = true
                        } label: {
                            Label("Choose from Photos",
                                  systemImage: "photo.on.rectangle")
                        }
                        Button {
                            showingFileImporter = true
                        } label: {
                            Label("Choose from Files", systemImage: "folder")
                        }
                    } label: {
                        Label("Choose a different video",
                              systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(picking)
                    if picking {
                        HStack(spacing: 10) {
                            ProgressView().tint(accent)
                            Text("Copying video…").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var modeSection: some View {
        Section("Split") {
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .disabled(exporting)

            if mode == .length {
                let presets: [(label: String, seconds: Double)] = [
                    ("15s", 15), ("30s", 30), ("1 min", 60),
                    ("90s", 90), ("3 min", 180),
                ]
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 8)],
                          spacing: 8) {
                    ForEach(presets, id: \.seconds) { preset in
                        presetChip(label: preset.label,
                                   selected: !customSelected
                                       && presetSeconds == preset.seconds) {
                            customSelected = false
                            presetSeconds = preset.seconds
                        }
                    }
                    presetChip(label: "Custom", selected: customSelected) {
                        customSelected = true
                    }
                }
                .padding(.vertical, 2)
                if customSelected {
                    HStack {
                        TextField("Seconds per part", text: $customText)
                            .keyboardType(.decimalPad)
                            .disabled(exporting)
                        Text("seconds").foregroundStyle(.secondary)
                    }
                    if customSeconds == nil {
                        Text("Enter at least 1 second.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            } else {
                Stepper("\(partsCount) parts", value: $partsCount, in: 2...100)
                    .disabled(exporting)
            }
        }
    }

    private func presetChip(label: String, selected: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .gimmeGlassCapsule(tint: selected ? accent : nil,
                                   interactive: true)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(exporting)
    }

    @ViewBuilder
    private var previewSection: some View {
        Section("Preview") {
            if parts.count < 2 {
                Text("This video is shorter than one part — pick a shorter "
                     + "part length or more parts.")
                    .foregroundStyle(.secondary)
            } else if parts.count > 200 {
                Text("That would make \(parts.count) parts. Pick a longer "
                     + "part length (max 200 parts).")
                    .foregroundStyle(.red)
            } else {
                let first = parts[0]
                let last = parts[parts.count - 1]
                Text("\(parts.count) parts · \(Self.timeText(first.duration)) each"
                     + (abs(last.duration - first.duration) > 0.5
                        ? " (last \(Self.timeText(last.duration)))" : "")
                     + " · ~\(Format.bytes(estimatedSize(for: first))) each")
                    .font(.subheadline.weight(.semibold))
                ForEach(parts.prefix(8)) { part in
                    HStack {
                        Text("Part \(part.index + 1)")
                        Spacer()
                        Text("\(Self.timeText(part.start))–\(Self.timeText(part.end))"
                             + " · ~\(Format.bytes(estimatedSize(for: part)))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if parts.count > 8 {
                    Text("…and \(parts.count - 8) more")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var saveSection: some View {
        Section("Save") {
            Toggle("Save parts to Photos", isOn: $saveToPhotos)
                .disabled(exporting)
            Text("Parts are always kept in Files under Split/\(baseName)/ "
                 + "in your download folder"
                 + (saveToPhotos
                    ? ", and copied to Photos when allowed."
                    : "."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var actionSection: some View {
        Section {
            if exporting {
                ProgressView(value: exportFraction).tint(accent)
                Text(exportLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Cancel", role: .destructive) {
                    exportBox.cancel()
                }
            } else {
                Button {
                    startExport()
                } label: {
                    Label(parts.count >= 2
                            ? "Split into \(parts.count) parts"
                            : "Split Video",
                          systemImage: "scissors")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .disabled(!canSplit)
            }
        }
    }

    private var baseName: String {
        let raw = (sourceName as NSString).deletingPathExtension
        let clean = DownloadManager.sanitizeFilename(raw)
        return clean.isEmpty ? "video" : clean
    }

    static func timeText(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    // MARK: - Picking

    private func handleFileImport(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            errorText = error.localizedDescription
        case .success(let picked):
            picking = true
            errorText = nil
            resultText = nil
            Task.detached(priority: .userInitiated) {
                let started = picked.startAccessingSecurityScopedResource()
                defer { if started { picked.stopAccessingSecurityScopedResource() } }
                do {
                    let folder = FileManager.default.temporaryDirectory
                        .appendingPathComponent(
                            "SplitPick-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(
                        at: folder, withIntermediateDirectories: true)
                    let dest = folder.appendingPathComponent(
                        picked.lastPathComponent)
                    try FileManager.default.copyItem(at: picked, to: dest)
                    await MainActor.run {
                        picking = false
                        setSource(url: dest, name: picked.lastPathComponent)
                    }
                } catch {
                    await MainActor.run {
                        picking = false
                        errorText = "Couldn't copy that video: "
                            + error.localizedDescription
                    }
                }
            }
        }
    }

    private func loadPhotosItem(_ item: PhotosPickerItem) {
        picking = true
        errorText = nil
        resultText = nil
        Task {
            do {
                guard let movie = try await item.loadTransferable(
                    type: PickedMovie.self) else {
                    picking = false
                    errorText = "Couldn't load that video from Photos."
                    photosItem = nil
                    return
                }
                picking = false
                photosItem = nil
                setSource(url: movie.url,
                          name: movie.url.lastPathComponent)
            } catch {
                picking = false
                photosItem = nil
                errorText = "Couldn't load that video from Photos: "
                    + error.localizedDescription
            }
        }
    }

    private func setSource(url: URL, name: String) {
        sourceURL = url
        sourceName = name
        info = nil
        loadError = nil
        resultText = nil
        errorText = nil
        loadInfo()
    }

    private func loadInfo() {
        guard let url = sourceURL else { return }
        loadingInfo = true
        loadError = nil
        Task {
            do {
                let asset = AVURLAsset(url: url)
                let duration = try await asset.load(.duration)
                let seconds = CMTimeGetSeconds(duration)
                guard seconds.isFinite, seconds > 0 else {
                    throw SplitError.message(
                        "Couldn't read this video's duration.")
                }
                let videoTracks = try await asset.loadTracks(
                    withMediaType: .video)
                guard let track = videoTracks.first else {
                    throw SplitError.message(
                        "iOS can't read a video track in this file "
                        + "(\((url.pathExtension).lowercased())). "
                        + "Try an MP4 or MOV video.")
                }
                let naturalSize = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let applied = naturalSize.applying(transform)
                let display = CGSize(width: abs(applied.width),
                                     height: abs(applied.height))
                let audioTracks = try await asset.loadTracks(
                    withMediaType: .audio)
                info = SplitVideoInfo(
                    duration: seconds,
                    displaySize: display,
                    fileSize: ArchiveExtractor.fileSize(url),
                    hasAudio: !audioTracks.isEmpty)
            } catch {
                info = nil
                loadError = error.localizedDescription
            }
            loadingInfo = false
        }
    }

    // MARK: - Export

    private enum SplitError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self {
            case .message(let text): return text
            }
        }
    }

    private func startExport() {
        guard let source = sourceURL, info != nil, canSplit else { return }
        let splitParts = parts
        exporting = true
        exportFraction = 0
        exportLabel = "Preparing…"
        resultText = nil
        errorText = nil
        exportBox.reset()
        manager.beginAccessForFile()
        let folder = manager.currentDownloadFolderURL()
        let base = baseName
        let wantsPhotos = saveToPhotos
        Task {
            await runExport(source: source, parts: splitParts,
                            downloadFolder: folder, base: base,
                            wantsPhotos: wantsPhotos)
        }
    }

    private func runExport(source: URL, parts: [SplitPart],
                           downloadFolder: URL, base: String,
                           wantsPhotos: Bool) async {
        let outputDir = downloadFolder
            .appendingPathComponent("Split", isDirectory: true)
            .appendingPathComponent(base, isDirectory: true)
        let createError: Error? = manager.withSecurityAccess { () -> Error? in
            do {
                try FileManager.default.createDirectory(
                    at: outputDir, withIntermediateDirectories: true)
                return nil
            } catch {
                return error
            }
        }
        if let createError {
            exporting = false
            errorText = "Couldn't create the Split/\(base) folder: "
                + createError.localizedDescription
            return
        }

        let asset = AVURLAsset(url: source)
        // Passthrough (no re-encode, fast) when the source codecs can go
        // straight into an MP4; otherwise highest-quality re-encode with
        // a video composition so rotation/orientation survives.
        var usePassthrough = AVAssetExportSession
            .exportPresets(compatibleWith: asset)
            .contains(AVAssetExportPresetPassthrough)
        var composition: AVMutableVideoComposition?
        if !usePassthrough {
            composition = await makeVideoComposition(asset: asset)
        }

        var outputs: [URL] = []
        var failure: String?

        for part in parts {
            if exportBox.isCancelled { break }
            let wantedName = "\(base)-part\(part.index + 1).mp4"
            let outputName = manager.withSecurityAccess {
                DownloadManager.dedupedFilename(wantedName, in: outputDir)
            }
            let output = outputDir.appendingPathComponent(outputName)
            exportLabel = "Exporting part \(part.index + 1) of \(parts.count)…"

            var status = await exportPart(
                asset: asset, part: part, output: output,
                preset: usePassthrough
                    ? AVAssetExportPresetPassthrough
                    : AVAssetExportPresetHighestQuality,
                composition: usePassthrough ? nil : composition,
                partIndex: part.index, partCount: parts.count)

            if status == .failed, usePassthrough, !exportBox.isCancelled {
                // Passthrough refused this file (codec/container combo);
                // retry this and the remaining parts as a re-encode.
                try? FileManager.default.removeItem(at: output)
                usePassthrough = false
                if composition == nil {
                    composition = await makeVideoComposition(asset: asset)
                }
                status = await exportPart(
                    asset: asset, part: part, output: output,
                    preset: AVAssetExportPresetHighestQuality,
                    composition: composition,
                    partIndex: part.index, partCount: parts.count)
            }

            switch status {
            case .completed:
                outputs.append(output)
            case .cancelled:
                try? FileManager.default.removeItem(at: output)
            default:
                try? FileManager.default.removeItem(at: output)
                failure = "Part \(part.index + 1) failed to export."
            }
            if failure != nil || exportBox.isCancelled { break }
        }

        exporting = false
        exportFraction = outputs.count == parts.count ? 1 : exportFraction

        if outputs.isEmpty {
            errorText = exportBox.isCancelled
                ? "Cancelled — no parts were saved."
                : (failure ?? "Export failed.")
            return
        }

        var photosNote = ""
        if wantsPhotos {
            exportLabel = "Saving to Photos…"
            let saved = await savePartsToPhotos(outputs)
            photosNote = saved
                ? " Saved to Photos."
                : " Photos access was denied or import failed, "
                    + "so the parts stayed in Files."
        }

        if exportBox.isCancelled {
            resultText = "Cancelled — \(outputs.count) of \(parts.count) "
                + "parts saved in Split/\(base)/.\(photosNote)"
        } else if let failure {
            errorText = failure + " \(outputs.count) part"
                + (outputs.count == 1 ? "" : "s")
                + " saved in Split/\(base)/.\(photosNote)"
        } else {
            resultText = "Split into \(outputs.count) parts in "
                + "Split/\(base)/.\(photosNote)"
        }
        onDone()
    }

    private func exportPart(asset: AVURLAsset, part: SplitPart,
                            output: URL, preset: String,
                            composition: AVMutableVideoComposition?,
                            partIndex: Int,
                            partCount: Int) async -> AVAssetExportSession.Status {
        guard let session = AVAssetExportSession(
            asset: asset, presetName: preset) else {
            return .failed
        }
        session.outputURL = output
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: part.start, preferredTimescale: 600),
            duration: CMTime(seconds: part.duration, preferredTimescale: 600))
        if let composition {
            session.videoComposition = composition
        }
        exportBox.set(session)
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25,
                                         repeats: true) { _ in
            Task { @MainActor in
                exportFraction = (Double(partIndex)
                    + Double(session.progress)) / Double(partCount)
            }
        }
        await withCheckedContinuation { continuation in
            session.exportAsynchronously {
                continuation.resume()
            }
        }
        timer.invalidate()
        exportFraction = Double(partIndex + 1) / Double(partCount)
        return session.status
    }

    /// Rotation-correct composition for re-encodes: render at the
    /// displayed (transform-applied) size with the track transform baked in.
    private func makeVideoComposition(
        asset: AVURLAsset) async -> AVMutableVideoComposition? {
        let track: AVAssetTrack
        let naturalSize: CGSize
        let transform: CGAffineTransform
        let duration: CMTime
        do {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let first = tracks.first else { return nil }
            track = first
            naturalSize = try await track.load(.naturalSize)
            transform = try await track.load(.preferredTransform)
            duration = try await asset.load(.duration)
        } catch {
            return nil
        }
        let applied = naturalSize.applying(transform)
        let renderSize = CGSize(width: abs(applied.width),
                                height: abs(applied.height))
        guard renderSize.width > 0, renderSize.height > 0 else { return nil }

        let composition = AVMutableVideoComposition()
        composition.renderSize = renderSize
        let frameRate = (try? await track.load(.nominalFrameRate)) ?? 30
        composition.frameDuration = CMTime(
            value: 1, timescale: CMTimeScale(max(1, Int32(frameRate.rounded()))))
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layer = AVMutableVideoCompositionLayerInstruction(
            assetTrack: track)
        layer.setTransform(transform, at: .zero)
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]
        return composition
    }

    private func savePartsToPhotos(_ urls: [URL]) async -> Bool {
        let status = await withCheckedContinuation {
            (continuation: CheckedContinuation<PHAuthorizationStatus, Never>) in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
        guard status == .authorized || status == .limited else {
            return false
        }
        manager.beginAccessForFile()
        return await withCheckedContinuation {
            (continuation: CheckedContinuation<Bool, Never>) in
            PHPhotoLibrary.shared().performChanges {
                for url in urls {
                    PHAssetChangeRequest
                        .creationRequestForAssetFromVideo(atFileURL: url)
                }
            } completionHandler: { success, _ in
                continuation.resume(returning: success)
            }
        }
    }
}
