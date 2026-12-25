import Compression
import Foundation
import UnrarKit

/// Unified archive extraction: ZIP/IPA, TAR, GZIP, TAR.GZ/TGZ and ISO9660
/// are pure Swift; RAR goes through UnrarKit (the UnRAR engine — RAR's
/// compression is proprietary, so no honest pure-Swift implementation
/// exists). 7z and Zstandard are not supported and say so.
///
/// Every format applies the same zip-slip protection: entry paths are
/// normalized and anything escaping the destination folder is rejected.
enum ArchiveFormat: String {
    case zip = "ZIP"
    case tar = "TAR"
    case gzip = "GZIP"
    case tarGzip = "TAR.GZ"
    case iso = "ISO"
    case rar = "RAR"

    static let supportedExtensions: Set<String> = [
        "zip", "ipa", "tar", "gz", "tgz", "iso", "rar",
    ]

    static func isArchive(filename: String) -> Bool {
        let lower = filename.lowercased()
        if lower.hasSuffix(".tar.gz") { return true }
        return supportedExtensions.contains((lower as NSString).pathExtension)
    }
}

enum ArchiveError: LocalizedError {
    case unsupported(String)
    case corrupt(String)
    case encrypted
    case cancelled

    var errorDescription: String? {
        switch self {
        case .unsupported(let message): return message
        case .corrupt(let message): return "Archive looks damaged: \(message)"
        case .encrypted:
            return "This archive is password-protected. Gimme can't extract encrypted archives yet."
        case .cancelled: return "Extraction cancelled."
        }
    }
}

/// Thread-safe cancellation flag shared with the progress sheet.
final class ArchiveExtractControl {
    private let lock = NSLock()
    private var _cancelled = false
    var cancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }
    func cancel() {
        lock.lock(); _cancelled = true; lock.unlock()
    }
    func check() throws {
        if cancelled { throw ArchiveError.cancelled }
    }
}

struct ArchiveExtractResult {
    let destination: URL
    let fileCount: Int
    let format: ArchiveFormat
}

enum ArchiveExtractor {
    typealias Progress = (_ fraction: Double?, _ label: String) -> Void

    /// Extract `archive` into a new folder next to it named after the
    /// archive. Runs synchronously — call off the main thread.
    static func extract(archive: URL, control: ArchiveExtractControl,
                        progress: @escaping Progress) throws -> ArchiveExtractResult {
        let format = try detectFormat(archive)
        let parent = archive.deletingLastPathComponent()
        let base = baseName(of: archive)
        let destination = dedupedFolder(base, in: parent)
        try FileManager.default.createDirectory(at: destination,
                                                withIntermediateDirectories: true)
        do {
            let count: Int
            switch format {
            case .zip:
                count = try ZipExtractor.extract(archive, into: destination,
                                                 control: control, progress: progress)
            case .tar:
                count = try TarExtractor.extract(archive, into: destination,
                                                 control: control, progress: progress)
            case .gzip:
                count = try GzipExtractor.extractSingle(archive, into: destination,
                                                        control: control, progress: progress)
            case .tarGzip:
                count = try GzipExtractor.extractTarGzip(archive, into: destination,
                                                         control: control, progress: progress)
            case .iso:
                count = try IsoExtractor.extract(archive, into: destination,
                                                 control: control, progress: progress)
            case .rar:
                count = try RarExtractor.extract(archive, into: destination,
                                                 control: control, progress: progress)
            }
            progress(1, "Done")
            return ArchiveExtractResult(destination: destination,
                                        fileCount: count, format: format)
        } catch {
            // Don't leave a half-extracted folder behind.
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    static func detectFormat(_ archive: URL) throws -> ArchiveFormat {
        let name = archive.lastPathComponent.lowercased()
        let ext = (name as NSString).pathExtension
        let head = (try? readBytes(archive, offset: 0, count: 8)) ?? Data()

        if head.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) || ext == "7z" {
            throw ArchiveError.unsupported(
                "7z archives aren't supported yet. Supported: ZIP, IPA, TAR, GZ, TAR.GZ, ISO, RAR.")
        }
        if head.starts(with: [0x28, 0xB5, 0x2F, 0xFD]) || ext == "zst" || ext == "zar" {
            throw ArchiveError.unsupported(
                "Zstandard (.zst) archives aren't supported yet. Supported: ZIP, IPA, TAR, GZ, TAR.GZ, ISO, RAR.")
        }
        if head.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) || ext == "rar" {
            return .rar
        }
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04])
            || head.starts(with: [0x50, 0x4B, 0x05, 0x06])
            || head.starts(with: [0x50, 0x4B, 0x07, 0x08]) {
            return .zip
        }
        if head.starts(with: [0x1F, 0x8B]) {
            return (name.hasSuffix(".tar.gz") || ext == "tgz") ? .tarGzip : .gzip
        }
        if let cd = try? readBytes(archive, offset: 32769, count: 5),
           cd == Data("CD001".utf8) {
            return .iso
        }
        if let magic = try? readBytes(archive, offset: 257, count: 5),
           magic == Data("ustar".utf8) {
            return .tar
        }
        switch ext {
        case "zip", "ipa": return .zip
        case "tar": return .tar
        case "tgz": return .tarGzip
        case "gz": return name.hasSuffix(".tar.gz") ? .tarGzip : .gzip
        case "iso": return .iso
        default:
            throw ArchiveError.unsupported(
                "That file type can't be extracted. Supported: ZIP, IPA, TAR, GZ, TAR.GZ, ISO, RAR.")
        }
    }

    // MARK: Shared helpers

    static func baseName(of archive: URL) -> String {
        var name = archive.lastPathComponent
        let lower = name.lowercased()
        if lower.hasSuffix(".tar.gz") {
            name = String(name.dropLast(7))
        } else if !(name as NSString).pathExtension.isEmpty {
            name = (name as NSString).deletingPathExtension
        }
        let clean = DownloadManager.sanitizeFilename(name)
        return clean.isEmpty ? "Extracted" : clean
    }

    static func dedupedFolder(_ base: String, in parent: URL) -> URL {
        var candidate = parent.appendingPathComponent(base, isDirectory: true)
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = parent.appendingPathComponent("\(base)-\(counter)", isDirectory: true)
            counter += 1
        }
        return candidate
    }

    /// Resolve an archive entry path inside `destination`, rejecting
    /// absolute paths and ".." escapes (zip-slip). Returns nil to skip.
    static func safeDestination(entryPath: String, in destination: URL) -> URL? {
        var path = entryPath.replacingOccurrences(of: "\\", with: "/")
        while path.hasPrefix("/") { path.removeFirst() }
        // Strip a Windows drive prefix like "C:/".
        if path.count > 2, path[path.index(path.startIndex, offsetBy: 1)] == ":" {
            path = String(path.dropFirst(2))
            while path.hasPrefix("/") { path.removeFirst() }
        }
        var components: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                // Any parent traversal is rejected outright.
                return nil
            }
            components.append(String(part))
        }
        guard !components.isEmpty else { return nil }
        if components.first == "__MACOSX" { return nil }
        var url = destination
        for component in components {
            url.appendPathComponent(component)
        }
        // Final belt-and-braces containment check.
        let destPath = destination.standardizedFileURL.path
        guard url.standardizedFileURL.path.hasPrefix(destPath + "/") else { return nil }
        return url
    }

    static func readBytes(_ url: URL, offset: UInt64, count: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        return handle.readData(ofLength: count)
    }

    static func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    /// Stream-copy `length` bytes from `handle` (already seeked) to a new
    /// file at `destination`, in chunks.
    static func copyStream(from handle: FileHandle, length: Int64,
                           to destination: URL, control: ArchiveExtractControl,
                           onChunk: (Int64) -> Void = { _ in }) throws {
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: destination.path, contents: Data())
        let out = try FileHandle(forWritingTo: destination)
        defer { try? out.close() }
        var remaining = length
        while remaining > 0 {
            try control.check()
            let wanted = Int(min(Int64(256 * 1024), remaining))
            let chunk = handle.readData(ofLength: wanted)
            if chunk.isEmpty {
                throw ArchiveError.corrupt("unexpected end of file")
            }
            try out.write(contentsOf: chunk)
            remaining -= Int64(chunk.count)
            onChunk(Int64(chunk.count))
        }
    }
}

// MARK: - Little-endian readers

extension Data {
    func u16le(_ offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }
    func u32le(_ offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return UInt32(self[offset]) | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16) | (UInt32(self[offset + 3]) << 24)
    }
    func u64le(_ offset: Int) -> UInt64 {
        guard offset + 8 <= count else { return 0 }
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(self[offset + i]) << (8 * i) }
        return value
    }
    func u16be(_ offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return (UInt16(self[offset]) << 8) | UInt16(self[offset + 1])
    }
    func u32be(_ offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return (UInt32(self[offset]) << 24) | (UInt32(self[offset + 1]) << 16)
            | (UInt32(self[offset + 2]) << 8) | UInt32(self[offset + 3])
    }
}

// MARK: - ZIP / IPA

enum ZipExtractor {
    private struct Entry {
        var name: String
        var method: UInt16
        var flags: UInt16
        var compressedSize: Int64
        var uncompressedSize: Int64
        var localHeaderOffset: Int64
        var externalAttributes: UInt32
        var isDirectory: Bool { name.hasSuffix("/") }
        var isSymlink: Bool {
            // Unix file type in the high 16 bits of external attributes.
            (externalAttributes >> 16) & 0o170000 == 0o120000
        }
    }

    static func extract(_ archive: URL, into destination: URL,
                        control: ArchiveExtractControl,
                        progress: @escaping ArchiveExtractor.Progress) throws -> Int {
        let entries = try readCentralDirectory(archive)
        let totalCompressed = max(1, entries.reduce(0) { $0 + $1.compressedSize })
        var doneCompressed: Int64 = 0
        var fileCount = 0
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }

        for entry in entries {
            try control.check()
            progress(Double(doneCompressed) / Double(totalCompressed),
                     "ZIP · \(entry.name)")
            doneCompressed += entry.compressedSize
            if entry.flags & 0x0001 != 0 { throw ArchiveError.encrypted }
            if entry.isSymlink { continue }
            guard let target = ArchiveExtractor.safeDestination(entryPath: entry.name,
                                                                in: destination) else {
                continue
            }
            if entry.isDirectory {
                try FileManager.default.createDirectory(at: target,
                                                        withIntermediateDirectories: true)
                continue
            }
            // Local header: fixed 30 bytes + name + extra, then data.
            try handle.seek(toOffset: UInt64(entry.localHeaderOffset))
            let local = handle.readData(ofLength: 30)
            guard local.count == 30, local.u32le(0) == 0x04034B50 else {
                throw ArchiveError.corrupt("bad local header for \(entry.name)")
            }
            let nameLength = Int(local.u16le(26))
            let extraLength = Int(local.u16le(28))
            try handle.seek(toOffset: UInt64(entry.localHeaderOffset + 30
                                             + Int64(nameLength + extraLength)))

            switch entry.method {
            case 0: // stored
                try ArchiveExtractor.copyStream(from: handle,
                                                length: entry.compressedSize,
                                                to: target, control: control)
            case 8: // deflate (raw RFC1951; Foundation .zlib is raw deflate)
                try inflateStream(from: handle, compressedLength: entry.compressedSize,
                                  expectedSize: entry.uncompressedSize,
                                  to: target, control: control)
            default:
                throw ArchiveError.unsupported(
                    "ZIP compression method \(entry.method) isn't supported (only stored/deflate).")
            }
            fileCount += 1
        }
        return fileCount
    }

    /// Stream raw-deflate data through Foundation's Compression filter.
    /// Note: Apple's `.zlib` algorithm is raw DEFLATE without the zlib
    /// header/trailer, which is exactly what ZIP stores.
    static func inflateStream(from handle: FileHandle, compressedLength: Int64,
                              expectedSize: Int64, to target: URL,
                              control: ArchiveExtractControl) throws {
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: target.path, contents: Data())
        let out = try FileHandle(forWritingTo: target)
        defer { try? out.close() }
        var written: Int64 = 0
        var writeError: Error?
        let filter = try OutputFilter(.decompress, using: .zlib) { data in
            guard let data, !data.isEmpty else { return }
            do {
                try out.write(contentsOf: data)
                written += Int64(data.count)
            } catch {
                writeError = error
            }
        }
        var remaining = compressedLength
        while remaining > 0 {
            try control.check()
            let wanted = Int(min(Int64(256 * 1024), remaining))
            let chunk = handle.readData(ofLength: wanted)
            if chunk.isEmpty { throw ArchiveError.corrupt("unexpected end of ZIP data") }
            try filter.write(chunk)
            remaining -= Int64(chunk.count)
        }
        try filter.finalize()
        if let writeError { throw writeError }
        if expectedSize > 0, written != expectedSize {
            throw ArchiveError.corrupt(
                "size mismatch (\(written) of \(expectedSize) bytes)")
        }
    }

    private static func readCentralDirectory(_ archive: URL) throws -> [Entry] {
        let size = ArchiveExtractor.fileSize(archive)
        guard size >= 22 else { throw ArchiveError.corrupt("file too small") }
        let tailLength = Int(min(size, 22 + 65536))
        let tail = try ArchiveExtractor.readBytes(
            archive, offset: UInt64(size - Int64(tailLength)), count: tailLength)
        // Find End Of Central Directory record (signature PK\x05\x06),
        // scanning backwards past any archive comment.
        var eocdOffset: Int?
        if tail.count >= 22 {
            for i in stride(from: tail.count - 22, through: 0, by: -1) {
                if tail.u32le(i) == 0x06054B50 {
                    eocdOffset = i
                    break
                }
            }
        }
        guard let eocd = eocdOffset else {
            throw ArchiveError.corrupt("no ZIP central directory found")
        }
        var entryCount = Int(tail.u16le(eocd + 10))
        var directorySize = Int64(tail.u32le(eocd + 12))
        var directoryOffset = Int64(tail.u32le(eocd + 16))

        // ZIP64 locator/record when counts or offsets overflow 32 bits.
        if entryCount == 0xFFFF || directoryOffset == 0xFFFF_FFFF
            || directorySize == 0xFFFF_FFFF {
            let locatorPos = size - Int64(tailLength) + Int64(eocd) - 20
            guard locatorPos >= 0,
                  let locator = try? ArchiveExtractor.readBytes(
                    archive, offset: UInt64(locatorPos), count: 20),
                  locator.count == 20, locator.u32le(0) == 0x07064B50 else {
                throw ArchiveError.corrupt("ZIP64 locator missing")
            }
            let zip64Offset = Int64(locator.u64le(8))
            let record = try ArchiveExtractor.readBytes(archive,
                                                        offset: UInt64(zip64Offset),
                                                        count: 56)
            guard record.count == 56, record.u32le(0) == 0x06064B50 else {
                throw ArchiveError.corrupt("ZIP64 record missing")
            }
            entryCount = Int(record.u64le(32))
            directorySize = Int64(record.u64le(40))
            directoryOffset = Int64(record.u64le(48))
        }

        guard directoryOffset >= 0, directorySize >= 0,
              directoryOffset + directorySize <= size else {
            throw ArchiveError.corrupt("central directory out of bounds")
        }
        let directory = try ArchiveExtractor.readBytes(
            archive, offset: UInt64(directoryOffset), count: Int(directorySize))
        var entries: [Entry] = []
        var pos = 0
        while pos + 46 <= directory.count, entries.count < entryCount {
            guard directory.u32le(pos) == 0x02014B50 else {
                throw ArchiveError.corrupt("bad central directory entry")
            }
            let flags = directory.u16le(pos + 8)
            let method = directory.u16le(pos + 10)
            var compressed = Int64(directory.u32le(pos + 20))
            var uncompressed = Int64(directory.u32le(pos + 24))
            let nameLength = Int(directory.u16le(pos + 28))
            let extraLength = Int(directory.u16le(pos + 30))
            let commentLength = Int(directory.u16le(pos + 32))
            let externalAttributes = directory.u32le(pos + 38)
            var localOffset = Int64(directory.u32le(pos + 42))
            let nameStart = pos + 46
            guard nameStart + nameLength + extraLength + commentLength <= directory.count else {
                throw ArchiveError.corrupt("truncated central directory")
            }
            let nameData = directory.subdata(in: nameStart..<(nameStart + nameLength))
            // Bit 11 = UTF-8 names; otherwise approximate legacy encodings.
            let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1) ?? ""
            // ZIP64 extra field (0x0001) carries overflowing values in order:
            // uncompressed, compressed, local offset, disk.
            var extraPos = nameStart + nameLength
            let extraEnd = extraPos + extraLength
            while extraPos + 4 <= extraEnd {
                let fieldID = directory.u16le(extraPos)
                let fieldSize = Int(directory.u16le(extraPos + 2))
                let fieldStart = extraPos + 4
                if fieldID == 0x0001 {
                    var cursor = fieldStart
                    if uncompressed == 0xFFFF_FFFF {
                        uncompressed = Int64(directory.u64le(cursor)); cursor += 8
                    }
                    if compressed == 0xFFFF_FFFF {
                        compressed = Int64(directory.u64le(cursor)); cursor += 8
                    }
                    if localOffset == 0xFFFF_FFFF {
                        localOffset = Int64(directory.u64le(cursor)); cursor += 8
                    }
                }
                extraPos = fieldStart + fieldSize
            }
            entries.append(Entry(name: name, method: method, flags: flags,
                                 compressedSize: compressed,
                                 uncompressedSize: uncompressed,
                                 localHeaderOffset: localOffset,
                                 externalAttributes: externalAttributes))
            pos = nameStart + nameLength + extraLength + commentLength
        }
        return entries
    }
}

// MARK: - TAR

enum TarExtractor {
    static func extract(_ archive: URL, into destination: URL,
                        control: ArchiveExtractControl,
                        progress: @escaping ArchiveExtractor.Progress) throws -> Int {
        let totalSize = max(1, ArchiveExtractor.fileSize(archive))
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        var offset: Int64 = 0
        var fileCount = 0
        var pendingLongName: String?
        var pendingPaxPath: String?

        while true {
            try control.check()
            try handle.seek(toOffset: UInt64(offset))
            let header = handle.readData(ofLength: 512)
            if header.count < 512 { break }
            if header.allSatisfy({ $0 == 0 }) { break } // end-of-archive blocks

            let name = pendingPaxPath ?? pendingLongName ?? ustarName(header)
            pendingLongName = nil
            pendingPaxPath = nil
            let size = parseSize(header)
            let typeFlag = header[156]
            let dataOffset = offset + 512
            progress(Double(offset) / Double(totalSize), "TAR · \(name)")

            switch typeFlag {
            case UInt8(ascii: "L"): // GNU long name for next entry
                try handle.seek(toOffset: UInt64(dataOffset))
                let data = handle.readData(ofLength: Int(size))
                pendingLongName = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
            case UInt8(ascii: "x"), UInt8(ascii: "g"): // pax extended header
                try handle.seek(toOffset: UInt64(dataOffset))
                let data = handle.readData(ofLength: Int(size))
                if typeFlag == UInt8(ascii: "x") {
                    pendingPaxPath = paxPath(data)
                }
            case UInt8(ascii: "5"): // directory
                if let target = ArchiveExtractor.safeDestination(entryPath: name,
                                                                 in: destination) {
                    try FileManager.default.createDirectory(at: target,
                                                            withIntermediateDirectories: true)
                }
            case 0, UInt8(ascii: "0"), UInt8(ascii: "7"): // regular file
                if let target = ArchiveExtractor.safeDestination(entryPath: name,
                                                                 in: destination) {
                    try handle.seek(toOffset: UInt64(dataOffset))
                    try ArchiveExtractor.copyStream(from: handle, length: size,
                                                    to: target, control: control)
                    fileCount += 1
                }
            default:
                // Symlinks/hardlinks/devices/fifos are skipped, never created.
                break
            }
            offset = dataOffset + ((size + 511) / 512) * 512
        }
        return fileCount
    }

    private static func ustarName(_ header: Data) -> String {
        func field(_ start: Int, _ length: Int) -> String {
            let slice = header.subdata(in: start..<(start + length))
            let bytes = slice.prefix(while: { $0 != 0 })
            return String(data: Data(bytes), encoding: .utf8)
                ?? String(data: Data(bytes), encoding: .isoLatin1) ?? ""
        }
        let name = field(0, 100)
        // ustar prefix field (155 bytes at 345) joins with "/".
        if header.count >= 512,
           String(data: header.subdata(in: 257..<262), encoding: .ascii) == "ustar" {
            let prefix = field(345, 155)
            if !prefix.isEmpty { return prefix + "/" + name }
        }
        return name
    }

    private static func parseSize(_ header: Data) -> Int64 {
        // Base-256 (binary) size when the high bit of the first byte is set.
        if header[124] & 0x80 != 0 {
            var value: Int64 = Int64(header[124] & 0x7F)
            for i in 125..<136 {
                value = (value << 8) | Int64(header[i])
            }
            return value
        }
        let text = String(data: header.subdata(in: 124..<136), encoding: .ascii) ?? ""
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: " \0"))
        return Int64(trimmed, radix: 8) ?? 0
    }

    /// pax records: "<len> <key>=<value>\n" repeated; we only need path.
    private static func paxPath(_ data: Data) -> String? {
        var pos = 0
        while pos < data.count {
            guard let space = data[pos...].firstIndex(of: UInt8(ascii: " ")),
                  let lengthText = String(data: data[pos..<space], encoding: .ascii),
                  let length = Int(lengthText), length > 0,
                  pos + length <= data.count else { return nil }
            let record = data[(space + 1)..<(pos + length)]
            if let text = String(data: Data(record), encoding: .utf8),
               text.hasPrefix("path=") {
                return String(text.dropFirst(5))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
            }
            pos += length
        }
        return nil
    }
}

// MARK: - GZIP / TAR.GZ

enum GzipExtractor {
    /// Offset where the raw deflate payload starts, after the gzip header.
    private static func payloadOffset(_ handle: FileHandle) throws -> Int64 {
        try handle.seek(toOffset: 0)
        let head = handle.readData(ofLength: 10)
        guard head.count == 10, head[0] == 0x1F, head[1] == 0x8B, head[2] == 8 else {
            throw ArchiveError.corrupt("not a gzip file")
        }
        let flags = head[3]
        var offset: Int64 = 10
        func skipBytes(_ count: Int) throws {
            try handle.seek(toOffset: UInt64(offset))
            let data = handle.readData(ofLength: count)
            guard data.count == count else { throw ArchiveError.corrupt("truncated gzip header") }
            offset += Int64(count)
        }
        func skipZeroTerminated() throws {
            while true {
                try handle.seek(toOffset: UInt64(offset))
                let byte = handle.readData(ofLength: 1)
                guard byte.count == 1 else { throw ArchiveError.corrupt("truncated gzip header") }
                offset += 1
                if byte[0] == 0 { break }
            }
        }
        if flags & 0x04 != 0 { // FEXTRA
            try handle.seek(toOffset: UInt64(offset))
            let lenData = handle.readData(ofLength: 2)
            guard lenData.count == 2 else { throw ArchiveError.corrupt("truncated gzip header") }
            offset += 2
            try skipBytes(Int(lenData.u16le(0)))
        }
        if flags & 0x08 != 0 { try skipZeroTerminated() } // FNAME
        if flags & 0x10 != 0 { try skipZeroTerminated() } // FCOMMENT
        if flags & 0x02 != 0 { try skipBytes(2) }         // FHCRC
        return offset
    }

    /// Decompress the gzip payload (minus 8-byte CRC/ISIZE trailer) to a file.
    private static func decompress(_ archive: URL, to target: URL,
                                   control: ArchiveExtractControl,
                                   progress: @escaping ArchiveExtractor.Progress,
                                   label: String) throws {
        let totalSize = ArchiveExtractor.fileSize(archive)
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        let start = try payloadOffset(handle)
        let payloadLength = totalSize - start - 8
        guard payloadLength > 0 else { throw ArchiveError.corrupt("gzip payload missing") }
        try handle.seek(toOffset: UInt64(start))
        // expectedSize 0 = unknown (ISIZE is modulo 2^32); inflate verifies
        // stream integrity itself.
        var readSoFar: Int64 = 0
        try ZipExtractor.inflateStream(from: handle, compressedLength: payloadLength,
                                       expectedSize: 0, to: target, control: control)
        readSoFar = payloadLength
        progress(Double(readSoFar) / Double(max(1, payloadLength)), label)
    }

    static func extractSingle(_ archive: URL, into destination: URL,
                              control: ArchiveExtractControl,
                              progress: @escaping ArchiveExtractor.Progress) throws -> Int {
        var name = archive.lastPathComponent
        if name.lowercased().hasSuffix(".gz") { name = String(name.dropLast(3)) }
        if name.isEmpty { name = "extracted" }
        guard let target = ArchiveExtractor.safeDestination(entryPath: name,
                                                            in: destination) else {
            throw ArchiveError.corrupt("bad output filename")
        }
        progress(nil, "GZIP · \(name)")
        try decompress(archive, to: target, control: control,
                       progress: progress, label: "GZIP · \(name)")
        return 1
    }

    static func extractTarGzip(_ archive: URL, into destination: URL,
                               control: ArchiveExtractControl,
                               progress: @escaping ArchiveExtractor.Progress) throws -> Int {
        // Decompress to a temp .tar first (streaming, bounded memory),
        // then run the TAR extractor over it.
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("gimme-\(UUID().uuidString).tar")
        defer { try? FileManager.default.removeItem(at: temp) }
        progress(nil, "TAR.GZ · decompressing")
        try decompress(archive, to: temp, control: control,
                       progress: { _, _ in }, label: "TAR.GZ")
        return try TarExtractor.extract(temp, into: destination,
                                        control: control, progress: progress)
    }
}

// MARK: - ISO9660 (Joliet preferred, Rock Ridge NM when present)

enum IsoExtractor {
    private struct DirRecord {
        var extent: Int64
        var size: Int64
        var isDirectory: Bool
        var isMultiExtent: Bool
        var name: String
    }

    private static let sectorSize: Int64 = 2048

    static func extract(_ archive: URL, into destination: URL,
                        control: ArchiveExtractControl,
                        progress: @escaping ArchiveExtractor.Progress) throws -> Int {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }

        // Scan volume descriptors from sector 16; prefer a Joliet
        // supplementary descriptor (long Unicode names) over primary.
        var primaryRoot: Data?
        var jolietRoot: Data?
        var sector: Int64 = 16
        while sector < 64 {
            try handle.seek(toOffset: UInt64(sector * sectorSize))
            let descriptor = handle.readData(ofLength: Int(sectorSize))
            guard descriptor.count == Int(sectorSize),
                  descriptor.subdata(in: 1..<6) == Data("CD001".utf8) else { break }
            let type = descriptor[0]
            if type == 255 { break } // terminator
            if type == 1, primaryRoot == nil {
                primaryRoot = descriptor.subdata(in: 156..<190)
            }
            if type == 2 {
                // Joliet escape sequences %/@, %/C, %/E at bytes 88...119.
                let escapes = descriptor.subdata(in: 88..<120)
                if escapes.range(of: Data([0x25, 0x2F, 0x40])) != nil
                    || escapes.range(of: Data([0x25, 0x2F, 0x43])) != nil
                    || escapes.range(of: Data([0x25, 0x2F, 0x45])) != nil {
                    jolietRoot = descriptor.subdata(in: 156..<190)
                }
            }
            sector += 1
        }
        let isJoliet = jolietRoot != nil
        guard let rootData = jolietRoot ?? primaryRoot,
              let root = parseRecord(rootData, isJoliet: isJoliet) else {
            throw ArchiveError.unsupported(
                "No ISO9660/Joliet filesystem found (UDF-only ISOs aren't supported).")
        }

        // First pass: walk the tree collecting files (also gives total size
        // for progress). Multi-extent files appear as consecutive records
        // with the same name; they are merged into ordered extents.
        var files: [(path: String, extents: [(extent: Int64, size: Int64)])] = []
        var totalBytes: Int64 = 0
        try walk(handle: handle, record: root, prefix: "", isJoliet: isJoliet,
                 depth: 0, control: control) { path, extents in
            files.append((path, extents))
            totalBytes += extents.reduce(0) { $0 + $1.size }
        }

        var copied: Int64 = 0
        for file in files {
            try control.check()
            progress(totalBytes > 0 ? Double(copied) / Double(totalBytes) : nil,
                     "ISO · \(file.path)")
            guard let target = ArchiveExtractor.safeDestination(entryPath: file.path,
                                                                in: destination) else {
                continue
            }
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: target.path, contents: Data())
            let out = try FileHandle(forWritingTo: target)
            for extent in file.extents {
                try handle.seek(toOffset: UInt64(extent.extent * sectorSize))
                var remaining = extent.size
                while remaining > 0 {
                    try control.check()
                    let wanted = Int(min(Int64(256 * 1024), remaining))
                    let chunk = handle.readData(ofLength: wanted)
                    if chunk.isEmpty {
                        try? out.close()
                        throw ArchiveError.corrupt("unexpected end of ISO image")
                    }
                    try out.write(contentsOf: chunk)
                    remaining -= Int64(chunk.count)
                    copied += Int64(chunk.count)
                }
            }
            try? out.close()
        }
        return files.count
    }

    private static func walk(handle: FileHandle, record: DirRecord, prefix: String,
                             isJoliet: Bool, depth: Int,
                             control: ArchiveExtractControl,
                             onFile: (String, [(extent: Int64, size: Int64)]) -> Void) throws {
        guard depth < 32 else { return }
        try control.check()
        try handle.seek(toOffset: UInt64(record.extent * sectorSize))
        let data = handle.readData(ofLength: Int(record.size))
        var pos = 0
        var pendingMulti: (name: String, extents: [(Int64, Int64)])?
        func flushMulti() {
            if let pending = pendingMulti {
                onFile(prefix.isEmpty ? pending.name : prefix + "/" + pending.name,
                       pending.extents.map { (extent: $0.0, size: $0.1) })
                pendingMulti = nil
            }
        }
        while pos < data.count {
            let length = Int(data[pos])
            if length == 0 {
                // Padding to the next sector boundary inside the directory.
                let nextSector = ((pos / Int(sectorSize)) + 1) * Int(sectorSize)
                if nextSector <= pos { break }
                pos = nextSector
                continue
            }
            guard pos + length <= data.count, length >= 34 else { break }
            let slice = data.subdata(in: pos..<(pos + length))
            pos += length
            guard let child = parseRecord(slice, isJoliet: isJoliet) else { continue }
            if child.name == "." || child.name == ".." { continue }
            // Skip El Torito boot images.
            if child.name.lowercased().hasSuffix(".img"),
               prefix.isEmpty, child.name.lowercased().contains("boot") {
                continue
            }
            if child.isDirectory {
                flushMulti()
                let childPrefix = prefix.isEmpty ? child.name : prefix + "/" + child.name
                try walk(handle: handle, record: child, prefix: childPrefix,
                         isJoliet: isJoliet, depth: depth + 1,
                         control: control, onFile: onFile)
            } else if child.isMultiExtent {
                if var pending = pendingMulti, pending.name == child.name {
                    pending.extents.append((child.extent, child.size))
                    pendingMulti = pending
                } else {
                    flushMulti()
                    pendingMulti = (child.name, [(child.extent, child.size)])
                }
            } else {
                if var pending = pendingMulti, pending.name == child.name {
                    pending.extents.append((child.extent, child.size))
                    pendingMulti = pending
                    flushMulti()
                } else {
                    flushMulti()
                    onFile(prefix.isEmpty ? child.name : prefix + "/" + child.name,
                           [(extent: child.extent, size: child.size)])
                }
            }
        }
        flushMulti()
    }

    private static func parseRecord(_ data: Data, isJoliet: Bool) -> DirRecord? {
        guard data.count >= 34 else { return nil }
        let length = Int(data[0])
        guard length >= 34, length <= data.count else { return nil }
        let extent = Int64(data.u32le(2))
        let size = Int64(data.u32le(10))
        let flags = data[25]
        let nameLength = Int(data[32])
        guard 33 + nameLength <= length else { return nil }
        let nameData = data.subdata(in: 33..<(33 + nameLength))

        var name: String
        if nameLength == 1, nameData[0] == 0 {
            name = "."
        } else if nameLength == 1, nameData[0] == 1 {
            name = ".."
        } else if isJoliet {
            name = String(data: nameData, encoding: .utf16BigEndian) ?? ""
        } else {
            name = String(data: nameData, encoding: .ascii)
                ?? String(data: nameData, encoding: .isoLatin1) ?? ""
            // Rock Ridge NM entry in the System Use area gives the real
            // long name; prefer it over the 8.3 ISO name when present.
            if let rockRidge = rockRidgeName(data, nameLength: nameLength) {
                name = rockRidge
            } else {
                // Strip ISO9660 ";1" version suffix and trailing dot.
                if let semi = name.firstIndex(of: ";") {
                    name = String(name[..<semi])
                }
                if name.hasSuffix(".") { name.removeLast() }
            }
        }
        if !isJoliet, name != ".", name != "..",
           let semi = name.firstIndex(of: ";") {
            name = String(name[..<semi])
        }
        return DirRecord(extent: extent, size: size,
                         isDirectory: flags & 0x02 != 0,
                         isMultiExtent: flags & 0x80 != 0,
                         name: name)
    }

    /// Scan SUSP entries after the file identifier for an "NM" (alternate
    /// name) entry. Continuation areas (CE) are not followed.
    private static func rockRidgeName(_ data: Data, nameLength: Int) -> String? {
        var pos = 33 + nameLength
        if nameLength % 2 == 0 { pos += 1 } // padding byte
        let length = Int(data[0])
        var assembled = ""
        var found = false
        while pos + 4 <= length {
            let signature = String(data: data.subdata(in: pos..<(pos + 2)),
                                   encoding: .ascii) ?? ""
            let entryLength = Int(data[pos + 2])
            guard entryLength >= 4, pos + entryLength <= length else { break }
            if signature == "NM", entryLength > 5 {
                let componentFlags = data[pos + 4]
                if componentFlags & 0x06 == 0 { // not "." / ".." / root
                    let bytes = data.subdata(in: (pos + 5)..<(pos + entryLength))
                    assembled += String(data: bytes, encoding: .utf8)
                        ?? String(data: bytes, encoding: .isoLatin1) ?? ""
                    found = true
                    if componentFlags & 0x01 == 0 { break } // no CONTINUE
                }
            }
            if signature == "ST" { break }
            pos += entryLength
        }
        return found && !assembled.isEmpty ? assembled : nil
    }
}

// MARK: - RAR (UnrarKit / UnRAR engine)

enum RarExtractor {
    static func extract(_ archive: URL, into destination: URL,
                        control: ArchiveExtractControl,
                        progress: @escaping ArchiveExtractor.Progress) throws -> Int {
        let rar: URKArchive
        do {
            rar = try URKArchive(url: archive)
        } catch {
            throw ArchiveError.corrupt("UnRAR could not open this file (\(error.localizedDescription))")
        }
        // Zip-slip pre-check over the entry list before extracting anything.
        let filenames: [String]
        do {
            filenames = try rar.listFilenames()
        } catch {
            throw ArchiveError.corrupt("could not list RAR contents (\(error.localizedDescription))")
        }
        for name in filenames {
            if ArchiveExtractor.safeDestination(entryPath: name, in: destination) == nil,
               !name.hasSuffix("/") {
                throw ArchiveError.unsupported(
                    "RAR contains an unsafe path (\(name)); extraction refused.")
            }
        }
        try control.check()
        // Current UnrarKit reports via NSProgress (the progress-block
        // variant is deprecated and its block returns Void, not Bool).
        let nsProgress = Progress(totalUnitCount: 100)
        rar.progress = nsProgress
        let observation = nsProgress.observe(\.fractionCompleted) { observed, _ in
            if control.cancelled {
                observed.cancel()
            } else {
                progress(observed.fractionCompleted,
                         "RAR · \(archive.lastPathComponent)")
            }
        }
        defer { observation.invalidate() }
        do {
            try rar.extractFiles(to: destination.path, overwrite: true)
        } catch {
            if control.cancelled { throw ArchiveError.cancelled }
            throw ArchiveError.corrupt("UnRAR extraction failed — the archive may be password-protected or damaged (\(error.localizedDescription))")
        }
        return filenames.filter { !$0.hasSuffix("/") }.count
    }
}
