import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(\.gimmeAccent) private var accent
    @EnvironmentObject private var manager: DownloadManager
    @ObservedObject var browserTabs: BrowserTabs
    private var browser: BrowserModel { browserTabs.current }
    @AppStorage("gimmeAdBlock") private var adBlock = true
    @AppStorage("gimmeAppearanceV2") private var appearanceRaw = GimmeAppearance.void.rawValue
    @AppStorage("gimmeAppColor") private var appColorRaw = GimmeAppColor.purple.rawValue
    @AppStorage("gimmeColorScheme") private var colorSchemeRaw = "system"
    @StateObject private var keepAlive = KeepAliveManager.shared
    @AppStorage("gimmeThreads") private var threads = 8
    @State private var showingFolderPicker = false
    @State private var showingWifiTransfer = false
    @State private var showingThemes = false
    @AppStorage("gimmeScheduleEnabled") private var scheduleEnabled = false
    @AppStorage("gimmeScheduleStart") private var scheduleStart = 0
    @AppStorage("gimmeScheduleEnd") private var scheduleEnd = 7 * 60
    @AppStorage("gimmeClipboardWatcher") private var clipboardWatcher = true
    @AppStorage("gimmeCleanFilenames") private var cleanFilenames = true
    @AppStorage("gimmeSocialDownloads") private var socialDownloads = true
    @AppStorage("gimmeSaveSocialToPhotos") private var saveSocialToPhotos = true
    @AppStorage("gimmeZipMode") private var zipMode = "stream"
    @AppStorage("gimmeKeepScreenOn") private var keepScreenOn = false

    private func timeBinding(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(
                    bySettingHour: minutes.wrappedValue / 60,
                    minute: minutes.wrappedValue % 60, second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                minutes.wrappedValue = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
                manager.scheduleSettingsChanged()
            })
    }
    @State private var clearedMessage: String?

    private var versionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "Gimme \(version) (\(build))"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    card("paintbrush.fill", "Look", "Color and theme") { lookPage }
                    card("arrow.down.circle.fill", "Downloads", "Speed, limits, schedule") { downloadsPage }
                    card("folder.fill", "Files", manager.downloadFolderDisplayName) { filesPage }
                    card("safari.fill", "Browser", "History and cookies") { browserPage }
                    card("wrench.and.screwdriver.fill", "Tools", "Links, ZIPs, Wi-Fi") { toolsPage }
                    card("bolt.fill", "Power Tools", "Cloud, doctor, RSS, sync") { PowerToolsView() }
                    card("info.circle.fill", "About", versionText) { aboutPage }
                }
                .padding(16)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .background(GimmeBackground())
            .navigationTitle("Settings")
        }
        .sheet(isPresented: $showingWifiTransfer) {
            WifiTransferSheet()
        }
        .sheet(isPresented: $showingFolderPicker) {
            FolderPicker { url in
                if !manager.setCustomFolder(url) {
                    clearedMessage = "Couldn't save that folder. Gimme will keep using the default Downloads folder."
                }
            }
            .ignoresSafeArea()
        }
        .alert("Gimme", isPresented: Binding(
            get: { clearedMessage != nil },
            set: { if !$0 { clearedMessage = nil } }
        )) {
            Button("OK", role: .cancel) { clearedMessage = nil }
        } message: {
            Text(clearedMessage ?? "")
        }
    }

    private func card<Page: View>(_ icon: String, _ title: String, _ detail: String,
                                  @ViewBuilder page: @escaping () -> Page) -> some View {
        NavigationLink {
            page()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .foregroundStyle(accent)
                    .frame(width: 44, height: 44)
                    .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(PressStyle())
        .foregroundStyle(.primary)
    }

    private func page<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        Form { content() }
            .scrollContentBackground(.hidden)
            .background(GimmeBackground())
            .navigationTitle(title)
    }

    private var lookPage: some View {
        page("Look") {
                Section {
                    HStack(spacing: 12) {
                        ForEach(GimmeAppColor.allCases) { option in
                            Button {
                                appColorRaw = option.rawValue
                            } label: {
                                VStack(spacing: 6) {
                                    ZStack {
                                        Circle()
                                            .fill(option.color)
                                            .frame(width: 48, height: 48)
                                        if appColorRaw == option.rawValue {
                                            Circle()
                                                .stroke(Color.white, lineWidth: 3)
                                                .frame(width: 52, height: 52)
                                            Image(systemName: "checkmark")
                                                .font(.body.weight(.bold))
                                                .foregroundStyle(.white)
                                        }
                                    }
                                    .frame(height: 54)
                                    Text(option.label)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.7)
                                        .foregroundStyle(appColorRaw == option.rawValue
                                                         ? Color.primary : Color.secondary)
                                }
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(option.label)
                        }
                    }
                    .padding(18).background(LinearGradient(colors:[accent.opacity(0.45),Color.black],startPoint:.topLeading,endPoint:.bottomTrailing)).clipShape(RoundedRectangle(cornerRadius:24))
                } header: {
                    Text("App Color")
                }

                Section {
                    Button { showingThemes = true } label: {
                        HStack { Label("Themes", systemImage: "paintpalette.fill"); Spacer(); Text(GimmeAppearance(rawValue: appearanceRaw)?.label ?? "Void").foregroundStyle(.secondary); Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
                    }
                    .sheet(isPresented: $showingThemes) {
                        NavigationStack {
                            ScrollView {
                                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 14) {
                                    ForEach(GimmeAppearance.allCases) { option in
                                        Button { appearanceRaw = option.rawValue; showingThemes = false } label: {
                                            VStack(alignment: .leading, spacing: 8) {
                                                ZStack(alignment: .bottomLeading) {
                                                    RoundedRectangle(cornerRadius: option.theme?.radius ?? 16).fill(option.theme?.background ?? Color.black).frame(height: 92)
                                                    VStack(alignment: .leading, spacing: 5) {
                                                        Capsule().fill(option.theme?.accent ?? accent).frame(width: 54, height: 7)
                                                        Capsule().fill((option.theme?.accent ?? accent).opacity(0.35)).frame(width: 82, height: 7)
                                                        HStack(spacing: 5) { ForEach(0..<4, id: \.self) { _ in Circle().fill(option.theme?.accent ?? accent).frame(width: 12, height: 12) } }
                                                    }.padding(12)
                                                }
                                                HStack { Text(option.label).font(.subheadline.weight(.semibold)).foregroundStyle(option.colorScheme == .light ? Color.black : Color.white); Spacer(); if appearanceRaw == option.rawValue { Image(systemName: "checkmark.circle.fill").foregroundStyle(accent) } }
                                            }.padding(10).background(option.theme?.card ?? Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: option.theme?.radius ?? 16))
                                        }.buttonStyle(.plain)
                                    }
                                }.padding()
                            }.navigationTitle("Themes")
                        }
                    }
                } header: {
                    Text("Appearance")
                }

                Section {
                    Toggle("Keep screen on", isOn: $keepScreenOn)
                        .onChange(of: keepScreenOn) { _, v in UIApplication.shared.isIdleTimerDisabled = v }
                } header: {
                    Text("Screen")
                }
        }
    }

    private var downloadsPage: some View {
        page("Downloads") {
                Section {

                    Toggle("Allow cellular downloads", isOn: $manager.allowCellular)
                        .tint(accent)
                    Stepper(value: $manager.maxSimultaneous, in: 1...5) {
                        Text("Max simultaneous: \(manager.maxSimultaneous)")
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    Toggle("Notify when downloads finish", isOn: $manager.notificationsEnabled)
                        .tint(accent)
                } header: {
                    Text("Downloads")
                }

                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Simultaneous connections per file")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                        Picker("Connections", selection: $threads) {
                            Text("Auto").tag(0)
                            Text("1").tag(1)
                            Text("2").tag(2)
                            Text("4").tag(4)
                            Text("8").tag(8)
                            Text("16").tag(16)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: threads) { _, _ in manager.applyConnectionsLive() }
                        Divider()
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.clockwise")
                                .foregroundStyle(accent)
                                .fixedSize()
                            Text("Configuration")
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            Spacer(minLength: 8)
                            Text(threads == 0 ? "Auto" : "\(threads) threads")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(1)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Download Engine")
                }

                Section {
                    Toggle("Only download during window", isOn: $scheduleEnabled)
                        .tint(accent)
                        .onChange(of: scheduleEnabled) { _, _ in
                            manager.scheduleSettingsChanged()
                        }
                    if scheduleEnabled {
                        DatePicker("Start", selection: timeBinding($scheduleStart),
                                   displayedComponents: .hourAndMinute)
                        DatePicker("End", selection: timeBinding($scheduleEnd),
                                   displayedComponents: .hourAndMinute)
                    }
                } header: {
                    Text("Scheduler")
                }

                Section {
                    Toggle("Keep Gimme awake in background", isOn: $keepAlive.enabled)
                        .tint(accent)
                    LabeledContent {
                        Text(keepAlive.statusText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .minimumScaleFactor(0.8)
                    } label: {
                        Text("Status")
                    }
                    if keepAlive.isDenied {
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Label("Open iOS Settings", systemImage: "gearshape")
                        }
                    }
                } header: {
                    Text("Background keep-alive")
                }
        }
    }

    private var filesPage: some View {
        page("Files") {
                Section {
                    LabeledContent {
                        Text(manager.downloadFolderDisplayName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } label: {
                        Text("Download folder")
                    }
                    Button {
                        showingFolderPicker = true
                    } label: {
                        Label("Choose folder…", systemImage: "folder")
                    }
                    Button(role: .destructive) {
                        manager.resetCustomFolder()
                    } label: {
                        Label("Reset to default", systemImage: "arrow.counterclockwise")
                    }
                    .disabled(!manager.isCustomFolder)
                } header: {
                    Text("Download folder")
                }

                Section {
                    LabeledContent {
                        Text(Format.bytes(manager.downloadsFolderSize()))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    } label: {
                        Text("Downloads")
                    }
                    LabeledContent {
                        Text(Format.bytes(manager.freeSpace()))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    } label: {
                        Text("Free space")
                    }
                } header: {
                    Text("Storage")
                }
        }
    }

    private var browserPage: some View {
        page("Browser") {
                Section("Browser") {
                    Toggle("Ad blocker", isOn: $adBlock)
                        .tint(accent)
                        .onChange(of: adBlock) { _, _ in browserTabs.applyAdBlocker() }
                    Text("Blocks ad and tracker hosts in every browser tab.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(role: .destructive) {
                        browser.clearCookiesAndCache {
                            clearedMessage = "Cookies and cache cleared. You'll be logged out of sites in Gimme's browser."
                        }
                    } label: {
                        Label("Clear Cookies & Cache", systemImage: "trash")
                    }
                    Button(role: .destructive) {
                        browser.clearHistory()
                        clearedMessage = "History cleared."
                    } label: {
                        Label("Clear History", systemImage: "clock")
                    }
                }
        }
    }

    private var toolsPage: some View {
        page("Tools") {
                Section {
                    Picker("ZIP downloads", selection: $zipMode) {
                        Text("Stream-extract (never store the ZIP)")
                            .tag("stream")
                        Text("Download, extract, delete ZIP")
                            .tag("extractDelete")
                        Text("Normal ZIP download")
                            .tag("normal")
                    }
                    .tint(accent)
                    Toggle("Watch clipboard for links", isOn: $clipboardWatcher)
                        .tint(accent)
                    Toggle("Clean filenames", isOn: $cleanFilenames)
                        .tint(accent)
                    Toggle("Social downloads (YouTube, TikTok, IG, X, Facebook, Spotify)", isOn: $socialDownloads)
                        .tint(accent)
                    Toggle("Save social downloads to Photos", isOn: $saveSocialToPhotos)
                        .tint(accent)
                        .disabled(!socialDownloads)
                    Button {
                        showingWifiTransfer = true
                    } label: {
                        Label("Wi-Fi Transfer", systemImage: "wifi")
                    }
                } header: {
                    Text("Tools")
                }
        }
    }

    private var aboutPage: some View {
        page("About") {
                Section("About") {
                    Link(destination: URL(string: "https://github.com/Lazurass")!) {
                        HStack(spacing: 12) {
                            AsyncImage(url: URL(string: "https://github.com/Lazurass.png")) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                Image(systemName: "person.crop.circle.fill")
                                    .resizable().scaledToFit()
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 44, height: 44)
                            .clipShape(Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Lazurass")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text("github.com/Lazurass")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            AsyncImage(url: URL(string: "https://github.githubassets.com/images/modules/logos_page/GitHub-Mark.png")) { image in
                                image.resizable().scaledToFit()
                            } placeholder: {
                                Image(systemName: "chevron.right")
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 28, height: 28)
                            .background(Color.white, in: Circle())
                            .fixedSize()
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    LabeledContent {
                        Text(versionText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    } label: {
                        Text("Version")
                    }
                }
                Section("Feedback And Support") {
                    Link(destination: URL(string: "https://discord.com/users/1130475923184033792")!) {
                        HStack(spacing: 12) {
                            Image(systemName: "bubble.left.and.bubble.right.fill")
                                .foregroundStyle(accent)
                                .frame(width: 44, height: 44)
                                .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 13))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Discord").font(.headline).foregroundStyle(.primary)
                                Text("Feedback and support").font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                }
                Section {
                    Text("Gimme downloads direct file links in the background, even if you leave the app. DRM and blob streams (Netflix, Spotify, etc.) can't be grabbed.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
        }
    }
}


// MARK: - Folder picker

/// UIDocumentPickerViewController for choosing the download folder.
/// The picked URL is security-scoped; DownloadManager stores a bookmark.
struct FolderPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, dismiss: { dismiss() })
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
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
