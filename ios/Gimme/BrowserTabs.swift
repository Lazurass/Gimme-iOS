import SwiftUI

/// The open browser tabs. Tabs last until the app is closed.
final class BrowserTabs: ObservableObject {
    static let limit = 8

    @Published private(set) var tabs: [BrowserModel] = []
    @Published private(set) var currentIndex = 0

    var downloadHandler: ((URL, [String: String], String?) -> Void)? {
        didSet { tabs.forEach { $0.downloadHandler = downloadHandler } }
    }
    var completedDownloadHandler: ((URL, String) -> Void)? {
        didSet { tabs.forEach { $0.completedDownloadHandler = completedDownloadHandler } }
    }
    var magnetHandler: ((String) -> Void)? {
        didSet { tabs.forEach { $0.magnetHandler = magnetHandler } }
    }

    var current: BrowserModel { tabs[currentIndex] }

    func capturePreviews() {
        for model in tabs { model.captureTabPreview() }
    }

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
        model.completedDownloadHandler = completedDownloadHandler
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

    private let columns = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(tabs.tabs, id: \.tabID) { model in
                        tabCard(model)
                    }
                    if tabs.tabs.count < BrowserTabs.limit {
                        Button {
                            tabs.newTab()
                            dismiss()
                        } label: {
                            VStack(spacing: 12) {
                                Image(systemName: "plus")
                                    .font(.system(size: 28, weight: .medium))
                                Text("New tab").font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(accent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 150)
                            .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
                            .overlay(RoundedRectangle(cornerRadius: 20).stroke(accent.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [6, 4])))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            .background(GimmeBackground())
            .navigationTitle("Tabs · \(tabs.tabs.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { tabs.capturePreviews() }
        }
    }

    private func tabCard(_ model: BrowserModel) -> some View {
        Button {
            tabs.select(model)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let preview = model.tabPreview {
                            Image(uiImage: preview)
                                .resizable()
                                .scaledToFill()
                        } else {
                            RoundedRectangle(cornerRadius: 0)
                                .fill(Color.primary.opacity(0.06))
                                .overlay {
                                    Image(systemName: model.currentURL == nil ? "plus" : "globe")
                                        .font(.system(size: 30, weight: .light))
                                        .foregroundStyle(accent.opacity(0.7))
                                }
                        }
                    }
                    .frame(height: 112)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    Button {
                        withAnimation(.snappy(duration: 0.22)) { tabs.close(model) }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.primary)
                            .frame(width: 27, height: 27)
                            .background(.regularMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(8)
                    .accessibilityLabel("Close tab")
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.pageTitle.isEmpty ? "New tab" : model.pageTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                    Text(model.currentURL?.host ?? "Start page")
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.035))
            }
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(model === tabs.current ? accent : Color.primary.opacity(0.09),
                            lineWidth: model === tabs.current ? 2 : 1)
            }
        }
        .buttonStyle(.plain)
    }
}
