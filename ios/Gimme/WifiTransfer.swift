import CoreImage.CIFilterBuiltins
import Darwin
import Foundation
import Network
import SwiftUI
import UIKit

/// Minimal local HTTP server (Network framework) for Wi-Fi transfer.
/// Serves only the current download folder; uploads land there too.
/// No authentication — anyone on the same Wi-Fi can use it while it runs,
/// which the UI states plainly. Stops when the sheet closes or the app
/// backgrounds.
final class WifiTransferServer: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var urlString: String?
    @Published private(set) var errorText: String?

    private var listener: NWListener?
    private var folder: URL?
    private let queue = DispatchQueue(label: "com.lazurass.gimme.wifi")

    func start(folder: URL) {
        guard !isRunning else { return }
        self.folder = folder
        errorText = nil
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: 8080)
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self?.isRunning = true
                        if let ip = Self.deviceIP() {
                            self?.urlString = "http://\(ip):8080"
                        } else {
                            self?.urlString = nil
                            self?.errorText = "Connected to Wi-Fi? No local IP found."
                        }
                    case .failed(let error):
                        self?.isRunning = false
                        self?.errorText = error.localizedDescription
                    case .cancelled:
                        self?.isRunning = false
                    default:
                        break
                    }
                }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            errorText = error.localizedDescription
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        urlString = nil
    }

    static func deviceIP() -> String? {
        var address: String?
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let interface = current.pointee
            if interface.ifa_addr.pointee.sa_family == UInt8(AF_INET),
               let name = interface.ifa_name,
               String(cString: name) == "en0" {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                            &hostname, socklen_t(hostname.count),
                            nil, 0, NI_NUMERICHOST)
                address = String(cString: hostname)
            }
            pointer = interface.ifa_next
        }
        return address
    }

    // MARK: HTTP handling

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data())
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buffer[..<headerEnd.lowerBound]
                let bodyStart = headerEnd.upperBound
                let headerText = String(data: Data(headerData), encoding: .utf8) ?? ""
                let lines = headerText.components(separatedBy: "\r\n")
                let requestLine = lines.first ?? ""
                let parts = requestLine.split(separator: " ")
                guard parts.count >= 2 else {
                    self.respond(connection, status: "400 Bad Request",
                                 contentType: "text/plain", body: Data("Bad request".utf8))
                    return
                }
                let method = String(parts[0])
                let path = String(parts[1])
                var contentLength = 0
                var contentType = ""
                for line in lines.dropFirst() {
                    let lower = line.lowercased()
                    if lower.hasPrefix("content-length:") {
                        contentLength = Int(line.dropFirst(15)
                            .trimmingCharacters(in: .whitespaces)) ?? 0
                    } else if lower.hasPrefix("content-type:") {
                        contentType = line.dropFirst(13)
                            .trimmingCharacters(in: .whitespaces)
                    }
                }
                let body = buffer[bodyStart...]
                if method == "POST" {
                    self.receiveBody(connection, body: Data(body),
                                     expected: contentLength, contentType: contentType)
                } else {
                    self.routeGET(connection, path: path)
                }
                return
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            if buffer.count > 1_048_576 {
                connection.cancel()
                return
            }
            self.receiveRequest(connection, buffer: buffer)
        }
    }

    private func receiveBody(_ connection: NWConnection, body: Data,
                             expected: Int, contentType: String) {
        if body.count >= expected {
            handleUpload(connection, body: body, contentType: contentType)
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262144) {
            [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var body = body
            if let data { body.append(data) }
            if isComplete || error != nil || body.count >= expected {
                self.handleUpload(connection, body: body, contentType: contentType)
            } else {
                self.receiveBody(connection, body: body,
                                 expected: expected, contentType: contentType)
            }
        }
    }

    private func routeGET(_ connection: NWConnection, path: String) {
        guard let folder else {
            respond(connection, status: "500 Internal Server Error",
                    contentType: "text/plain", body: Data("No folder".utf8))
            return
        }
        if path == "/" || path.isEmpty {
            respond(connection, status: "200 OK",
                    contentType: "text/html; charset=utf-8",
                    body: Data(indexHTML(folder: folder).utf8))
            return
        }
        if path.hasPrefix("/file/") {
            let encoded = String(path.dropFirst(6))
            let name = encoded.removingPercentEncoding ?? encoded
            // Only plain filenames inside the download folder.
            let safeName = (name as NSString).lastPathComponent
            let fileURL = folder.appendingPathComponent(safeName)
            guard fileURL.standardizedFileURL.path
                    .hasPrefix(folder.standardizedFileURL.path + "/"),
                  FileManager.default.fileExists(atPath: fileURL.path),
                  let handle = try? FileHandle(forReadingFrom: fileURL) else {
                respond(connection, status: "404 Not Found",
                        contentType: "text/plain", body: Data("Not found".utf8))
                return
            }
            let size = ArchiveExtractor.fileSize(fileURL)
            let header = "HTTP/1.1 200 OK\r\n"
                + "Content-Type: application/octet-stream\r\n"
                + "Content-Length: \(size)\r\n"
                + "Content-Disposition: attachment; filename=\"\(safeName)\"\r\n"
                + "Connection: close\r\n\r\n"
            connection.send(content: Data(header.utf8),
                            completion: .contentProcessed { [weak self] _ in
                self?.sendFile(connection, handle: handle)
            })
            return
        }
        respond(connection, status: "404 Not Found",
                contentType: "text/plain", body: Data("Not found".utf8))
    }

    private func sendFile(_ connection: NWConnection, handle: FileHandle) {
        let chunk = handle.readData(ofLength: 262144)
        if chunk.isEmpty {
            try? handle.close()
            connection.cancel()
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            if error != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            self?.sendFile(connection, handle: handle)
        })
    }

    private func handleUpload(_ connection: NWConnection, body: Data,
                              contentType: String) {
        guard let folder,
              let boundaryRange = contentType.range(of: "boundary=") else {
            respond(connection, status: "400 Bad Request",
                    contentType: "text/plain", body: Data("Bad upload".utf8))
            return
        }
        let boundary = String(contentType[boundaryRange.upperBound...])
            .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        guard let filename = multipartFilename(body),
              let fileData = multipartFileData(body, boundary: boundary) else {
            respond(connection, status: "400 Bad Request",
                    contentType: "text/plain", body: Data("Bad upload".utf8))
            return
        }
        let safeName = DownloadManager.sanitizeFilename(
            (filename as NSString).lastPathComponent)
        guard !safeName.isEmpty else {
            respond(connection, status: "400 Bad Request",
                    contentType: "text/plain", body: Data("Bad filename".utf8))
            return
        }
        let finalName = DownloadManager.dedupedFilename(safeName, in: folder)
        do {
            try fileData.write(to: folder.appendingPathComponent(finalName),
                               options: .atomic)
            let html = "<html><body style=\"font-family:sans-serif\">"
                + "<h2>Uploaded \(escapeHTML(finalName))</h2>"
                + "<a href=\"/\">Back to files</a></body></html>"
            respond(connection, status: "200 OK",
                    contentType: "text/html; charset=utf-8", body: Data(html.utf8))
        } catch {
            respond(connection, status: "500 Internal Server Error",
                    contentType: "text/plain",
                    body: Data(error.localizedDescription.utf8))
        }
    }

    private func multipartFilename(_ body: Data) -> String? {
        guard let text = String(data: body.prefix(8192), encoding: .utf8),
              let range = text.range(of: "filename=\"") else { return nil }
        let rest = text[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let name = String(rest[..<end])
        return name.isEmpty ? nil : name
    }

    private func multipartFileData(_ body: Data, boundary: String) -> Data? {
        guard let headerEnd = body.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let start = headerEnd.upperBound
        let closing = Data("\r\n--\(boundary)".utf8)
        guard let endRange = body.range(of: closing, in: start..<body.count) else {
            return nil
        }
        return body.subdata(in: start..<endRange.lowerBound)
    }

    private func respond(_ connection: NWConnection, status: String,
                         contentType: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func indexHTML(folder: URL) -> String {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles])) ?? []
        let sorted = files.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var rows = ""
        for file in sorted {
            let isDirectory = (try? file.resourceValues(forKeys: [.isDirectoryKey])
                .isDirectory) ?? false
            if isDirectory { continue }
            let name = file.lastPathComponent
            let encoded = name.addingPercentEncoding(
                withAllowedCharacters: .urlPathAllowed) ?? name
            let size = Format.bytes(ArchiveExtractor.fileSize(file))
            rows += "<li><a href=\"/file/\(encoded)\">\(escapeHTML(name))</a> "
                + "<small>\(size)</small></li>"
        }
        if rows.isEmpty { rows = "<li>No files yet</li>" }
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Gimme Wi-Fi Transfer</title>
        <style>body{font-family:-apple-system,sans-serif;margin:24px;background:#111;color:#eee}
        a{color:#a78bfa}li{margin:10px 0}small{color:#999}</style></head>
        <body><h1>Gimme</h1><h3>Files</h3><ul>\(rows)</ul>
        <h3>Upload to phone</h3>
        <form method="post" action="/upload" enctype="multipart/form-data">
        <input type="file" name="file"><button type="submit">Upload</button>
        </form></body></html>
        """
    }
}

// MARK: - Sheet

struct WifiTransferSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gimmeAccent) private var accent
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var manager: DownloadManager
    @StateObject private var server = WifiTransferServer()
    @State private var starting = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Image(systemName: "wifi")
                    .font(.system(size: 44))
                    .foregroundStyle(accent)
                if let urlString = server.urlString {
                    if let qr = qrImage(urlString) {
                        Image(uiImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 190, height: 190)
                            .padding(12)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
                    }
                    Text(urlString)
                        .font(.headline.monospaced())
                        .textSelection(.enabled)
                    Text("Open this on a computer on the same Wi-Fi to download files or upload to Gimme.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                } else if let errorText = server.errorText {
                    Text(errorText)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                } else {
                    ProgressView().tint(accent)
                    Text("Starting server…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Text("No password: anyone on this Wi-Fi can access these files while this screen is open.")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                Button {
                    if server.isRunning {
                        starting = false
                        server.stop()
                    } else {
                        start()
                    }
                } label: {
                    Text(starting ? "Starting…"
                         : (server.isRunning ? "Stop Server" : "Start Server"))
                        .frame(minWidth: 140, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .disabled(starting)
            }
            .padding(24)
            .navigationTitle("Wi-Fi Transfer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { start() }
            .onDisappear { server.stop() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    starting = false
                    server.stop()
                }
            }
            .onChange(of: server.isRunning) { _, running in
                if running { starting = false }
            }
            .onChange(of: server.errorText) { _, error in
                if error != nil { starting = false }
            }
        }
    }

    private func start() {
        starting = true
        manager.beginAccessForFile()
        server.start(folder: manager.currentDownloadFolderURL())
    }

    private func qrImage(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent)
        else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
