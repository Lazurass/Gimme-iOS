import SwiftUI
import UIKit
import UniformTypeIdentifiers

private enum TorrentMode: String, CaseIterable {
    case eco = "Eco"
    case smart = "Smart"
    case turbo = "Turbo"
    case adaptive = "Adaptive"

    var caption: String {
        switch self {
        case .eco: return "Eco · 20 peer limit"
        case .smart: return "Smart · 50 peer limit"
        case .turbo: return "Turbo · 80 peer limit"
        case .adaptive: return "Adaptive · 50 peer limit"
        }
    }
}

struct TorrentView: View {
    @EnvironmentObject private var torrents: TorrentManager
    @Environment(\.gimmeAccent) private var accent
    @AppStorage("gimmeTorrentMode") private var modeRaw = TorrentMode.smart.rawValue

    @State private var magnetText = ""
    @State private var showingImporter = false
    @State private var message: String?

    private var mode: TorrentMode {
        TorrentMode(rawValue: modeRaw) ?? .smart
    }

    var body: some View {
        NavigationStack {
            List {
                headerRow(swarmHeader.screenEntrance(delay: 0.00))
                headerRow(importButton.screenEntrance(delay: 0.06))
                headerRow(magnetBar.screenEntrance(delay: 0.12))
                headerRow(noteCard.screenEntrance(delay: 0.18))
                headerRow(downloadsCaption.screenEntrance(delay: 0.24))

                if torrents.records.isEmpty {
                    headerRow(emptyCard)
                }
                ForEach(Array(torrents.records.enumerated()), id: \.element.id) { index, record in
                    TorrentRow(record: record,
                               onToggle: { torrents.togglePaused(record) })
                        .screenEntrance(delay: 0.05 * Double(min(index, 8)))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                torrents.delete(record)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .contextMenu {
                            Button {
                                torrents.togglePaused(record)
                            } label: {
                                Label(record.state.isActive ? "Pause" : "Resume",
                                      systemImage: record.state.isActive
                                        ? "pause.circle" : "play.circle")
                            }
                            if record.savePath != nil {
                                Button(role: .destructive) {
                                    torrents.delete(record, deleteFiles: true)
                                } label: {
                                    Label("Delete + Files", systemImage: "trash.slash")
                                }
                            }
                            if let magnet = record.magnetURI {
                                Button {
                                    UIPasteboard.general.string = magnet
                                } label: {
                                    Label("Copy Magnet Link", systemImage: "doc.on.doc")
                                }
                            }
                            Button(role: .destructive) {
                                torrents.delete(record)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .contentMargins(.bottom, GimmeLayout.tabBarClearance, for: .scrollContent)
            .background(GimmeBackground())
            .navigationTitle("Torrent")
            .onChange(of: modeRaw) { _, _ in torrents.applyMode() }
            .sheet(isPresented: $showingImporter) {
                TorrentFilePicker { url in
                    if let error = torrents.importTorrentFile(at: url) {
                        message = error
                    }
                }
                .ignoresSafeArea()
            }
            .alert("Gimme", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )) {
                Button("OK", role: .cancel) { message = nil }
            } message: {
                Text(message ?? "")
            }
        }
    }

    private func headerRow<Content: View>(_ content: Content) -> some View {
        content
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .selectionDisabled(true)
    }

    private var swarmHeader: some View {
        let total = torrents.records.compactMap(\.downloadSpeed).reduce(0, +)
        let peers = torrents.records.compactMap(\.peerCount).reduce(0, +)
        return VStack(spacing: 4) {
            Text(total > 0 ? Format.speed(total) : "0 KB/s")
                .font(.system(size: 44, weight: .bold)).monospacedDigit()
                .contentTransition(.numericText())
                .animation(.spring(response: 0.4, dampingFraction: 0.85), value: total)
            Text("\(torrents.records.count) torrents · \(peers) peers")
                .font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).padding(.vertical, 8)
    }
    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "globe")
                    .font(.title3)
                    .foregroundStyle(accent)
                    .frame(width: 46, height: 46)
                    .background(accent.opacity(0.16),
                                in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Torrent")
                        .font(.title3.weight(.bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text("BitTorrent downloads")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 8)
            }
            Picker("Mode", selection: $modeRaw) {
                ForEach(TorrentMode.allCases, id: \.self) { option in
                    Text(option.rawValue).tag(option.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .frame(minHeight: 44)
            Text(mode.caption)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(18)
        .gimmeGlass(cornerRadius: 28)
    }

    private var importButton: some View {
        Button {
            showingImporter = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "doc.badge.plus")
                    .fixedSize()
                Text("Import .torrent file")
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 12)
            .padding(.vertical, 16)
            .gimmeGlass(cornerRadius: 24, tint: accent, interactive: true)
            .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var magnetBar: some View {
        HStack(spacing: 10) {
            Button {
                if let pasted = UIPasteboard.general.string {
                    magnetText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    message = "Nothing on the clipboard to paste."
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
            TextField("Paste magnet link", text: $magnetText)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 44)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onSubmit { addMagnet() }
            Button {
                addMagnet()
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
            .accessibilityLabel("Add magnet link")
            .disabled(magnetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .opacity(magnetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
        }
        // Leading 8 (was 16): paste button is 44 wide, so the icon's
        // visual center stays where the static icon sat.
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .gimmeGlass(cornerRadius: 28)
    }

    private func addMagnet() {
        let text = magnetText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if torrents.addMagnet(text) {
            magnetText = ""
        } else {
            message = "That magnet link doesn't look valid. It should start with magnet:?xt=urn:btih:"
        }
    }

    private var noteCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Torrents share pieces with peers during download and stop on completion. iOS can suspend the engine in the background.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("Real engine: trackers + DHT + peer exchange. Finished files land in your download folder.")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .gimmeGlass(cornerRadius: 24)
    }

    private var downloadsCaption: some View {
        HStack {
            Text("DOWNLOADS")
                .font(.subheadline.weight(.semibold))
                .kerning(1.5)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 8)
            Text("\(torrents.records.count)")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
        }
        .padding(.top, 6)
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "tray")
                .font(.system(size: 44))
                .foregroundStyle(accent)
            Text("No torrents yet")
                .font(.headline)
                .multilineTextAlignment(.center)
            Text("Import a .torrent file or paste a magnet link.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .padding(.horizontal, 20)
        .gimmeGlass(cornerRadius: 28)
    }
}

private struct TorrentRow: View {
    let record: TorrentRecord
    let onToggle: () -> Void
    @Environment(\.gimmeAccent) private var accent

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: record.source == "magnet" ? "link.circle" : "doc.circle")
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 4) {
                Text(record.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .minimumScaleFactor(0.8)
                pieceGrid
                if record.state != .completed {
                    ProgressView(value: min(1, max(0, record.progress)))
                        .tint(accent)
                        .frame(height: 4)
                }
            }

            Spacer(minLength: 4)

            Text(record.state.label)
                .font(.caption.weight(.bold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(accent.opacity(0.16), in: Capsule())
                .foregroundStyle(accent)

            Button(action: onToggle) {
                Image(systemName: record.state == .completed
                      ? "checkmark.circle.fill"
                      : record.state.isActive
                        ? "pause.circle.fill" : "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(accent)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .layoutPriority(1)
            .accessibilityLabel(record.state.isActive ? "Pause" : "Resume")
            .disabled(record.state == .completed)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .gimmeCard(cornerRadius: 20)
    }

    private var pieceGrid: some View {
        let blocks = 40
        let filled = Int((min(1, max(0, record.progress)) * Double(blocks)).rounded())
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 20), spacing: 3) {
            ForEach(0..<blocks, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2)
                    .fill(i < filled ? accent : Color.primary.opacity(0.12))
                    .frame(height: 8)
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: filled)
        .accessibilityLabel("\(Int(record.progress * 100)) percent downloaded")
    }

    private var detailText: String {
        if let error = record.errorMessage, record.state == .failed {
            return error
        }
        var parts: [String] = []
        if record.totalSize > 0 {
            let done = record.downloadedBytes ?? Int64(record.progress * Double(record.totalSize))
            parts.append("\(Format.bytes(done)) / \(Format.bytes(record.totalSize))")
            parts.append("\(Int(record.progress * 100))%")
        } else if let status = record.statusText {
            parts.append(status)
        }
        if record.state == .downloading {
            if let speed = record.downloadSpeed, speed > 0 {
                parts.append(Format.speed(speed))
            }
            if let peers = record.peerCount, peers > 0 {
                parts.append(peers == 1 ? "1 peer" : "\(peers) peers")
            }
            if record.totalSize > 0, let status = record.statusText,
               status != "Downloading" {
                parts.append(status)
            }
        }
        if record.fileCount > 1 {
            parts.append("\(record.fileCount) files")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - .torrent document picker

private struct TorrentFilePicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, dismiss: { dismiss() })
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let torrentType = UTType(filenameExtension: "torrent") ?? .data
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [torrentType],
                                                    asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController,
                                context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let dismiss: () -> Void

        init(onPick: @escaping (URL) -> Void, dismiss: @escaping () -> Void) {
            self.onPick = onPick
            self.dismiss = dismiss
        }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            if let url = urls.first {
                onPick(url)
            }
            dismiss()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            dismiss()
        }
    }
}
