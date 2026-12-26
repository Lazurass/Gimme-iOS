import PDFKit
import SwiftUI
import UIKit

/// PDFKit tools: split, extract page range, rotate, re-save, extract text,
/// merge with other PDFs from the download folder. Outputs land in the
/// current download folder. (PDFKit has no real compression, so "Re-save"
/// is labelled honestly.)
struct PDFToolsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gimmeAccent) private var accent
    @EnvironmentObject private var manager: DownloadManager
    let url: URL
    let filename: String
    var onDone: () -> Void = {}

    @State private var document: PDFDocument?
    @State private var rangeText = ""
    @State private var mergeCandidates: [URL] = []
    @State private var mergeSelection: Set<String> = []
    @State private var busy = false
    @State private var message: String?
    @State private var errorText: String?

    private var pageCount: Int { document?.pageCount ?? 0 }
    private var base: String { (filename as NSString).deletingPathExtension }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Image(systemName: "doc.richtext")
                            .font(.title2)
                            .foregroundStyle(accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(filename)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(2)
                                .truncationMode(.middle)
                            Text("\(pageCount) page\(pageCount == 1 ? "" : "s") · \(Format.bytes(ArchiveExtractor.fileSize(url)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let document, pageCount > 0 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(0..<min(pageCount, 12), id: \.self) { index in
                                    if let page = document.page(at: index) {
                                        Image(uiImage: page.thumbnail(
                                            of: CGSize(width: 72, height: 96),
                                            for: .mediaBox))
                                            .resizable()
                                            .scaledToFit()
                                            .frame(width: 54, height: 72)
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 6)
                                                    .stroke(Color.primary.opacity(0.15))
                                                    .allowsHitTesting(false))
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section("Split & extract") {
                    actionButton("Split into pages", icon: "doc.on.doc") { split() }
                    HStack {
                        TextField("Pages e.g. 1-3,5", text: $rangeText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button {
                            extractRange()
                        } label: {
                            Text("Extract")
                                .padding(.horizontal, 8)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .disabled(rangeText
                            .trimmingCharacters(in: .whitespaces).isEmpty
                            || busy || document == nil)
                    }
                }

                Section("Transform") {
                    actionButton("Rotate all pages 90°", icon: "rotate.right") { rotate() }
                    actionButton("Re-save copy", icon: "arrow.triangle.2.circlepath") { resave() }
                    actionButton("Extract text (.txt)", icon: "text.document") { extractText() }
                }

                if !mergeCandidates.isEmpty {
                    Section("Merge with (this PDF first)") {
                        ForEach(mergeCandidates, id: \.path) { candidate in
                            Button {
                                if mergeSelection.contains(candidate.path) {
                                    mergeSelection.remove(candidate.path)
                                } else {
                                    mergeSelection.insert(candidate.path)
                                }
                            } label: {
                                HStack {
                                    Image(systemName: mergeSelection.contains(candidate.path)
                                          ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(accent)
                                    Text(candidate.lastPathComponent)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 8)
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .disabled(busy)
                        }
                        actionButton("Merge selected", icon: "doc.badge.plus") { merge() }
                            .disabled(mergeSelection.isEmpty || busy)
                    }
                }

                if busy {
                    Section { ProgressView().tint(accent) }
                }
                if let message {
                    Section { Text(message).foregroundStyle(.secondary) }
                }
                if let errorText {
                    Section { Text(errorText).foregroundStyle(.red) }
                }
            }
            .navigationTitle("PDF Tools")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { load() }
        }
    }

    private func actionButton(_ title: String, icon: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity, minHeight: 44,
                       alignment: .leading)
                .contentShape(Rectangle())
        }
        .disabled(busy || document == nil)
    }

    private func load() {
        manager.beginAccessForFile()
        document = PDFDocument(url: url)
        if document == nil {
            errorText = "This PDF could not be opened (it may be password-protected)."
        }
        mergeCandidates = manager.scanCurrentFolder()
            .map { $0.url }
            .filter {
                $0.pathExtension.lowercased() == "pdf"
                    && $0.standardizedFileURL.path != url.standardizedFileURL.path
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: Output helpers

    private func outputURL(_ name: String) -> URL {
        let folder = manager.currentDownloadFolderURL()
        let deduped = manager.withSecurityAccess {
            DownloadManager.dedupedFilename(name, in: folder)
        }
        return folder.appendingPathComponent(deduped)
    }

    private func run(_ work: @escaping () throws -> String) {
        busy = true
        message = nil
        errorText = nil
        manager.beginAccessForFile()
        Task.detached(priority: .userInitiated) {
            do {
                let text = try work()
                await MainActor.run {
                    busy = false
                    message = text
                    onDone()
                }
            } catch {
                await MainActor.run {
                    busy = false
                    errorText = error.localizedDescription
                }
            }
        }
    }

    private func write(_ document: PDFDocument, to url: URL) throws {
        guard document.write(to: url) else {
            throw ArchiveError.corrupt("PDF could not be written")
        }
    }

    // MARK: Actions

    private func split() {
        guard let document else { return }
        let folderName = base + "-pages"
        run {
            let folder = self.outputURL(folderName)
            try FileManager.default.createDirectory(at: folder,
                                                    withIntermediateDirectories: true)
            for index in 0..<document.pageCount {
                guard let page = document.page(at: index) else { continue }
                let single = PDFDocument()
                single.insert(page, at: 0)
                try self.write(single, to: folder.appendingPathComponent(
                    String(format: "%@-page-%03d.pdf", self.base, index + 1)))
            }
            return "Split into \(document.pageCount) pages in “\(folder.lastPathComponent)”."
        }
    }

    private func extractRange() {
        guard let document else { return }
        let pages = Self.parseRange(rangeText, pageCount: pageCount)
        guard !pages.isEmpty else {
            errorText = "Enter pages like 1-3,5 (this PDF has \(pageCount) pages)."
            return
        }
        run {
            let output = PDFDocument()
            for pageNumber in pages {
                if let page = document.page(at: pageNumber - 1) {
                    output.insert(page, at: output.pageCount)
                }
            }
            let dest = self.outputURL(self.base + "-extracted.pdf")
            try self.write(output, to: dest)
            return "Saved \(pages.count) page\(pages.count == 1 ? "" : "s") as “\(dest.lastPathComponent)”."
        }
    }

    private func rotate() {
        guard let document else { return }
        run {
            // Work on a copy so the original file is untouched.
            guard let copy = PDFDocument(data: document.dataRepresentation() ?? Data())
            else { throw ArchiveError.corrupt("PDF could not be copied") }
            for index in 0..<copy.pageCount {
                if let page = copy.page(at: index) {
                    page.rotation = (page.rotation + 90) % 360
                }
            }
            let dest = self.outputURL(self.base + "-rotated.pdf")
            try self.write(copy, to: dest)
            return "Saved rotated copy as “\(dest.lastPathComponent)”."
        }
    }

    private func resave() {
        guard let document else { return }
        run {
            let dest = self.outputURL(self.base + "-resaved.pdf")
            try self.write(document, to: dest)
            return "Re-saved as “\(dest.lastPathComponent)” (PDFKit re-save; not true compression)."
        }
    }

    private func extractText() {
        guard let document else { return }
        run {
            var text = ""
            for index in 0..<document.pageCount {
                if let pageText = document.page(at: index)?.string {
                    text += pageText + "\n\n"
                }
            }
            let dest = self.outputURL(self.base + ".txt")
            try text.write(to: dest, atomically: true, encoding: .utf8)
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "No extractable text found (scanned images need OCR); saved empty “\(dest.lastPathComponent)”."
                : "Saved text as “\(dest.lastPathComponent)”."
        }
    }

    private func merge() {
        guard let document else { return }
        let selected = mergeCandidates.filter { mergeSelection.contains($0.path) }
        run {
            let output = PDFDocument()
            for index in 0..<document.pageCount {
                if let page = document.page(at: index) {
                    output.insert(page, at: output.pageCount)
                }
            }
            for candidate in selected {
                guard let other = PDFDocument(url: candidate) else { continue }
                for index in 0..<other.pageCount {
                    if let page = other.page(at: index) {
                        output.insert(page, at: output.pageCount)
                    }
                }
            }
            let dest = self.outputURL(self.base + "-merged.pdf")
            try self.write(output, to: dest)
            return "Merged \(selected.count + 1) PDFs (\(output.pageCount) pages) as “\(dest.lastPathComponent)”."
        }
    }

    static func parseRange(_ text: String, pageCount: Int) -> [Int] {
        var pages: [Int] = []
        for part in text.split(separator: ",") {
            let piece = part.trimmingCharacters(in: .whitespaces)
            if piece.contains("-") {
                let bounds = piece.split(separator: "-")
                guard bounds.count == 2,
                      let low = Int(bounds[0].trimmingCharacters(in: .whitespaces)),
                      let high = Int(bounds[1].trimmingCharacters(in: .whitespaces)),
                      low <= high else { continue }
                for page in low...high where page >= 1 && page <= pageCount {
                    if !pages.contains(page) { pages.append(page) }
                }
            } else if let page = Int(piece), page >= 1, page <= pageCount,
                      !pages.contains(page) {
                pages.append(page)
            }
        }
        return pages
    }
}
