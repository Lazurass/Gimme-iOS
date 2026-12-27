import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(\.gimmeAccent) private var accent
    @EnvironmentObject private var manager: DownloadManager
    let browser: BrowserModel
    @AppStorage("gimmeAppearanceV2") private var appearanceRaw = GimmeAppearance.liquidGlass.rawValue
    @AppStorage("gimmeAppColor") private var appColorRaw = GimmeAppColor.purple.rawValue
    @AppStorage("gimmeColorScheme") private var colorSchemeRaw = "system"
    @AppStorage("gimmeTheme") private var themeRaw = GimmeTheme.none.rawValue
    @StateObject private var keepAlive = KeepAliveManager.shared
    @AppStorage("gimmeThreads") private var threads = 4
    @State private var showingFolderPicker = false
    @State private var showingWifiTransfer = false
    @AppStorage("gimmeScheduleEnabled") private var scheduleEnabled = false
    @AppStorage("gimmeScheduleStart") private var scheduleStart = 0
    @AppStorage("gimmeScheduleEnd") private var scheduleEnd = 7 * 60
    @AppStorage("gimmeClipboardWatcher") private var clipboardWatcher = true
    @AppStorage("gimmeCleanFilenames") private var cleanFilenames = true
    @AppStorage("gimmeSocialDownloads") private var socialDownloads = true
    @AppStorage("gimmeSaveSocialToPhotos") private var saveSocialToPhotos = true
    @AppStorage("gimmeZipMode") private var zipMode = "stream"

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
            Form {
                Section {
                    HStack(spacing: 0) {
                        ForEach(GimmeAppColor.allCases) { option in
                            Button {
                                appColorRaw = option.rawValue
                            } label: {
                                VStack(spacing: 7) {
                                    ZStack {
                                        Circle()
                                            .fill(option.color)
                                            .frame(width: 46, height: 46)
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
                    .padding(.vertical, 6)
                } header: {
                    Text("App Color")
                }


                Section {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 12)], spacing: 14) {
                        ForEach(GimmeTheme.allCases) { theme in
                            Button {
                                themeRaw = theme.rawValue
                            } label: {
                                VStack(spacing: 6) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 16)
                                            .fill(LinearGradient(colors: theme.tileColors,
                                                                 startPoint: .topLeading,
                                                                 endPoint: .bottomTrailing))
                                            .frame(width: 58, height: 58)
                                        Image(systemName: theme.symbol)
                                            .font(.title2.weight(.bold))
                                            .foregroundStyle(.white)
                                            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                                        if themeRaw == theme.rawValue {
                                            RoundedRectangle(cornerRadius: 16)
                                                .stroke(Color.white, lineWidth: 3)
                                                .frame(width: 58, height: 58)
                                        }
                                    }
                                    Text(theme.label)
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.7)
                                        .foregroundStyle(themeRaw == theme.rawValue
                                                         ? Color.primary : Color.secondary)
                                }
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(theme.label)
                        }
                    }
                    .padding(.vertical, 6)
                } header: {
                    Text("Themes")
                } footer: {
                    Text("Pick a game: its colors take over the whole app. Gimme = back to your App Color below.")
                }

                Section {
                    Picker("Color scheme", selection: $colorSchemeRaw) {
                        Text("Dark").tag("dark")
                        Text("Light").tag("light")
                        Text("System").tag("system")
                    }
                    .pickerStyle(.segmented)
                    Picker("Style", selection: $appearanceRaw) {
                        ForEach(GimmeAppearance.allCases) { option in
                            Text(option.label).tag(option.rawValue)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Appearance")
                } footer: {
                    Text("Style picks the surfaces: Liquid Glass (real Liquid Glass on iOS 26, frosted fallback before that), Dark, Light, or Purple solid surfaces. Dark/Light styles force their color scheme; Liquid Glass and Purple follow the Dark/Light/System choice above.")
                }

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
                } footer: {
                    Text("Cellular applies to downloads started after you change it. Extra downloads wait in the queue.")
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
                        Text("Smart Turbo: starts with up to 16, compares sustained speed and reduces connections without cancelling healthy tasks. Respects Retry-After.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("Segmented downloading is real: files over 8 MB split into parallel range connections (Auto = 8) when the server supports it, with pause/resume across relaunch. Small files and servers without range support use the background single-connection path. Segmented runs while Gimme is alive (background grace + keep-alive help); if iOS kills the app it resumes on next launch.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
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
                } footer: {
                    Text("Uses location updates to stay awake, so the queue and speeds stay live. Uses more battery. Background downloads already work without this — keep-alive just keeps Gimme awake. Your location is never stored or sent anywhere.")
                }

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
                } footer: {
                    Text("Pick any folder in Files (iCloud Drive or On My iPhone). Gimme remembers it with a bookmark and saves finished downloads there. Library shows what's in the current folder.")
                }

                Section("Browser") {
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
                } footer: {
                    Text("Finished files are in the Files app under Gimme → Downloads.")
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
                } footer: {
                    Text("Outside the window new downloads wait as Scheduled; use Start Now on a download to override. iOS can't wake Gimme at an exact time if it's been killed — scheduled downloads start when the window opens while the app is alive, or on next launch.")
                }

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
                } footer: {
                    Text("Stream-extract downloads a ZIP file-by-file straight into a folder, so a 20 GB ZIP needs 20 GB free, not 40 GB (server must support range requests). Extract+delete downloads the ZIP first, extracts it, then deletes the ZIP. Clipboard watcher checks for copied links when you open Gimme (iOS may show a paste banner). Clean filenames strips release tags like 1080p/WEB-DL/x264 and formats years as (2024). Wi-Fi Transfer serves your download folder on your local network with no password while open. Social links resolve to a quality picker; finished social videos/photos also save to Photos (audio previews stay in Library).")
                }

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
                    Text("Gimme downloads direct file links in the background, even if you leave the app. DRM and blob streams (Netflix, Spotify, etc.) can't be grabbed.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .contentMargins(.bottom, GimmeLayout.tabBarClearance, for: .scrollContent)
            .background(GimmeBackground())
            .navigationTitle("Settings")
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
    }
}


// MARK: - Folder picker

/// UIDocumentPickerViewController for choosing the download folder.
/// The picked URL is security-scoped; DownloadManager stores a bookmark.
private struct FolderPicker: UIViewControllerRepresentable {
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
