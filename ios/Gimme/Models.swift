import Foundation

enum DownloadState: String, Codable {
    case queued
    case scheduled
    case downloading
    case paused
    case completed
    case failed

    var label: String {
        switch self {
        case .queued: return "Queued"
        case .scheduled: return "Scheduled"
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
    /// Content-Type seen on the response, used to restore a missing file
    /// extension at completion. Optional for old records.
    var mimeType: String?
    /// Persisted segmented-download state; non-nil while a multi-connection
    /// download is in progress/paused/failed so it can resume after relaunch.
    var segmentState: SegmentedState?
    /// Set when this download duplicates an earlier record (same URL, or
    /// same filename+size, or same SHA-256 once computed).
    var duplicateOf: UUID?
    /// SHA-256 hex, stored after the user runs Verify checksum.
    var sha256: String?
    /// True while the file sits in the auth-gated Locked folder.
    var isLocked: Bool?
    /// True for downloads resolved from a social post (YouTube/TikTok/…).
    /// Optional so records saved by older builds still decode.
    var isSocial: Bool?
    /// True once a social video/image was also saved into Photos.
    var savedToPhotos: Bool?
    /// ZIP handling chosen at add time: "stream" (never store the zip),
    /// "extractDelete" (download, extract, delete zip), nil = normal.
    var archiveMode: String?
    /// Folder a stream-extract is writing into (resume + cleanup).
    var extractedPath: String?
    /// Don't start until this other download has finished.
    var afterID: UUID?

    var url: URL? { URL(string: urlString) }

    /// Connections in use when segmented, for the row badge ("8×").
    var segmentedConnections: Int? {
        guard let segmentState, state == .downloading || state == .paused else { return nil }
        return segmentState.connections
    }

    var progress: Double? {
        guard totalBytes > 0 else { return nil }
        return min(1.0, Double(bytesDownloaded) / Double(totalBytes))
    }

    var isActive: Bool { state == .downloading || state == .queued }
}

/// One byte-range slice of a segmented download.
struct DownloadSegment: Codable, Equatable {
    var start: Int64
    /// Inclusive end offset.
    var end: Int64
    var downloaded: Int64

    var length: Int64 { end - start + 1 }
    var isComplete: Bool { downloaded >= length }
    var nextOffset: Int64 { start + downloaded }
}

/// Everything needed to resume a segmented download after pause/relaunch.
/// The partial file lives at Documents/Segmented/<record-id>.part.
struct SegmentedState: Codable, Equatable {
    var totalBytes: Int64
    var connections: Int
    var segments: [DownloadSegment]
    /// Filename from Content-Disposition seen during the probe, if any.
    var responseFilename: String?
    var mimeType: String?

    var bytesDownloaded: Int64 { segments.reduce(0) { $0 + $1.downloaded } }
    var isComplete: Bool { segments.allSatisfy { $0.isComplete } }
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
    // Shared formatter: the class-method variant allocates a new
    // ByteCountFormatter on every call, and these run per row per render.
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()
    private static let formatterLock = NSLock()

    private static func byteCount(_ value: Int64) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return byteFormatter.string(fromByteCount: max(0, value))
    }

    static func bytes(_ value: Int64) -> String {
        byteCount(value)
    }

    static func eta(bytesLeft: Int64, speed: Double) -> String {
        guard bytesLeft > 0, speed > 0 else { return "" }
        let seconds = Int(Double(bytesLeft) / speed)
        if seconds < 60 { return "~\(max(seconds, 1))s left" }
        if seconds < 3600 { return "~\(seconds / 60)m \(seconds % 60)s left" }
        return "~\(seconds / 3600)h \((seconds % 3600) / 60)m left"
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0 else { return "" }
        return byteCount(Int64(bytesPerSecond)) + "/s"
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
