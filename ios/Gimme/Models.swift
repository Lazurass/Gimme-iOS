import Foundation

enum DownloadState: String, Codable {
    case queued
    case downloading
    case paused
    case completed
    case failed

    var label: String {
        switch self {
        case .queued: return "Queued"
        case .downloading: return "Downloading"
        case .paused: return "Paused"
        case .completed: return "Done"
        case .failed: return "Failed"
        }
    }
}

struct DownloadRecord: Identifiable, Codable, Equatable {
    var id: UUID
    var urlString: String
    var filename: String
    var state: DownloadState
    var bytesDownloaded: Int64
    /// 0 (or negative) means the server did not tell us the total size.
    var totalBytes: Int64
    var createdAt: Date
    var completedAt: Date?
    var errorMessage: String?
    /// Filename inside the download folder once completed.
    var localFilename: String?
    /// Absolute path of the finished file (custom download folder support).
    /// Optional so records saved by older builds still decode.
    var localPath: String?
    /// Extra request headers (Cookie / Referer / User-Agent) captured from the
    /// in-app browser so logged-in downloads keep working on resume/retry.
    /// Stored only in this app's Documents folder on this device.
    var headers: [String: String]

    var url: URL? { URL(string: urlString) }

    var progress: Double? {
        guard totalBytes > 0 else { return nil }
        return min(1.0, Double(bytesDownloaded) / Double(totalBytes))
    }

    var isActive: Bool { state == .downloading || state == .queued }
}

struct Bookmark: Identifiable, Codable, Equatable {
    var id: UUID
    var title: String
    var urlString: String
    var createdAt: Date
}

struct HistoryEntry: Identifiable, Codable, Equatable {
    var id: UUID
    var title: String
    var urlString: String
    var visitedAt: Date
}

enum Format {
    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, value), countStyle: .file)
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
    }

    /// "0 KB" instead of "0 B" / "Zero KB" for stat tiles.
    static func bytesOrZero(_ value: Int64) -> String {
        value <= 0 ? "0 KB" : bytes(value)
    }

    /// Speed that always renders, e.g. "0 KB/s" when idle.
    static func speedOrZero(_ bytesPerSecond: Double) -> String {
        bytesPerSecond > 0 ? speed(bytesPerSecond) : "0 KB/s"
    }

    /// Fixed two-decimal gigabytes for the Storage card, e.g. "36.54 GB".
    static func gigabytes(_ value: Int64) -> String {
        String(format: "%.2f GB", Double(max(0, value)) / 1_000_000_000)
    }
}

enum FileKind {
    case video, audio, image, other

    static func of(filename: String) -> FileKind {
        let ext = (filename as NSString).pathExtension.lowercased()
        if ["mp4", "mov", "m4v", "mkv", "webm", "avi", "mpg", "mpeg", "3gp"].contains(ext) { return .video }
        if ["mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "aiff"].contains(ext) { return .audio }
        if ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tiff", "svg"].contains(ext) { return .image }
        return .other
    }

    var systemImage: String {
        switch self {
        case .video: return "film"
        case .audio: return "music.note"
        case .image: return "photo"
        case .other: return "doc"
        }
    }
}
