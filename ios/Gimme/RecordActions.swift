import SwiftUI
import UIKit

/// "Start after…" and "Update link" for a download's menu.
struct OrderAndLinkMenu: View {
    let record: DownloadRecord
    let onUpdateLink: () -> Void
    @EnvironmentObject private var manager: DownloadManager

    var body: some View {
        if record.state != .completed {
            Menu {
                ForEach(manager.canFollow(record)) { other in
                    Button(other.filename) { manager.setStart(record, after: other) }
                }
                if record.afterID != nil {
                    Button("Don't wait") { manager.setStart(record, after: nil) }
                }
            } label: {
                Label("Start after…", systemImage: "list.number")
            }
        }
        if record.state == .paused || record.state == .failed {
            Button("Update link", systemImage: "link.badge.plus", action: onUpdateLink)
        }
    }
}

extension View {
    /// Alert that asks for a fresh link, prefilled from the clipboard.
    func updateLinkAlert(_ record: Binding<DownloadRecord?>, text: Binding<String>,
                         manager: DownloadManager) -> some View {
        alert("Update link", isPresented: Binding(
            get: { record.wrappedValue != nil },
            set: { if !$0 { record.wrappedValue = nil } })) {
            TextField("New link", text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Continue") {
                if let item = record.wrappedValue {
                    _ = manager.updateLink(item, to: text.wrappedValue)
                }
            }
        } message: {
            Text("Paste a new link to the same file.")
        }
    }
}

/// The clipboard text if it is a web link, else empty.
func copiedWebLink() -> String {
    let text = UIPasteboard.general.string ?? ""
    return text.lowercased().hasPrefix("http") ? text : ""
}
