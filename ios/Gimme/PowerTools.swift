import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AuthenticationServices
import CryptoKit

// Power Tools: cloud upload, link doctor, mirror test, torrent RSS,
// queue sync, filename organizer, duplicates, storage, stale cleanup.

struct PowerToolsView: View {
    @EnvironmentObject private var manager: DownloadManager
    @EnvironmentObject private var torrents: TorrentManager
    var body: some View {
        Form {
            Section("Cloud upload") { CloudUploadView() }
            Section("Link Doctor") { LinkDoctorView() }
            Section("Mirror speed test") { MirrorTestView() }
            Section("Torrent RSS") { TorrentRSSView() }
            Section("Queue sync") { QueueSyncView() }
            Section("Library tools") { LibraryToolsView() }
        }
        .scrollContentBackground(.hidden).background(GimmeBackground())
        .navigationTitle("Power Tools")
    }
}

// MARK: OAuth (user's own client ID; Gimme ships none)
final class OAuthStore: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    @Published var message = ""
    private var session: ASWebAuthenticationSession?
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
    }
    private func pkce() -> (String, String) {
        let v = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let c = Data(SHA256.hash(data: Data(v.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return (v, c)
    }
    func connect(provider: String, clientID: String) {
        guard !clientID.isEmpty else { message = "Enter your own \(provider) OAuth client ID first. Gimme ships no shared keys."; return }
        let (verifier, challenge) = pkce()
        UserDefaults.standard.set(verifier, forKey: "oauthVerifier-\(provider)")
        var c = URLComponents(string: provider == "Drive"
            ? "https://accounts.google.com/o/oauth2/v2/auth"
            : "https://www.dropbox.com/oauth2/authorize")!
        c.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: "gimme://oauth"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "scope", value: provider == "Drive"
                  ? "https://www.googleapis.com/auth/drive.file" : "files.content.write"),
            .init(name: "token_access_type", value: "offline"),
        ]
        session = ASWebAuthenticationSession(url: c.url!, callbackURLScheme: "gimme") { [weak self] url, error in
            guard let self else { return }
            if let error { self.message = error.localizedDescription; return }
            guard let code = url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "code" })?.value }) else {
                self.message = "No authorization code returned."; return
            }
            Task { await self.exchange(provider: provider, clientID: clientID, code: code) }
        }
        session?.presentationContextProvider = self
        session?.prefersEphemeralWebBrowserSession = false
        session?.start()
    }
    private func exchange(provider: String, clientID: String, code: String) async {
        var req = URLRequest(url: URL(string: provider == "Drive"
            ? "https://oauth2.googleapis.com/token" : "https://api.dropboxapi.com/oauth2/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let verifier = UserDefaults.standard.string(forKey: "oauthVerifier-\(provider)") ?? ""
        req.httpBody = "code=\(code)&client_id=\(clientID)&redirect_uri=gimme://oauth&grant_type=authorization_code&code_verifier=\(verifier)".data(using: .utf8)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let token = json?["access_token"] as? String {
                Keychain.set(token, key: "oauth-\(provider)")
                await MainActor.run { message = "\(provider) connected." }
            } else {
                await MainActor.run { message = "\(provider) token failed (\((resp as? HTTPURLResponse)?.statusCode ?? 0)): \(String(data: data, encoding: .utf8) ?? "")" }
            }
        } catch { await MainActor.run { message = error.localizedDescription } }
    }
    func upload(provider: String, file: URL) async {
        guard let token = Keychain.get("oauth-\(provider)") else {
            await MainActor.run { message = "Connect \(provider) first." }; return
        }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: file)
            var req: URLRequest
            if provider == "Drive" {
                req = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart")!)
                let boundary = UUID().uuidString
                req.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                var body = Data("--\(boundary)\r\nContent-Type: application/json\r\n\r\n{\"name\":\"\(file.lastPathComponent)\"}\r\n--\(boundary)\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
                body.append(data); body.append(Data("\r\n--\(boundary)--".utf8)); req.httpBody = body
            } else {
                req = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/upload")!)
                req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                req.setValue("{\"path\":\"/\(file.lastPathComponent)\",\"mode\":\"add\",\"autorename\":true}", forHTTPHeaderField: "Dropbox-API-Arg")
                req.httpBody = data
            }
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (respData, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            await MainActor.run {
                message = (200..<300).contains(code) ? "Uploaded \(file.lastPathComponent) to \(provider)."
                    : "\(provider) upload failed (\(code)): \(String(data: respData, encoding: .utf8) ?? "")"
            }
        } catch { await MainActor.run { message = error.localizedDescription } }
    }
}
enum Keychain {
    static func set(_ value: String, key: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key]
        SecItemDelete(q as CFDictionary)
        var add = q; add[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
    static func get(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
struct CloudUploadView: View {
    @StateObject private var oauth = OAuthStore()
    @AppStorage("driveClientID") private var driveID = ""
    @AppStorage("dropboxClientID") private var dropboxID = ""
    @State private var provider = "Drive"
    @State private var picking = false
    var body: some View { Group {
        Text("Bring your own OAuth client ID (redirect: gimme://oauth). No shared keys are bundled.")
            .font(.footnote).foregroundStyle(.secondary)
        Picker("Provider", selection: $provider) { Text("Google Drive").tag("Drive"); Text("Dropbox").tag("Dropbox") }
        TextField(provider == "Drive" ? "Google client ID" : "Dropbox app key",
                  text: provider == "Drive" ? $driveID : $dropboxID)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
        Button("Connect \(provider)") { oauth.connect(provider: provider, clientID: provider == "Drive" ? driveID : dropboxID) }
        Button("Upload a file to \(provider)") { picking = true }
        if !oauth.message.isEmpty { Text(oauth.message).font(.footnote) }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { result in
            if case .success(let url) = result { Task { await oauth.upload(provider: provider, file: url) } }
        }
    }
}

// MARK: Link Doctor + mirrors
struct LinkDoctorView: View {
    @State private var text = ""; @State private var report = ""; @State private var busy = false
    var body: some View {
        TextField("Paste a download link", text: $text).textInputAutocapitalization(.never).autocorrectionDisabled()
        Button(busy ? "Checking…" : "Diagnose link") { Task { await run() } }.disabled(busy || text.isEmpty)
        if !report.isEmpty { Text(report).font(.footnote).textSelection(.enabled) }
    }
    private func run() async {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespaces)) else { report = "Invalid URL."; return }
        busy = true; defer { busy = false }
        var req = URLRequest(url: url); req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        req.timeoutInterval = 20
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { report = "No HTTP response."; return }
            let h = http.allHeaderFields
            func header(_ k: String) -> String { (h[k] as? String) ?? "—" }
            let expiry = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .filter { ["expires", "x-amz-expires", "exp", "token"].contains($0.name.lowercased()) }
                .map { "\($0.name)=\($0.value ?? "")" }.joined(separator: ", ") ?? ""
            report = """
            Status: \(http.statusCode) \(http.statusCode == 206 ? "(Range/resume supported)" : "(Range NOT confirmed)")
            Final URL: \(http.url?.absoluteString ?? url.absoluteString)
            Type: \(header("Content-Type"))
            Size/range: \(header("Content-Range")) / \(header("Content-Length"))
            Filename: \(header("Content-Disposition"))
            \(expiry.isEmpty ? "" : "Expiry hints: \(expiry)")
            """
        } catch { report = "Failed: \(error.localizedDescription)" }
    }
}
struct MirrorTestView: View {
    @State private var text = ""; @State private var report = ""; @State private var busy = false
    var body: some View {
        TextField("One mirror URL per line", text: $text, axis: .vertical).lineLimit(3...6)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
        Button(busy ? "Testing…" : "Test mirrors (1 MB each)") { Task { await run() } }.disabled(busy)
        if !report.isEmpty { Text(report).font(.footnote).textSelection(.enabled) }
    }
    private func run() async {
        busy = true; defer { busy = false }
        var lines: [String] = []
        for raw in text.split(separator: "\n") {
            guard let url = URL(string: String(raw).trimmingCharacters(in: .whitespaces)) else { continue }
            var req = URLRequest(url: url); req.setValue("bytes=0-1048575", forHTTPHeaderField: "Range")
            let start = Date()
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let secs = max(Date().timeIntervalSince(start), 0.001)
                lines.append("\(url.host ?? url.absoluteString): \(Format.speed(Double(data.count) / secs)) · HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
            } catch { lines.append("\(url.host ?? "?"): failed — \(error.localizedDescription)") }
        }
        report = lines.isEmpty ? "No valid URLs." : lines.joined(separator: "\n")
    }
}

// MARK: Torrent RSS
struct RSSItem: Identifiable { let id = UUID(); let title: String; let magnet: String }
struct TorrentRSSView: View {
    @EnvironmentObject private var torrents: TorrentManager
    @AppStorage("torrentRSSURL") private var feed = ""
    @State private var items: [RSSItem] = []; @State private var message = ""
    var body: some View {
        TextField("RSS feed URL", text: $feed).textInputAutocapitalization(.never).autocorrectionDisabled()
        Button("Fetch feed") { Task { await fetch() } }.disabled(feed.isEmpty)
        if !message.isEmpty { Text(message).font(.footnote) }
        ForEach(items) { item in
            HStack { Text(item.title).lineLimit(2); Spacer()
                Button("Add") { message = torrents.addMagnet(item.magnet) ? "Added \(item.title)" : "Invalid/duplicate magnet." } }
        }
    }
    private func fetch() async {
        guard let url = URL(string: feed) else { message = "Invalid feed URL."; return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let xml = String(data: data, encoding: .utf8) ?? ""
            var found: [RSSItem] = []
            let regex = try NSRegularExpression(pattern: "<item>(.*?)</item>", options: [.dotMatchesLineSeparators])
            for m in regex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)) {
                guard let r = Range(m.range(at: 1), in: xml) else { continue }
                let chunk = String(xml[r])
                func tag(_ name: String) -> String? {
                    guard let a = chunk.range(of: "<\(name)>"), let b = chunk.range(of: "</\(name)>") else { return nil }
                    return String(chunk[a.upperBound..<b.lowerBound])
                        .replacingOccurrences(of: "<![CDATA[", with: "").replacingOccurrences(of: "]]>", with: "")
                        .replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let magnet = [tag("link"), tag("guid"), tag("enclosure")].compactMap { $0 }
                    .first { $0.hasPrefix("magnet:") }
                    ?? chunk.components(separatedBy: "\"").first { $0.hasPrefix("magnet:") }
                if let magnet { found.append(RSSItem(title: tag("title") ?? "Torrent", magnet: magnet)) }
            }
            items = found
            message = found.isEmpty ? "No magnet links found in that feed." : "\(found.count) torrents found."
        } catch { message = error.localizedDescription }
    }
}

// MARK: Queue sync (iCloud KVS + JSON share/import; headers never synced)
struct QueueSyncView: View {
    @EnvironmentObject private var manager: DownloadManager
    @State private var message = ""; @State private var importing = false
    private var queueURLs: [String] {
        manager.records.filter { [.queued, .paused, .scheduled, .failed].contains($0.state) }.map(\.urlString)
    }
    var body: some View { Group {
        Text("\(queueURLs.count) queued/paused links. Cookies and headers are never synced.")
            .font(.footnote).foregroundStyle(.secondary)
        Button("Sync queue to iCloud") {
            NSUbiquitousKeyValueStore.default.set(queueURLs, forKey: "gimmeQueue")
            NSUbiquitousKeyValueStore.default.synchronize()
            message = "Synced \(queueURLs.count) links to iCloud Key-Value Store."
        }
        Button("Restore queue from iCloud") {
            let urls = NSUbiquitousKeyValueStore.default.array(forKey: "gimmeQueue") as? [String] ?? []
            var added = 0
            for s in urls { if let u = URL(string: s), manager.addDownload(url: u) { added += 1 } }
            message = "Restored \(added) of \(urls.count) links."
        }
        ShareLink(item: queueURLs.joined(separator: "\n")) { Label("Share queue links", systemImage: "square.and.arrow.up") }
        Button("Import queue file") { importing = true }
        if !message.isEmpty { Text(message).font(.footnote) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.text, .json]) { result in
            guard case .success(let url) = result,
                  let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            var added = 0
            for line in text.split(whereSeparator: \.isNewline) {
                if let u = URL(string: String(line).trimmingCharacters(in: .whitespaces)),
                   manager.addDownload(url: u) { added += 1 }
            }
            message = "Imported \(added) links."
        }
    }
}

// MARK: Library tools
struct LibraryToolsView: View {
    @EnvironmentObject private var manager: DownloadManager
    @State private var report = ""
    private var files: [URL] {
        let dir = DownloadManager.downloadsURL
        return (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
    }
    private func size(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
    var body: some View {
        Button("Storage analytics") { analytics() }
        Button("Find duplicates (same size + hash)") { Task { await duplicates() } }
        Button("Organize filenames") { organize() }
        Button("Clean stale partials (7+ days)", role: .destructive) { cleanStale() }
        if !report.isEmpty { Text(report).font(.footnote).textSelection(.enabled) }
    }
    private func analytics() {
        var byExt: [String: Int64] = [:]
        for f in files { byExt[f.pathExtension.lowercased(), default: 0] += size(f) }
        let top = byExt.sorted { $0.value > $1.value }.prefix(8)
            .map { ".\($0.key.isEmpty ? "none" : $0.key): \(Format.bytes($0.value))" }
        report = "\(files.count) files · \(Format.bytes(files.reduce(0) { $0 + size($1) })) total\n" + top.joined(separator: "\n")
    }
    private func duplicates() async {
        let groups = Dictionary(grouping: files.filter { size($0) > 0 }, by: { size($0) }).values.filter { $0.count > 1 }
        var lines: [String] = []
        for group in groups {
            var hashes: [String: [URL]] = [:]
            for f in group {
                if let data = try? Data(contentsOf: f, options: .mappedIfSafe) {
                    hashes[SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), default: []].append(f)
                }
            }
            for dup in hashes.values where dup.count > 1 {
                lines.append(dup.map(\.lastPathComponent).joined(separator: " = "))
            }
        }
        report = lines.isEmpty ? "No exact duplicates found." : "Duplicates:\n" + lines.joined(separator: "\n")
    }
    private func organize() {
        var renamed = 0
        for f in files {
            let ext = f.pathExtension
            var base = f.deletingPathExtension().lastPathComponent
            base = base.replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: ".", with: " ")
                .components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
            let clean = ext.isEmpty ? base : "\(base).\(ext.lowercased())"
            guard clean != f.lastPathComponent else { continue }
            let dest = f.deletingLastPathComponent().appendingPathComponent(clean)
            guard !FileManager.default.fileExists(atPath: dest.path) else { continue }
            if (try? FileManager.default.moveItem(at: f, to: dest)) != nil { renamed += 1 }
        }
        report = "Renamed \(renamed) files to clean names."
    }
    private func cleanStale() {
        let docs = DownloadManager.documentsURL
        var removed = 0; var freed: Int64 = 0
        for sub in ["Segmented", "ResumeData"] {
            let dir = docs.appendingPathComponent(sub)
            for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? [] {
                let modified = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                if Date().timeIntervalSince(modified) > 7 * 24 * 3600 {
                    freed += size(f)
                    if (try? FileManager.default.removeItem(at: f)) != nil { removed += 1 }
                }
            }
        }
        report = "Removed \(removed) stale partials, freed \(Format.bytes(freed))."
    }
}
