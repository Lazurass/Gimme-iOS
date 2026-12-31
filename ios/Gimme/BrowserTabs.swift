import SwiftUI

/// The open browser tabs. Tabs last until the app is closed.
final class BrowserTabs: ObservableObject {
    static let limit = 8

    @Published private(set) var tabs: [BrowserModel] = []
    @Published private(set) var currentIndex = 0

    var downloadHandler: ((URL, [String: String]) -> Void)? {
        didSet { tabs.forEach { $0.downloadHandler = downloadHandler } }
    }
    var magnetHandler: ((String) -> Void)? {
        didSet { tabs.forEach { $0.magnetHandler = magnetHandler } }
    }

    var current: BrowserModel { tabs[currentIndex] }

    init() { newTab() }

    func newTab(url: URL? = nil) {
        guard tabs.count < Self.limit else {
            current.alertMessage = "Close a tab first (\(Self.limit) is the most)."
            return
        }
        let model = makeTab()
        if let url { model.load(url: url) }
        tabs.append(model)
        currentIndex = tabs.count - 1
    }

    func applyAdBlocker() {
        for tab in tabs where tab !== current {
            AdBlocker.apply(to: tab.webView)
        }
        // Reload only after the rule list is compiled and attached,
        // otherwise the page loads before blocking is active.
        AdBlocker.apply(to: current.webView) { [weak self] in
            if self?.current.currentURL != nil { self?.current.reload() }
        }
    }

    private func makeTab() -> BrowserModel {
        let model = BrowserModel()
        model.downloadHandler = downloadHandler
        model.magnetHandler = magnetHandler
        model.openInNewTab = { [weak self] in self?.newTab(url: $0) }
        return model
    }

    func select(_ model: BrowserModel) {
        guard let index = tabs.firstIndex(where: { $0 === model }) else { return }
        model.refreshLists()
        currentIndex = index
    }

    func close(_ model: BrowserModel) {
        guard let index = tabs.firstIndex(where: { $0 === model }) else { return }
        model.webView.stopLoading()
        if tabs.count == 1 {
            // Swap in the new tab in one step: the list is never empty.
            tabs = [makeTab()]
            currentIndex = 0
            return
        }
        let selected = current
        tabs.remove(at: index)
        currentIndex = tabs.firstIndex(where: { $0 === selected }) ?? min(index, tabs.count - 1)
        current.refreshLists()
    }
}

struct TabsSheet: View {
    @ObservedObject var tabs: BrowserTabs
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gimmeAccent) private var accent

    var body: some View {
        NavigationStack {
            List {
                ForEach(tabs.tabs, id: \.tabID) { model in
                    HStack(spacing: 12) {
                        Button {
                            tabs.select(model)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: model === tabs.current ? "checkmark.circle.fill" : "globe")
                                    .foregroundStyle(accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(model.pageTitle.isEmpty ? "New tab" : model.pageTitle).lineLimit(1)
                                    Text(model.currentURL?.host ?? "Start page")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .foregroundStyle(.primary)
                        Button { tabs.close(model) } label: { Image(systemName: "xmark") }
                            .accessibilityLabel("Close tab")
                    }
                    .buttonStyle(.borderless)
                }
            }
            .navigationTitle("Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("New tab", systemImage: "plus") {
                        tabs.newTab()
                        dismiss()
                    }
                    .disabled(tabs.tabs.count >= BrowserTabs.limit)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
