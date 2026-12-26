import Foundation
import SwiftUI

// MARK: - Social media link downloading
//
// Resolves a public post page URL (YouTube, TikTok, Instagram, X,
// Facebook, Spotify) into direct media file options the normal download
// engine can fetch. Only public, no-login surfaces are used:
//  - YouTube: InnerTube player API (ANDROID_VR / IOS clients return plain
//    format URLs; ciphered-only responses get an honest error).
//  - TikTok: page rehydration JSON (playAddr / downloadAddr / bitrates).
//  - Instagram: public embed page + web JSON for public posts/reels.
//  - X: FixTweet public API, syndication API fallback.
//  - Facebook: public page JSON (hd_src / sd_src) + og:video.
//  - Spotify: official 30-second preview audio + metadata. Full tracks
//    are DRM-protected and are never touched.

enum SocialPlatform: String {
    case youtube = "YouTube"
    case tiktok = "TikTok"
    case instagram = "Instagram"
    case x = "X"
    case facebook = "Facebook"
    case spotify = "Spotify"

    var systemImage: String {
        switch self {
        case .youtube: return "play.rectangle.fill"
        case .tiktok: return "music.note"
        case .instagram: return "camera.fill"
        case .x: return "at"
        case .facebook: return "hand.thumbsup.fill"
        case .spotify: return "music.note.list"
        }
    }
}

struct SocialMediaOption: Identifiable, Equatable {
    let id = UUID()
    var qualityLabel: String
    var url: URL
    var fileExtension: String
    var isAudio: Bool
    var isImage: Bool = false
    var sizeBytes: Int64?
    var headers: [String: String] = [:]

    static func == (lhs: SocialMediaOption, rhs: SocialMediaOption) -> Bool {
        lhs.id == rhs.id
    }
}

struct SocialResult: Identifiable {
    let id = UUID()
    var platform: SocialPlatform
    var title: String
    var author: String?
    var thumbnailURL: URL?
    var options: [SocialMediaOption]
    var sourceURL: URL

    func suggestedFilename(for option: SocialMediaOption) -> String {
        var base = SocialExtractor.sanitizedFilename(title)
        if base.isEmpty { base = platform.rawValue }
        if option.isAudio && platform == .spotify && !base.lowercased().contains("preview") {
            base += " (Preview)"
        }
        return base + "." + option.fileExtension
    }
}

enum SocialError: LocalizedError {
    case unsupported(String)
    case notFound(String)
    case privateOrLogin(String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let message),
             .notFound(let message),
             .privateOrLogin(let message),
             .network(let message):
            return message
        }
    }
}

enum SocialExtractor {
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: "gimmeSocialDownloads") as? Bool ?? true
    }

    static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    static let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    // MARK: Detection

    static func platform(for url: URL) -> SocialPlatform? {
        guard let host = url.host?.lowercased() else { return nil }
        func matches(_ domains: [String]) -> Bool {
            domains.contains { host == $0 || host.hasSuffix("." + $0) }
        }
        if matches(["youtube.com", "youtu.be", "youtube-nocookie.com"]) { return .youtube }
        if matches(["tiktok.com"]) { return .tiktok }
        if matches(["instagram.com", "instagr.am"]) { return .instagram }
        if matches(["x.com", "twitter.com"]) { return .x }
        if matches(["facebook.com", "fb.watch", "fb.com"]) { return .facebook }
        if matches(["open.spotify.com", "spotify.link", "spotify.com"]) { return .spotify }
        return nil
    }

    /// True when this URL is a social post page we should resolve instead
    /// of downloading as a raw file. Direct CDN file links return false.
    static func isSocialPage(_ url: URL) -> Bool {
        guard isEnabled, let platform = platform(for: url) else { return false }
        let path = url.path.lowercased()
        switch platform {
        case .youtube:
            return youtubeVideoID(from: url) != nil
        case .tiktok:
            return path.contains("/video/") || path.contains("/photo/")
                || url.host?.lowercased().hasPrefix("vm.") == true
                || url.host?.lowercased().hasPrefix("vt.") == true
                || path.hasPrefix("/t/")
        case .instagram:
            return path.hasPrefix("/p/") || path.hasPrefix("/reel/")
                || path.hasPrefix("/reels/") || path.hasPrefix("/tv/")
        case .x:
            return path.contains("/status/")
        case .facebook:
            return path.contains("/watch") || path.contains("/videos/")
                || path.contains("/reel/") || path.contains("/share/")
                || url.host?.lowercased() == "fb.watch"
                || URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.contains(where: { $0.name == "v" }) == true
        case .spotify:
            return path.contains("/track/") || path.contains("/episode/")
                || path.contains("/album/") || path.contains("/playlist/")
                || url.host?.lowercased() == "spotify.link"
        }
    }

    static func resolve(_ url: URL) async throws -> SocialResult {
        guard let platform = platform(for: url) else {
            throw SocialError.unsupported("That link isn't a supported social post.")
        }
        switch platform {
        case .youtube: return try await resolveYouTube(url)
        case .tiktok: return try await resolveTikTok(url)
        case .instagram: return try await resolveInstagram(url)
        case .x: return try await resolveX(url)
        case .facebook: return try await resolveFacebook(url)
        case .spotify: return try await resolveSpotify(url)
        }
    }

    // MARK: - Networking helpers

    static func fetch(_ url: URL, headers: [String: String] = [:],
                      method: String = "GET", body: Data? = nil) async throws -> (Data, URL) {
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.httpMethod = method
        request.httpBody = body
        if headers["User-Agent"] == nil {
            request.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
        }
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                throw SocialError.network("The site answered HTTP \(http.statusCode).")
            }
            return (data, response.url ?? url)
        } catch let error as SocialError {
            throw error
        } catch {
            throw SocialError.network("Couldn't reach the site (\(error.localizedDescription)).")
        }
    }

    static func fetchText(_ url: URL, headers: [String: String] = [:]) async throws -> (String, URL) {
        let (data, finalURL) = try await fetch(url, headers: headers)
        return (String(decoding: data, as: UTF8.self), finalURL)
    }

    static func fetchJSON(_ url: URL, headers: [String: String] = [:],
                          method: String = "GET", body: Data? = nil) async throws -> [String: Any] {
        let (data, _) = try await fetch(url, headers: headers, method: method, body: body)
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            throw SocialError.network("The site sent an unreadable response.")
        }
        return dict
    }

    // MARK: - JSON / HTML helpers

    static func dict(_ value: Any?) -> [String: Any]? { value as? [String: Any] }
    static func array(_ value: Any?) -> [[String: Any]] { value as? [[String: Any]] ?? [] }
    static func string(_ value: Any?) -> String? {
        if let s = value as? String, !s.isEmpty { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }
    static func int(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }
    static func int64(_ value: Any?) -> Int64? {
        if let n = value as? NSNumber { return n.int64Value }
        if let s = value as? String { return Int64(s) }
        return nil
    }

    /// Depth-first search for every dictionary in a JSON tree that has
    /// at least one of the given keys.
    static func findDicts(in value: Any?, withKeys keys: [String],
                          limit: Int = 40) -> [[String: Any]] {
        var found: [[String: Any]] = []
        func walk(_ node: Any?) {
            guard found.count < limit, let node else { return }
            if let d = node as? [String: Any] {
                if keys.contains(where: { d[$0] != nil }) { found.append(d) }
                for child in d.values { walk(child) }
            } else if let list = node as? [Any] {
                for child in list { walk(child) }
            }
        }
        walk(value)
        return found
    }

    static func regexFirst(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let capture = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[capture])
    }

    static func regexAll(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1,
                  let capture = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[capture])
        }
    }

    /// Undo JSON string escaping found inside page HTML.
    static func unescapeJSONString(_ raw: String) -> String {
        var s = raw
        s = s.replacingOccurrences(of: "\\/", with: "/")
        s = s.replacingOccurrences(of: "\\u0026", with: "&")
        s = s.replacingOccurrences(of: "\\u003d", with: "=")
        s = s.replacingOccurrences(of: "&amp;", with: "&")
        if let data = ("\"" + s.replacingOccurrences(of: "\"", with: "\\\"") + "\"")
            .data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data, options: [.allowFragments]) as? String {
            return decoded
        }
        return s
    }

    static func metaContent(_ html: String, property: String) -> String? {
        let patterns = [
            "<meta[^>]+property=\"\(property)\"[^>]+content=\"([^\"]+)\"",
            "<meta[^>]+content=\"([^\"]+)\"[^>]+property=\"\(property)\"",
            "<meta[^>]+name=\"\(property)\"[^>]+content=\"([^\"]+)\"",
        ]
        for pattern in patterns {
            if let value = regexFirst(pattern, in: html) {
                return unescapeJSONString(value)
            }
        }
        return nil
    }

    static func sanitizedFilename(_ title: String) -> String {
        var name = title
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: " ")
        name = name.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }.joined(separator: " ")
        if name.count > 80 { name = String(name.prefix(80)).trimmingCharacters(in: .whitespaces) }
        return name
    }

    static func pathComponents(_ url: URL) -> [String] {
        url.path.split(separator: "/").map(String.init)
    }
}

// MARK: - YouTube (InnerTube player API)

extension SocialExtractor {
    static func youtubeVideoID(from url: URL) -> String? {
        let host = url.host?.lowercased() ?? ""
        let parts = pathComponents(url)
        if host == "youtu.be" || host.hasSuffix(".youtu.be") {
            return parts.first.flatMap { $0.count == 11 ? $0 : nil }
        }
        if let v = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "v" })?.value, v.count == 11 {
            return v
        }
        for marker in ["shorts", "live", "embed", "v", "clip"] {
            if let index = parts.firstIndex(of: marker), index + 1 < parts.count,
               parts[index + 1].count == 11 {
                return parts[index + 1]
            }
        }
        return nil
    }

    private struct InnerTubeClient {
        var name: String
        var version: String
        var clientID: String
        var userAgent: String
        var context: [String: Any]
    }

    private static var innerTubeClients: [InnerTubeClient] {
        [
            // ANDROID_VR returns plain format URLs, no cipher, no PO token.
            InnerTubeClient(
                name: "ANDROID_VR", version: "1.65.10", clientID: "28",
                userAgent: "com.google.android.apps.youtube.vr.oculus/1.65.10 "
                    + "(Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
                context: [
                    "clientName": "ANDROID_VR", "clientVersion": "1.65.10",
                    "deviceMake": "Oculus", "deviceModel": "Quest 3",
                    "osName": "Android", "osVersion": "12L",
                    "androidSdkVersion": 32, "hl": "en", "gl": "US",
                ]),
            InnerTubeClient(
                name: "IOS", version: "20.10.4", clientID: "5",
                userAgent: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; "
                    + "CPU iOS 18_3_2 like Mac OS X;)",
                context: [
                    "clientName": "IOS", "clientVersion": "20.10.4",
                    "deviceMake": "Apple", "deviceModel": "iPhone16,2",
                    "osName": "iOS", "osVersion": "18.3.2.19D82",
                    "hl": "en", "gl": "US",
                ]),
            InnerTubeClient(
                name: "TVHTML5_SIMPLY_EMBEDDED_PLAYER", version: "2.0", clientID: "85",
                userAgent: desktopUA,
                context: [
                    "clientName": "TVHTML5_SIMPLY_EMBEDDED_PLAYER",
                    "clientVersion": "2.0", "hl": "en", "gl": "US",
                ]),
        ]
    }

    static func resolveYouTube(_ url: URL) async throws -> SocialResult {
        guard let videoID = youtubeVideoID(from: url) else {
            throw SocialError.unsupported("Couldn't find a video ID in that YouTube link.")
        }
        var lastProblem = "YouTube didn't return downloadable formats for this video."
        for client in innerTubeClients {
            do {
                return try await youTubePlayer(videoID: videoID, client: client, source: url)
            } catch let error as SocialError {
                lastProblem = error.errorDescription ?? lastProblem
                // Private / age-gated / removed won't fix itself per client.
                if case .privateOrLogin = error { throw error }
            }
        }
        throw SocialError.notFound(lastProblem)
    }

    private static func youTubePlayer(videoID: String, client: InnerTubeClient,
                                      source: URL) async throws -> SocialResult {
        let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!
        let payload: [String: Any] = [
            "context": ["client": client.context],
            "videoId": videoID,
            "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]],
            "racyCheckOk": true,
            "contentCheckOk": true,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let json = try await fetchJSON(endpoint, headers: [
            "Content-Type": "application/json",
            "User-Agent": client.userAgent,
            "X-YouTube-Client-Name": client.clientID,
            "X-YouTube-Client-Version": client.version,
            "Origin": "https://www.youtube.com",
        ], method: "POST", body: body)

        let status = dict(json["playabilityStatus"])
        let statusCode = string(status?["status"]) ?? ""
        if statusCode != "OK" {
            let reason = string(status?["reason"]) ?? statusCode
            let lower = reason.lowercased()
            if lower.contains("private") || lower.contains("sign in")
                || lower.contains("age") || lower.contains("login") {
                throw SocialError.privateOrLogin(
                    "This video needs a signed-in / age-verified account (\(reason)).")
            }
            throw SocialError.notFound("YouTube says: \(reason)")
        }

        let details = dict(json["videoDetails"])
        let title = string(details?["title"]) ?? "YouTube video"
        let author = string(details?["author"])
        let thumbs = array(dict(details?["thumbnail"])?["thumbnails"])
        let thumbnail = thumbs.last.flatMap { string($0["url"]) }.flatMap(URL.init(string:))

        let streaming = dict(json["streamingData"])
        let headers = ["User-Agent": client.userAgent]
        var progressive: [SocialMediaOption] = []
        var videoOnly: [SocialMediaOption] = []
        var audioOnly: [SocialMediaOption] = []
        var sawCipher = false

        func option(from format: [String: Any], kind: Int) -> SocialMediaOption? {
            if format["signatureCipher"] != nil { sawCipher = true }
            guard let raw = string(format["url"]), let mediaURL = URL(string: raw) else {
                return nil
            }
            let mime = string(format["mimeType"]) ?? ""
            let ext: String
            if mime.contains("webm") { ext = "webm" }
            else if mime.contains("audio/mp4") { ext = "m4a" }
            else { ext = "mp4" }
            let height = int(format["height"]) ?? 0
            let quality = string(format["qualityLabel"])
                ?? (height > 0 ? "\(height)p" : "Audio")
            let label: String
            switch kind {
            case 0: label = quality
            case 1: label = "\(quality) (no audio)"
            default:
                let kbps = (int(format["bitrate"]) ?? 0) / 1000
                label = kbps > 0 ? "Audio \(kbps) kbps" : "Audio"
            }
            return SocialMediaOption(
                qualityLabel: label, url: mediaURL, fileExtension: ext,
                isAudio: kind == 2, sizeBytes: int64(format["contentLength"]),
                headers: headers)
        }

        for format in array(streaming?["formats"]) {
            if let opt = option(from: format, kind: 0) { progressive.append(opt) }
        }
        for format in array(streaming?["adaptiveFormats"]) {
            let mime = string(format["mimeType"]) ?? ""
            if mime.hasPrefix("audio/") {
                if let opt = option(from: format, kind: 2) { audioOnly.append(opt) }
            } else if let opt = option(from: format, kind: 1) {
                videoOnly.append(opt)
            }
        }

        func deduped(_ options: [SocialMediaOption]) -> [SocialMediaOption] {
            var seen = Set<String>()
            return options.filter { seen.insert($0.qualityLabel + $0.fileExtension).inserted }
        }
        func height(of option: SocialMediaOption) -> Int {
            Int(option.qualityLabel.prefix(while: { $0.isNumber })) ?? 0
        }
        progressive = deduped(progressive.sorted { height(of: $0) > height(of: $1) })
        videoOnly = deduped(videoOnly.sorted { height(of: $0) > height(of: $1) })
            .filter { height(of: $0) > (progressive.map(height(of:)).max() ?? 0) }
        audioOnly = deduped(audioOnly.sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) })

        let options = Array((progressive + Array(videoOnly.prefix(4))
            + Array(audioOnly.prefix(2))).prefix(12))
        guard !options.isEmpty else {
            if sawCipher {
                throw SocialError.notFound(
                    "YouTube only offered ciphered streams for this video right now. Try again in a bit.")
            }
            throw SocialError.notFound("No downloadable formats came back for this video.")
        }
        return SocialResult(platform: .youtube, title: title, author: author,
                            thumbnailURL: thumbnail, options: options, sourceURL: source)
    }
}

// MARK: - TikTok (page rehydration JSON)

extension SocialExtractor {
    static func resolveTikTok(_ url: URL) async throws -> SocialResult {
        let (html, finalURL) = try await fetchText(url, headers: ["User-Agent": desktopUA])
        var title = metaContent(html, property: "og:title") ?? "TikTok video"
        var author: String?
        var thumbnail = metaContent(html, property: "og:image").flatMap(URL.init(string:))
        var options: [SocialMediaOption] = []
        let headers = ["User-Agent": desktopUA, "Referer": "https://www.tiktok.com/"]

        // Embedded JSON state (current + legacy shapes).
        var stateJSON: [String: Any]?
        for marker in ["__UNIVERSAL_DATA_FOR_REHYDRATION__", "SIGI_STATE", "__NEXT_DATA__"] {
            if let raw = regexFirst(
                "(?s)<script[^>]*id=\"\(marker)\"[^>]*>(.*?)</script>", in: html),
               let data = raw.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                stateJSON = object
                break
            }
        }

        if let stateJSON {
            // Video struct carries playAddr/downloadAddr/bitrateInfo.
            let videoDicts = findDicts(in: stateJSON,
                                       withKeys: ["playAddr", "downloadAddr", "bitrateInfo"])
            for video in videoDicts {
                if let cover = string(video["cover"]) ?? string(video["originCover"]),
                   thumbnail == nil {
                    thumbnail = URL(string: cover)
                }
                for info in array(video["bitrateInfo"]) {
                    let gear = string(info["GearName"]) ?? ""
                    let height = regexFirst("(\\d+)p", in: gear).flatMap(Int.init)
                    let playAddr = dict(info["PlayAddr"])
                    if let raw = array(playAddr?["UrlList"]).first.flatMap({ string($0["url"]) })
                        ?? (playAddr?["UrlList"] as? [String])?.first,
                       let mediaURL = URL(string: raw) {
                        options.append(SocialMediaOption(
                            qualityLabel: height.map { "\($0)p" } ?? "Video",
                            url: mediaURL, fileExtension: "mp4", isAudio: false,
                            sizeBytes: int64(playAddr?["DataSize"]), headers: headers))
                    }
                }
                if let raw = string(video["playAddr"]), let mediaURL = URL(string: raw) {
                    options.append(SocialMediaOption(
                        qualityLabel: "Video", url: mediaURL,
                        fileExtension: "mp4", isAudio: false,
                        sizeBytes: int64(video["size"]), headers: headers))
                }
                if let raw = string(video["downloadAddr"]), let mediaURL = URL(string: raw) {
                    options.append(SocialMediaOption(
                        qualityLabel: "Video (watermark)", url: mediaURL,
                        fileExtension: "mp4", isAudio: false, headers: headers))
                }
                if !options.isEmpty { break }
            }
            // Caption + author from the item struct.
            for item in findDicts(in: stateJSON, withKeys: ["desc", "author"]) {
                if let desc = string(item["desc"]), !desc.isEmpty {
                    title = desc
                }
                if let authorDict = dict(item["author"]) {
                    author = string(authorDict["uniqueId"]) ?? string(authorDict["nickname"])
                }
                if author != nil { break }
            }
            // Photo posts: imagePost images.
            if options.isEmpty {
                for imageDict in findDicts(in: stateJSON, withKeys: ["imageURL"]) {
                    if let raw = (dict(imageDict["imageURL"])?["urlList"] as? [String])?.first,
                       let mediaURL = URL(string: raw) {
                        options.append(SocialMediaOption(
                            qualityLabel: "Photo \(options.count + 1)", url: mediaURL,
                            fileExtension: "jpg", isAudio: false, isImage: true,
                            headers: headers))
                    }
                    if options.count >= 20 { break }
                }
            }
        }

        if options.isEmpty, let og = metaContent(html, property: "og:video"),
           let mediaURL = URL(string: og) {
            options.append(SocialMediaOption(
                qualityLabel: "Video", url: mediaURL, fileExtension: "mp4",
                isAudio: false, headers: headers))
        }

        // Dedupe by URL, keep best-labelled first.
        var seen = Set<String>()
        options = options.filter { seen.insert($0.url.absoluteString).inserted }
        guard !options.isEmpty else {
            if html.lowercased().contains("login") && finalURL.path.contains("/login") {
                throw SocialError.privateOrLogin("TikTok put this post behind a login wall.")
            }
            throw SocialError.notFound(
                "Couldn't find the video file in that TikTok page. It may be private or region-locked.")
        }
        if let author, !title.contains(author) {
            title = "\(author) - \(title)"
        }
        return SocialResult(platform: .tiktok, title: title, author: author,
                            thumbnailURL: thumbnail, options: options, sourceURL: finalURL)
    }
}

// MARK: - Instagram (public embed + web JSON)

extension SocialExtractor {
    static func resolveInstagram(_ url: URL) async throws -> SocialResult {
        let parts = pathComponents(url)
        guard let markerIndex = parts.firstIndex(where: {
            ["p", "reel", "reels", "tv"].contains($0.lowercased())
        }), markerIndex + 1 < parts.count else {
            throw SocialError.unsupported("That Instagram link isn't a post or reel.")
        }
        let code = parts[markerIndex + 1]
        let headers = ["User-Agent": desktopUA, "Referer": "https://www.instagram.com/"]
        var title = "Instagram post"
        var author: String?
        var thumbnail: URL?
        var options: [SocialMediaOption] = []

        func addVideo(_ raw: String?, label: String) {
            guard let raw, let mediaURL = URL(string: unescapeJSONString(raw)) else { return }
            options.append(SocialMediaOption(
                qualityLabel: label, url: mediaURL, fileExtension: "mp4",
                isAudio: false, headers: headers))
        }
        func addImage(_ raw: String?, label: String) {
            guard let raw, let mediaURL = URL(string: unescapeJSONString(raw)) else { return }
            options.append(SocialMediaOption(
                qualityLabel: label, url: mediaURL, fileExtension: "jpg",
                isAudio: false, isImage: true, headers: headers))
        }

        // 1) Public embed page: og:video + embedded JSON for public posts.
        if let (html, _) = try? await fetchText(
            URL(string: "https://www.instagram.com/p/\(code)/embed/captioned/")!,
            headers: headers) {
            if let ogTitle = metaContent(html, property: "og:title") { title = ogTitle }
            thumbnail = metaContent(html, property: "og:image").flatMap(URL.init(string:))
            addVideo(metaContent(html, property: "og:video"), label: "Video")
            for raw in regexAll("\"video_url\"\\s*:\\s*\"([^\"]+)\"", in: html) {
                addVideo(raw, label: "Video")
            }
            if options.isEmpty {
                for raw in regexAll("\"display_url\"\\s*:\\s*\"([^\"]+)\"", in: html) {
                    addImage(raw, label: "Photo \(options.count + 1)")
                    if options.count >= 10 { break }
                }
            }
            if let name = regexFirst("\"username\"\\s*:\\s*\"([^\"]+)\"", in: html) {
                author = name
            }
        }

        // 2) Web JSON endpoint (public posts; often rate-limited, so fallback).
        if options.isEmpty,
           let json = try? await fetchJSON(
            URL(string: "https://www.instagram.com/p/\(code)/?__a=1&__d=dis")!,
            headers: headers.merging(["X-IG-App-ID": "936619743392459"]) { _, new in new }) {
            let media = dict(dict(json["graphql"])?["shortcode_media"])
                ?? array(json["items"]).first
            if let media {
                author = string(dict(media["owner"])?["username"])
                    ?? string(dict(media["user"])?["username"]) ?? author
                let captionEdges = array(dict(media["edge_media_to_caption"])?["edges"])
                if let caption = captionEdges.first.flatMap({ string(dict($0["node"])?["text"]) }) {
                    title = caption
                }
                thumbnail = string(media["display_url"]).flatMap(URL.init(string:)) ?? thumbnail
                addVideo(string(media["video_url"]), label: "Video")
                let children = array(dict(media["edge_sidecar_to_children"])?["edges"])
                for child in children {
                    let node = dict(child["node"]) ?? [:]
                    if let raw = string(node["video_url"]) {
                        addVideo(raw, label: "Video \(options.count + 1)")
                    } else {
                        addImage(string(node["display_url"]),
                                 label: "Photo \(options.count + 1)")
                    }
                }
                if options.isEmpty {
                    addImage(string(media["display_url"]), label: "Photo")
                }
            }
        }

        var seen = Set<String>()
        options = options.filter { seen.insert($0.url.absoluteString).inserted }
        guard !options.isEmpty else {
            throw SocialError.privateOrLogin(
                "Instagram didn't expose this post publicly — it's likely private or login-walled.")
        }
        if let author, !title.contains(author) {
            title = "\(author) - \(title)"
        }
        return SocialResult(platform: .instagram, title: title, author: author,
                            thumbnailURL: thumbnail, options: options, sourceURL: url)
    }
}

// MARK: - X (FixTweet API + syndication fallback)

extension SocialExtractor {
    static func resolveX(_ url: URL) async throws -> SocialResult {
        let parts = pathComponents(url)
        guard let index = parts.firstIndex(of: "status"), index + 1 < parts.count else {
            throw SocialError.unsupported("That X link isn't a post.")
        }
        let id = parts[index + 1].filter { $0.isNumber }
        guard !id.isEmpty else {
            throw SocialError.unsupported("Couldn't find a post ID in that X link.")
        }
        if let result = try? await resolveXViaFixTweet(id: id, source: url) {
            return result
        }
        return try await resolveXViaSyndication(id: id, source: url)
    }

    private static func resolveXViaFixTweet(id: String, source: URL) async throws -> SocialResult {
        let json = try await fetchJSON(URL(string: "https://api.fxtwitter.com/status/\(id)")!)
        guard let tweet = dict(json["tweet"]) else {
            throw SocialError.notFound("X post not found via FixTweet.")
        }
        let author = string(dict(tweet["author"])?["screen_name"])
        var title = string(tweet["text"]) ?? "X post"
        if let author { title = "\(author) - \(title)" }
        var options: [SocialMediaOption] = []
        var thumbnail: URL?
        let media = dict(tweet["media"])
        for video in array(media?["videos"]) {
            thumbnail = string(video["thumbnail_url"]).flatMap(URL.init(string:)) ?? thumbnail
            var formats = array(video["formats"]).filter {
                (string($0["container"]) ?? "mp4") == "mp4"
                    || (string($0["url"]) ?? "").contains(".mp4")
            }
            formats.sort { (int($0["bitrate"]) ?? 0) > (int($1["bitrate"]) ?? 0) }
            if formats.isEmpty, let raw = string(video["url"]),
               let mediaURL = URL(string: raw) {
                options.append(SocialMediaOption(
                    qualityLabel: "Video", url: mediaURL, fileExtension: "mp4",
                    isAudio: false))
            }
            for format in formats {
                guard let raw = string(format["url"]), let mediaURL = URL(string: raw)
                else { continue }
                let dims = regexFirst("/(\\d+x\\d+)/", in: raw)
                let bitrate = (int(format["bitrate"]) ?? 0) / 1000
                options.append(SocialMediaOption(
                    qualityLabel: dims ?? (bitrate > 0 ? "\(bitrate) kbps" : "Video"),
                    url: mediaURL, fileExtension: "mp4", isAudio: false))
            }
        }
        for photo in array(media?["photos"]) {
            if let raw = string(photo["url"]), let mediaURL = URL(string: raw) {
                options.append(SocialMediaOption(
                    qualityLabel: "Photo \(options.count + 1)", url: mediaURL,
                    fileExtension: "jpg", isAudio: false, isImage: true))
                thumbnail = thumbnail ?? mediaURL
            }
        }
        guard !options.isEmpty else {
            throw SocialError.notFound("That X post has no downloadable media.")
        }
        return SocialResult(platform: .x, title: title, author: author,
                            thumbnailURL: thumbnail, options: options, sourceURL: source)
    }

    private static func resolveXViaSyndication(id: String, source: URL) async throws -> SocialResult {
        let endpoint = URL(string:
            "https://cdn.syndication.twimg.com/tweet-result?id=\(id)&lang=en&token=a")!
        let json: [String: Any]
        do {
            json = try await fetchJSON(endpoint)
        } catch {
            throw SocialError.privateOrLogin(
                "Couldn't load that X post — it may be protected, deleted, or age-gated.")
        }
        let author = string(dict(json["user"])?["screen_name"])
        var title = string(json["text"]) ?? "X post"
        if let author { title = "\(author) - \(title)" }
        var options: [SocialMediaOption] = []
        var thumbnail: URL?
        for detail in array(json["mediaDetails"]) {
            thumbnail = string(detail["media_url_https"]).flatMap(URL.init(string:)) ?? thumbnail
            let variants = array(dict(detail["video_info"])?["variants"])
                .filter { (string($0["content_type"]) ?? "") == "video/mp4" }
                .sorted { (int($0["bitrate"]) ?? 0) > (int($1["bitrate"]) ?? 0) }
            for variant in variants {
                guard let raw = string(variant["url"]), let mediaURL = URL(string: raw)
                else { continue }
                let dims = regexFirst("/(\\d+x\\d+)/", in: raw)
                options.append(SocialMediaOption(
                    qualityLabel: dims ?? "Video", url: mediaURL,
                    fileExtension: "mp4", isAudio: false))
            }
            if variants.isEmpty, (string(detail["type"]) ?? "") == "photo",
               let raw = string(detail["media_url_https"]),
               let mediaURL = URL(string: raw + "?name=orig") {
                options.append(SocialMediaOption(
                    qualityLabel: "Photo \(options.count + 1)", url: mediaURL,
                    fileExtension: "jpg", isAudio: false, isImage: true))
            }
        }
        guard !options.isEmpty else {
            throw SocialError.notFound("That X post has no downloadable media.")
        }
        return SocialResult(platform: .x, title: title, author: author,
                            thumbnailURL: thumbnail, options: options, sourceURL: source)
    }
}

// MARK: - Facebook (public page JSON + og:video)

extension SocialExtractor {
    static func resolveFacebook(_ url: URL) async throws -> SocialResult {
        let headers = ["User-Agent": desktopUA, "Referer": "https://www.facebook.com/"]
        let (html, finalURL) = try await fetchText(url, headers: headers)
        var title = metaContent(html, property: "og:title") ?? "Facebook video"
        let thumbnail = metaContent(html, property: "og:image").flatMap(URL.init(string:))
        var options: [SocialMediaOption] = []

        func add(_ raw: String?, label: String) {
            guard let raw else { return }
            let cleaned = unescapeJSONString(raw)
            guard cleaned.hasPrefix("http"), let mediaURL = URL(string: cleaned) else { return }
            options.append(SocialMediaOption(
                qualityLabel: label, url: mediaURL, fileExtension: "mp4",
                isAudio: false, headers: headers))
        }

        for key in ["browser_native_hd_url", "playable_url_quality_hd", "hd_src"] {
            for raw in regexAll("\"\(key)\"\\s*:\\s*\"([^\"]+)\"", in: html) {
                add(raw, label: "HD")
            }
        }
        for key in ["browser_native_sd_url", "playable_url_quality_sd", "sd_src",
                    "playable_url"] {
            for raw in regexAll("\"\(key)\"\\s*:\\s*\"([^\"]+)\"", in: html) {
                add(raw, label: "SD")
            }
        }
        if options.isEmpty {
            add(metaContent(html, property: "og:video"), label: "Video")
            add(metaContent(html, property: "og:video:url"), label: "Video")
            add(metaContent(html, property: "og:video:secure_url"), label: "Video")
        }
        if title == "Facebook video",
           let name = regexFirst("\"name\"\\s*:\\s*\"([^\"]{3,120})\"", in: html) {
            title = unescapeJSONString(name)
        }

        var seen = Set<String>()
        options = options.filter { seen.insert($0.url.absoluteString).inserted }
        guard !options.isEmpty else {
            throw SocialError.privateOrLogin(
                "Facebook didn't expose this video publicly — it may need a login or be private.")
        }
        return SocialResult(platform: .facebook, title: title, author: nil,
                            thumbnailURL: thumbnail, options: Array(options.prefix(4)),
                            sourceURL: finalURL)
    }
}

// MARK: - Spotify (official 30s preview only)

extension SocialExtractor {
    static func resolveSpotify(_ url: URL) async throws -> SocialResult {
        var target = url
        if url.host?.lowercased() == "spotify.link" {
            let (_, finalURL) = try await fetch(url, headers: ["User-Agent": mobileUA])
            target = finalURL
        }
        let parts = pathComponents(target)
        // Locale prefix segments (intl-de) may precede the type.
        guard let typeIndex = parts.firstIndex(where: {
            ["track", "episode", "album", "playlist"].contains($0.lowercased())
        }), typeIndex + 1 < parts.count else {
            throw SocialError.unsupported("That Spotify link isn't a track.")
        }
        let type = parts[typeIndex].lowercased()
        let id = parts[typeIndex + 1]
        if type == "album" || type == "playlist" {
            throw SocialError.unsupported(
                "Open a single track from that \(type) and share its link — Gimme grabs the track preview.")
        }

        let embed = URL(string: "https://open.spotify.com/embed/\(type)/\(id)")!
        let (html, _) = try await fetchText(embed, headers: ["User-Agent": desktopUA])

        var title = "Spotify track"
        var author: String?
        var thumbnail = metaContent(html, property: "og:image").flatMap(URL.init(string:))
        var previewURL: URL?

        if let raw = regexFirst(
            "(?s)<script[^>]*id=\"__NEXT_DATA__\"[^>]*>(.*?)</script>", in: html),
           let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for preview in findDicts(in: json, withKeys: ["audioPreview"]) {
                if let rawURL = string(dict(preview["audioPreview"])?["url"]),
                   let mediaURL = URL(string: rawURL) {
                    previewURL = mediaURL
                    break
                }
            }
            for entity in findDicts(in: json, withKeys: ["name", "artists"]) {
                if let name = string(entity["name"]) { title = name }
                let artists = array(entity["artists"])
                    .compactMap { string($0["name"]) }
                if !artists.isEmpty { author = artists.joined(separator: ", ") }
                let images = array(dict(entity["visualIdentity"])?["image"])
                if let rawURL = images.last.flatMap({ string($0["url"]) }) {
                    thumbnail = URL(string: rawURL) ?? thumbnail
                }
                if author != nil { break }
            }
        }
        if previewURL == nil,
           let raw = regexFirst("(https://p\\.scdn\\.co/mp3-preview/[A-Za-z0-9]+)", in: html) {
            previewURL = URL(string: raw)
        }
        if title == "Spotify track",
           let ogTitle = metaContent(html, property: "og:title") {
            title = ogTitle
        }

        guard let previewURL else {
            throw SocialError.notFound(
                "Spotify has no preview clip for this \(type) (full tracks are DRM-protected).")
        }
        if let author { title = "\(author) - \(title)" }
        let option = SocialMediaOption(
            qualityLabel: "30s Preview", url: previewURL, fileExtension: "mp3",
            isAudio: true, headers: ["User-Agent": desktopUA])
        return SocialResult(platform: .spotify, title: title, author: author,
                            thumbnailURL: thumbnail, options: [option], sourceURL: target)
    }
}

// MARK: - Coordinator + quality picker

/// Owns the resolve → pick → download flow for social links. ContentView
/// sets `onPick`; every entry point (paste bar, browser, clipboard, share
/// extension) just calls `handle(_:)`.
@MainActor
final class SocialCoordinator: ObservableObject {
    @Published var resolvingPlatform: SocialPlatform?
    @Published var result: SocialResult?
    @Published var errorMessage: String?

    var onPick: ((SocialMediaOption, SocialResult) -> Void)?

    func handle(_ url: URL) {
        guard resolvingPlatform == nil else { return }
        resolvingPlatform = SocialExtractor.platform(for: url)
        Task {
            do {
                let resolved = try await SocialExtractor.resolve(url)
                resolvingPlatform = nil
                if resolved.options.count == 1, let only = resolved.options.first {
                    onPick?(only, resolved)
                } else {
                    result = resolved
                }
            } catch {
                resolvingPlatform = nil
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }
}

struct SocialPickerSheet: View {
    @Environment(\.gimmeAccent) private var accent
    @Environment(\.dismiss) private var dismiss
    let result: SocialResult
    let onPick: (SocialMediaOption) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        AsyncImage(url: result.thumbnailURL) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            Image(systemName: result.platform.systemImage)
                                .font(.title2)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(result.title)
                                .font(.headline)
                                .lineLimit(3)
                            Text(result.author.map { "\(result.platform.rawValue) · \($0)" }
                                 ?? result.platform.rawValue)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 4)
                }
                Section("Quality") {
                    ForEach(result.options) { option in
                        Button {
                            dismiss()
                            onPick(option)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: option.isAudio
                                      ? "music.note"
                                      : (option.isImage ? "photo" : "film"))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.qualityLabel)
                                        .foregroundStyle(.primary)
                                    Text(detail(for: option))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "arrow.down.circle.fill")
                                    .foregroundStyle(accent)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(GimmeBackground())
            .navigationTitle("Download")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func detail(for option: SocialMediaOption) -> String {
        var parts = [option.fileExtension.uppercased()]
        if let size = option.sizeBytes, size > 0 {
            parts.append(Format.bytes(size))
        }
        if result.platform == .spotify {
            parts.append("official preview clip")
        }
        return parts.joined(separator: " · ")
    }
}
