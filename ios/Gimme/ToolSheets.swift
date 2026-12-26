import AVFoundation
import CryptoKit
import SwiftUI
import UIKit

// MARK: - Archive extraction sheet

struct ExtractSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gimmeAccent) private var accent
    let url: URL
    var onDone: () -> Void = {}

    @State private var fraction: Double?
    @State private var label = "Preparing…"
    @State private var resultText: String?
    @State private var errorText: String?
    @State private var control = ArchiveExtractControl()
    @State private var started = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Image(systemName: "archivebox")
                    .font(.system(size: 44))
                    .foregroundStyle(accent)
                Text(url.lastPathComponent)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if let resultText {
                    Text(resultText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button {
                        dismiss()
                    } label: {
                        Text("Done")
                            .frame(minWidth: 88, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                } else if let errorText {
                    Text(errorText)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                    Button {
                        dismiss()
                    } label: {
                        Text("Close")
                            .frame(minWidth: 88, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                } else {
                    if let fraction {
                        ProgressView(value: fraction).tint(accent)
                    } else {
                        ProgressView().tint(accent)
                    }
                    Text(label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Button(role: .destructive) {
                        control.cancel()
                    } label: {
                        Text("Cancel")
                            .frame(minWidth: 88, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
            }
            .padding(24)
            .navigationTitle("Extract")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(resultText == nil && errorText == nil)
            .onAppear { start() }
        }
        .presentationDetents([.medium])
    }

    private func start() {
        guard !started else { return }
        started = true
        DownloadManager.shared.beginAccessForFile()
        let control = self.control
        let archive = url
        Task.detached(priority: .userInitiated) {
            do {
                let result = try ArchiveExtractor.extract(
                    archive: archive, control: control) { fraction, label in
                    DispatchQueue.main.async {
                        self.fraction = fraction
                        self.label = label
                    }
                }
                await MainActor.run {
                    resultText = "\(result.format.rawValue) extracted: "
                        + "\(result.fileCount) file\(result.fileCount == 1 ? "" : "s") "
                        + "into “\(result.destination.lastPathComponent)”."
                    onDone()
                }
            } catch {
                await MainActor.run {
                    errorText = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Checksum sheet

struct ChecksumSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gimmeAccent) private var accent
    let url: URL
    let filename: String
    var onHash: (String) -> Void = { _ in }

    @State private var sha256: String?
    @State private var md5: String?
    @State private var progress: Double = 0
    @State private var errorText: String?
    @State private var expected = ""
    @State private var started = false

    private var matchState: Bool? {
        let clean = expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return nil }
        if clean == sha256?.lowercased() || clean == md5?.lowercased() { return true }
        // Only call it a mismatch once a full-length hash is pasted.
        if clean.count == 64 || clean.count == 32 { return false }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(filename) {
                    if let errorText {
                        Text(errorText).foregroundStyle(.red)
                    } else if sha256 == nil {
                        ProgressView(value: progress).tint(accent)
                        Text("Hashing… \(Int(progress * 100))%")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        hashRow(title: "SHA-256", value: sha256 ?? "")
                        hashRow(title: "MD5", value: md5 ?? "")
                    }
                }
                Section("Compare") {
                    TextField("Paste expected SHA-256 or MD5", text: $expected)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption.monospaced())
                    if let matchState {
                        Label(matchState ? "Match" : "Mismatch",
                              systemImage: matchState
                                ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(matchState ? .green : .red)
                    }
                }
            }
            .navigationTitle("Verify Checksum")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { start() }
        }
    }

    private func hashRow(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    UIPasteboard.general.string = value
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .font(.caption)
                        .frame(minWidth: 44, minHeight: 44,
                               alignment: .trailing)
                        .contentShape(Rectangle())
                }
            }
            Text(value)
                .font(.caption.monospaced())
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    private func start() {
        guard !started else { return }
        started = true
        DownloadManager.shared.beginAccessForFile()
        let fileURL = url
        Task.detached(priority: .userInitiated) {
            do {
                let handle = try FileHandle(forReadingFrom: fileURL)
                defer { try? handle.close() }
                let total = max(1, ArchiveExtractor.fileSize(fileURL))
                var read: Int64 = 0
                var sha = SHA256()
                var md5Hasher = Insecure.MD5()
                while true {
                    let chunk = handle.readData(ofLength: 1024 * 1024)
                    if chunk.isEmpty { break }
                    sha.update(data: chunk)
                    md5Hasher.update(data: chunk)
                    read += Int64(chunk.count)
                    let fraction = Double(read) / Double(total)
                    await MainActor.run { progress = fraction }
                }
                let shaHex = sha.finalize().map { String(format: "%02x", $0) }.joined()
                let md5Hex = md5Hasher.finalize().map { String(format: "%02x", $0) }.joined()
                await MainActor.run {
                    sha256 = shaHex
                    md5 = md5Hex
                    onHash(shaHex)
                }
            } catch {
                await MainActor.run { errorText = error.localizedDescription }
            }
        }
    }
}

// MARK: - Audio extraction sheet (video -> .m4a)

struct AudioExtractSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gimmeAccent) private var accent
    @EnvironmentObject private var manager: DownloadManager
    let url: URL
    let filename: String
    var onDone: () -> Void = {}

    @State private var progress: Double = 0
    @State private var resultText: String?
    @State private var errorText: String?
    @State private var started = false
    @State private var exportSession: AVAssetExportSession?

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Image(systemName: "waveform")
                    .font(.system(size: 44))
                    .foregroundStyle(accent)
                Text(filename)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if let resultText {
                    Text(resultText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button {
                        dismiss()
                    } label: {
                        Text("Done")
                            .frame(minWidth: 88, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                } else if let errorText {
                    Text(errorText)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                    Button {
                        dismiss()
                    } label: {
                        Text("Close")
                            .frame(minWidth: 88, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                } else {
                    ProgressView(value: progress).tint(accent)
                    Text("Extracting audio (.m4a)… \(Int(progress * 100))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(role: .destructive) {
                        exportSession?.cancelExport()
                    } label: {
                        Text("Cancel")
                            .frame(minWidth: 88, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(exportSession == nil)
                }
            }
            .padding(24)
            .navigationTitle("Extract Audio")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(resultText == nil && errorText == nil)
            .onAppear { start() }
        }
        .presentationDetents([.medium])
    }

    private func start() {
        guard !started else { return }
        started = true
        manager.beginAccessForFile()
        let source = url
        let folder = manager.currentDownloadFolderURL()
        let base = (filename as NSString).deletingPathExtension
        Task {
            do {
                let asset = AVURLAsset(url: source)
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                guard !audioTracks.isEmpty else {
                    errorText = "This video has no audio track."
                    return
                }
                guard let session = AVAssetExportSession(
                    asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                    errorText = "Audio export isn't available for this file."
                    return
                }
                let outputName = manager.withSecurityAccess {
                    DownloadManager.dedupedFilename(base + ".m4a", in: folder)
                }
                let output = folder.appendingPathComponent(outputName)
                exportSession = session
                session.outputURL = output
                session.outputFileType = .m4a
                let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
                    Task { @MainActor in progress = Double(session.progress) }
                }
                await withCheckedContinuation { continuation in
                    session.exportAsynchronously {
                        continuation.resume()
                    }
                }
                timer.invalidate()
                if session.status == .completed {
                    progress = 1
                    resultText = "Saved “\(outputName)” to \(manager.savedInText)."
                    onDone()
                } else {
                    try? FileManager.default.removeItem(at: output)
                    errorText = session.status == .cancelled
                        ? "Cancelled."
                        : (session.error?.localizedDescription
                            ?? "Audio extraction failed.")
                }
                exportSession = nil
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}
