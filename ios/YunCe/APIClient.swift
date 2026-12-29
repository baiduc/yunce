import CryptoKit
import Foundation
import UniformTypeIdentifiers

struct UploadSessionMismatch: Error {}

enum APIError: LocalizedError {
    case badURL
    case server(status: Int, message: String)
    case transport(URLError)
    case decoding

    var canResumeUpload: Bool {
        switch self {
        case .transport(let error):
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                    .cannotFindHost, .dnsLookupFailed, .backgroundSessionWasDisconnected].contains(error.code)
        case .server(let status, let message):
            // 系统重试与上一次写入可能重叠，重新打开会话核对已落盘的位置。
            if status == 409 { return ["偏移对不上", "仍在处理该上传", "还有数据没传完"].contains(message) }
            if status == 404 { return message == "上传会话不存在" }
            return [408, 502, 503, 504].contains(status)
        default:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .badURL:
            return "服务器地址不正确。例如 http://192.168.1.8:8787"
        case .server(_, let message):
            return message
        case .transport(let error):
            switch error.code {
            case .appTransportSecurityRequiresSecureConnection:
                return "这个地址被系统拦截了。请安装最新的云册后再连接。"
            case .notConnectedToInternet, .cannotConnectToHost, .networkConnectionLost, .timedOut, .cannotFindHost, .dnsLookupFailed:
                return "连不上服务器。请确认云册已启动。局域网要在同一个网络；公网要放行这个端口。不要填 localhost。"
            default:
                return error.localizedDescription
            }
        case .decoding:
            return "服务器返回的数据无法识别"
        }
    }

    static func explain(data: Data, status: Int) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let detail = object["detail"] as? String,
           !detail.isEmpty {
            return detail
        }
        if status == 413 { return "文件太大" }
        return "服务器错误（\(status)）"
    }
}

enum MediaRole: String {
    case thumbnail
    case image
    case video

    func filename(for photo: CloudPhoto) -> String {
        switch self {
        case .thumbnail:
            return "thumb.jpg"
        case .image:
            return "image." + MediaCache.ext(photo.imageFilename, default: "jpg")
        case .video:
            return "video." + MediaCache.ext(photo.videoFilename, default: "mov")
        }
    }

    var pathComponent: String {
        switch self {
        case .thumbnail: "thumbnail"
        case .image: "image"
        case .video: "video"
        }
    }
}

// AVPlayer 和“保存到相册”共享相同的字节区间。只把完整的文件交给 Photos。
actor VideoRanges {
    static let shared = VideoRanges()
    static let blockSize: Int64 = 1024 * 1024
    struct Block: Codable {
        let bytes: Data
        let total: Int64
        let type: String
    }
    private var fetching: [URL: (task: Task<Block, Error>, prefetch: Bool)] = [:]

    // 旧服务器可能忽略 Range。预加载时中止整片下载，正常播放仍走原有兼容逻辑。
    private final class PrefetchLimit: NSObject, URLSessionDownloadDelegate {
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if (downloadTask.response as? HTTPURLResponse)?.statusCode != 206 ||
                totalBytesExpectedToWrite > VideoRanges.blockSize || totalBytesWritten > VideoRanges.blockSize {
                downloadTask.cancel()
            }
        }
    }

    func block(remote: URL, file: URL, at start: Int64, cache: Bool = true, prefetch: Bool = false) async throws -> Block {
        try Task.checkCancellation()
        let folder = file.deletingLastPathComponent().appendingPathComponent("ranges", isDirectory: true)
        let path = folder.appendingPathComponent(String(start))
        if let active = fetching[path] {
            do {
                return try await active.task.value
            } catch where active.prefetch && !prefetch {
                return try await block(remote: remote, file: file, at: start, cache: cache)
            }
        }
        if FileManager.default.fileExists(atPath: file.path) {
            return try Self.readLocal(file, start: start)
        }
        if let encoded = try? Data(contentsOf: path),
           let cached = try? PropertyListDecoder().decode(Block.self, from: encoded),
           cached.total > start,
           Int64(cached.bytes.count) == min(Self.blockSize, cached.total - start) { return cached }
        let task = Task<Block, Error> {
            defer { self.fetching[path] = nil }
            var request = URLRequest(url: remote, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("bytes=\(start)-\(start + Self.blockSize - 1)", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if prefetch { request.networkServiceType = .background }
            let (temporary, response) = try await URLSession.shared.download(
                for: request, delegate: prefetch ? PrefetchLimit() : nil
            )
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard let http = response as? HTTPURLResponse else { throw APIError.decoding }
            if http.statusCode == 200 {
                guard !prefetch else { throw APIError.decoding }
                let actual = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard actual > 0, http.expectedContentLength < 0 || Int64(actual) == http.expectedContentLength else {
                    throw APIError.decoding
                }
                // 兼容没有 Range 支持的旧服务，使用下载任务避免整个视频进入内存。
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.moveItem(at: temporary, to: file)
                }
                return try Self.readLocal(file, start: start)
            }
            guard http.statusCode == 206,
                  let range = http.value(forHTTPHeaderField: "Content-Range"),
                  let end = range.split(separator: "/").last,
                  let total = Int64(end), total > start else { throw APIError.decoding }
            let length = min(Self.blockSize, total - start)
            guard range == "bytes \(start)-\(start + length - 1)/\(total)" else { throw APIError.decoding }
            let data = try Data(contentsOf: temporary)
            guard Int64(data.count) == length else { throw APIError.decoding }
            let type = http.mimeType.flatMap { UTType(mimeType: $0) } ?? UTType(filenameExtension: file.pathExtension) ?? .mpeg4Movie
            let result = Block(bytes: data, total: total, type: type.identifier)
            // 可用空间不足时仍允许在线播放。
            if cache {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? PropertyListEncoder().encode(result).write(to: path, options: .atomic)
            }
            return result
        }
        fetching[path] = (task, prefetch)
        return try await task.value
    }

    private static func readLocal(_ file: URL, start: Int64) throws -> Block {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let total = Int64(try handle.seekToEnd())
        guard total > start else { throw APIError.decoding }
        try handle.seek(toOffset: UInt64(start))
        let bytes = try handle.read(upToCount: Int(blockSize)) ?? Data()
        guard Int64(bytes.count) == min(blockSize, total - start) else { throw APIError.decoding }
        let type = UTType(filenameExtension: file.pathExtension) ?? .mpeg4Movie
        return Block(bytes: bytes, total: total, type: type.identifier)
    }

    func save(remote: URL, file: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        let manager = FileManager.default
        let folder = file.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
            progress(1)
            return file
        }
        let temp = folder.appendingPathComponent(UUID().uuidString + ".part")
        defer { try? manager.removeItem(at: temp) }
        try Data().write(to: temp)
        let output = try FileHandle(forWritingTo: temp)
        defer { try? output.close() }
        var offset: Int64 = 0
        var total: Int64?
        var last = Date.distantPast
        repeat {
            try Task.checkCancellation()
            let part = try await block(remote: remote, file: file, at: offset, cache: false)
            if manager.fileExists(atPath: file.path) { progress(1); return file }
            guard total == nil || total == part.total else { throw APIError.decoding }
            total = part.total
            try output.write(contentsOf: part.bytes)
            offset += Int64(part.bytes.count)
            if Date().timeIntervalSince(last) >= 0.1 {
                last = Date()
                progress(Double(offset) / Double(part.total))
            }
        } while offset != total
        try output.synchronize()
        try manager.moveItem(at: temp, to: file)
        try? manager.removeItem(at: folder.appendingPathComponent("ranges"))
        progress(1)
        return file
    }
}

enum MediaCache {
    static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YunCe", isDirectory: true)
    }

    static func file(id: String, name: String) -> URL {
        root.appendingPathComponent(id, isDirectory: true).appendingPathComponent(name)
    }

    static func remove(_ id: String) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
    }

    static func clear() {
        try? FileManager.default.removeItem(at: root)
    }

    static func byteCount() -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }

    static func ext(_ filename: String?, default fallback: String) -> String {
        guard let filename else { return fallback }
        let value = URL(fileURLWithPath: filename).pathExtension.lowercased()
        guard value.range(of: #"^[a-z0-9]{1,8}$"#, options: .regularExpression) != nil else {
            return fallback
        }
        return value
    }
}

struct PreparedBody: Sendable {
    var file: URL
    var boundary: String
}

enum MultipartBody {
    struct FilePart: Sendable {
        var field: String
        var filename: String
        var mime: String
        var url: URL
    }

    static func make(bundle: ExportBundle, device: UploadDevice) throws -> PreparedBody {
        var fields: [String: String] = [
            "device_id": device.id,
            "device_name": device.name,
            "kind": bundle.kind.rawValue,
            "width": String(bundle.width),
            "height": String(bundle.height)
        ]
        if let duration = bundle.duration {
            fields["duration"] = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), duration)
        }
        if let takenAt = bundle.takenAt {
            fields["taken_at"] = YunCeFormat.iso8601(takenAt)
        }
        if let contentID = bundle.contentID, !contentID.isEmpty {
            fields["content_id"] = contentID
        }
        if let name = bundle.imageFilename { fields["image_filename"] = name }
        if let name = bundle.videoFilename { fields["video_filename"] = name }
        if let type = bundle.imageType { fields["image_type"] = type }
        if let type = bundle.videoType { fields["video_type"] = type }
        if let latitude = bundle.latitude, let longitude = bundle.longitude {
            fields["latitude"] = Self.coordinate(latitude)
            fields["longitude"] = Self.coordinate(longitude)
        }

        var files: [FilePart] = []
        if let url = bundle.imageURL, let name = bundle.imageFilename {
            files.append(FilePart(field: "image", filename: name, mime: bundle.imageType ?? "application/octet-stream", url: url))
        }
        if let url = bundle.videoURL, let name = bundle.videoFilename {
            files.append(FilePart(field: "video", filename: name, mime: bundle.videoType ?? "application/octet-stream", url: url))
        }
        if let url = bundle.thumbnailURL {
            files.append(FilePart(field: "thumbnail", filename: "thumbnail.jpg", mime: "image/jpeg", url: url))
        }

        let boundary = "YunCe\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let destination = spoolDirectory.appendingPathComponent("yunce-upload-\(UUID().uuidString).body")
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        func write(_ string: String) throws {
            guard let data = string.data(using: .utf8) else { return }
            try output.write(contentsOf: data)
        }

        for (key, value) in fields {
            let clean = value.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            try write("--\(boundary)\r\n")
            try write("Content-Disposition: form-data; name=\"\(key)\"\r\n\r\n")
            try write(clean)
            try write("\r\n")
        }
        for file in files {
            try write("--\(boundary)\r\n")
            try write(contentDisposition(field: file.field, filename: file.filename))
            try write("Content-Type: \(file.mime)\r\n")
            try write("Content-Transfer-Encoding: binary\r\n\r\n")
            let input = try FileHandle(forReadingFrom: file.url)
            defer { try? input.close() }
            while true {
                if let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                    try output.write(contentsOf: chunk)
                } else {
                    break
                }
            }
            try write("\r\n")
        }
        try write("--\(boundary)--\r\n")
        return PreparedBody(file: destination, boundary: boundary)
    }

    private static func coordinate(_ value: Double) -> String {
        String(format: "%.8f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func contentDisposition(field: String, filename: String) -> String {
        let ascii = String(filename.unicodeScalars.map { scalar -> Character in
            let value = scalar.value
            if value >= 0x20 && value < 0x7f && scalar != "\"" && scalar != "\\" {
                return Character(scalar)
            }
            return "_"
        })
        let allowed = CharacterSet.urlPathAllowed
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: allowed) ?? ascii
        return "Content-Disposition: form-data; name=\"\(field)\"; filename=\"\(ascii)\"; filename*=UTF-8''\(encoded)\r\n"
    }

    static var spoolDirectory: URL {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YunCeUploads", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        return url
    }
}

enum ContentDigest {
    static func hex(kind: PhotoKind, image: URL?, video: URL?) throws -> String {
        var hasher = SHA256()
        hasher.update(data: Data(kind.rawValue.utf8))
        hasher.update(data: Data([0]))
        if let image { try consume(image, into: &hasher) }
        hasher.update(data: Data([0]))
        if let video { try consume(video, into: &hasher) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func consume(_ url: URL, into hasher: inout SHA256) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
    }
}

enum UploadLimits {
    static let transfers = 1...10
    static let defaultTransfers = 5
    static let confirmations = 10
    static let connections = transfers.upperBound + confirmations

    static func clamped(_ value: Int) -> Int {
        min(max(value, transfers.lowerBound), transfers.upperBound)
    }
}

final class APIClient {
    private let device: UploadDevice
    private let jsonSession: URLSession
    private let probeSession: URLSession
    private let transfers = TransferCenter()

    init(device: UploadDevice) {
        self.device = device
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = UploadLimits.connections
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = true
        jsonSession = URLSession(configuration: configuration)

        let probeConfiguration = URLSessionConfiguration.ephemeral
        probeConfiguration.timeoutIntervalForRequest = 2.5
        probeConfiguration.timeoutIntervalForResource = 3
        probeConfiguration.waitsForConnectivity = false
        probeConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
        probeSession = URLSession(configuration: probeConfiguration)
    }

    func probe(base: URL) async -> Bool {
        // 摄像头刚关掉，或系统刚放行局域网时，第一次请求经常失败，同一条连接再试才能通。
        let first = await probeOnce(base: base)
        if first == .ok || first == .rejected { return first == .ok }
        try? await Task.sleep(nanoseconds: 350_000_000)
        if Task.isCancelled { return false }
        return await probeOnce(base: base) == .ok
    }

    private enum ProbeResult {
        case ok
        case rejected
        case transient
    }

    private func probeOnce(base: URL) async -> ProbeResult {
        var request = URLRequest(url: base.appending(path: "v1/health"))
        request.httpMethod = "GET"
        request.timeoutInterval = 2.5
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (payload, response) = try await probeSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return .rejected
            }
            guard let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
                return .rejected
            }
            let matched = (object["ok"] as? Bool) == true && (object["service"] as? String) == "yunce"
            return matched ? .ok : .rejected
        } catch let error as URLError {
            switch error.code {
            case .cancelled, .cannotConnectToHost, .badURL, .unsupportedURL, .appTransportSecurityRequiresSecureConnection:
                return .rejected
            default:
                return .transient
            }
        } catch {
            return .transient
        }
    }

    func listPhotos(base: URL, kind: String?, deviceID: String?, before: String?, limit: Int = 40) async throws -> PhotoPage {
        var items = [URLQueryItem(name: "limit", value: String(limit))]
        if let kind { items.append(URLQueryItem(name: "kind", value: kind)) }
        if let deviceID { items.append(URLQueryItem(name: "device_id", value: deviceID)) }
        if let before { items.append(URLQueryItem(name: "before", value: before)) }
        return try await sendJSON(base: base, path: "v1/photos", method: "GET", query: items)
    }

    func renameDevice(base: URL, id: String, name: String) async throws -> [UploadDevice] {
        struct DeviceList: Decodable { let devices: [UploadDevice] }
        let list: DeviceList = try await sendJSON(
            base: base, path: "v1/devices/\(id)", method: "PUT", body: ["name": name]
        )
        return list.devices
    }

    func delete(photoID: String, base: URL) async throws {
        let request = makeRequest(base: base, path: "v1/photos/\(photoID)", method: "DELETE", query: [])
        _ = try await data(for: request)
    }

    func storedCopy(of bundle: ExportBundle?, base: URL, digest: String) async throws -> CloudPhoto? {
        var request = makeRequest(base: base, path: "v1/photos/digest", method: "POST", query: [])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var object: [String: Any] = ["sha256": digest, "device_id": device.id, "device_name": device.name]
        if let latitude = bundle?.latitude, let longitude = bundle?.longitude {
            object["latitude"] = latitude
            object["longitude"] = longitude
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: object)
        let (status, payload) = try await send(request)
        if status == 404 { return nil }
        guard (200...299).contains(status) else {
            throw APIError.server(status: status, message: APIError.explain(data: payload, status: status))
        }
        return try Self.decode(CloudPhoto.self, from: payload)
    }

    func submitLogs(base: URL, lines: [(Date, String)]) async throws {
        let payload: [[String: String]] = lines.prefix(800).compactMap { time, message in
            let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let clipped = String(text.prefix(1000))
            return ["time": YunCeFormat.iso8601(time), "message": clipped]
        }
        guard !payload.isEmpty else { return }
        var request = makeRequest(base: base, path: "v1/logs", method: "POST", query: [])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "platform": "ios",
            "lines": payload
        ])
        _ = try await data(for: request)
    }

    func deleteUpload(id: String, base: URL) async {
        let request = makeRequest(base: base, path: "v1/uploads/\(id)", method: "DELETE", query: [])
        _ = try? await send(request)
    }

    func uploadParts(
        session: String,
        digest: String,
        bundle: ExportBundle,
        base: URL,
        beforeTransfer: @MainActor (Int64, Int64) async throws -> Void,
        beforeConfirmation: @MainActor (Int64) async throws -> Void,
        progress: @escaping (Int64, Int64) -> Void,
        trace: @escaping (String) -> Void = { _ in }
    ) async throws -> CloudPhoto {
        let imageSize = Self.length(bundle.imageURL)
        let videoSize = Self.length(bundle.videoURL)
        let thumbSize = Self.length(bundle.thumbnailURL)
        let total = imageSize + videoSize + thumbSize
        let log: (String) -> Void = { trace("[\(session.prefix(8))] \($0)") }
        var retries = 0
        while true {
            try Task.checkCancellation()
            // 重连后以电脑确认的位置为准，不能用 URLSession 已送入缓冲区的字节数。
            do {
                // 旧进程提交的确认有可能刚刚完成。重试时先查指纹，避免新建空会话。
                if retries > 0, let stored = try await storedCopy(of: bundle, base: base, digest: digest) {
                    return stored
                }
                let opened = try await openUpload(
                    session: session, digest: digest, base: base, image: imageSize, video: videoSize, thumbnail: thumbSize
                )
                let parts = [
                    ("image", bundle.imageURL, imageSize, opened.image),
                    ("video", bundle.videoURL, videoSize, opened.video),
                    ("thumbnail", bundle.thumbnailURL, thumbSize, opened.thumbnail)
                ]
                var confirmed = opened.image + opened.video + opened.thumbnail
                if confirmed < total {
                    // 确认超时后，只有确实缺少字节才需要重新取得上传名额。
                    try await beforeTransfer(confirmed, total)
                }
                for (role, file, size, offset) in parts {
                    guard let file, offset < size else { continue }
                    // 每个请求只捕获其他文件的固定字节数，避免异步进度回调改写下一项。
                    let otherBytes = confirmed - offset
                    try await pump(
                        session: session, base: base, role: role, file: file,
                        size: size, offset: offset, otherBytes: otherBytes, jobSize: total, trace: log
                    ) { bytes in
                        progress(otherBytes + bytes, total)
                    }
                    confirmed = otherBytes + size
                }
                try Task.checkCancellation()
                try await beforeConfirmation(total)
                log("文件已交完，开始等电脑保存")
                let saving = Date()
                let photo = try await finishUpload(session: session, bundle: bundle, base: base)
                log("电脑保存完成，用了 \(spanText(Date().timeIntervalSince(saving)))")
                return photo
            } catch let error as APIError where error.canResumeUpload {
                try Task.checkCancellation()
                if case .server(503, let message) = error, message.contains("正在保存") {
                    // 旧进程的确认尚未结束。只等待这一项，不能让整个队列进入离线状态。
                    try await beforeConfirmation(total)
                    let delay = [5, 15, 30, 60][min(retries, 3)]
                    retries += 1
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }
                guard retries < 3 else { throw error }
                let wait = [2, 5, 15][retries]
                retries += 1
                log("传输中断，\(wait) 秒后重新核对断点（\(retries)/3）")
                try await Task.sleep(for: .seconds(wait))
            }
        }
    }

    func upload(bundle: ExportBundle, base: URL, progress: @escaping (Int64, Int64) -> Void) async throws -> CloudPhoto {
        let prepared = try await Task.detached(priority: .userInitiated) { [device] in
            try MultipartBody.make(bundle: bundle, device: device)
        }.value
        var request = makeRequest(base: base, path: "v1/photos", method: "POST", query: [])
        request.setValue("multipart/form-data; boundary=\(prepared.boundary)", forHTTPHeaderField: "Content-Type")
        let data = try await UploadSession.shared.upload(request: request, file: prepared.file, progress: progress)
        return try Self.decode(CloudPhoto.self, from: data)
    }

    func download(url: URL, to destination: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        if let size = Self.fileSize(destination), size > 0 {
            progress(1)
            return destination
        }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await transfers.download(request: request, to: destination, progress: progress)
    }

    private func sendJSON<Response: Decodable>(
        base: URL,
        path: String,
        method: String,
        query: [URLQueryItem] = [],
        body: [String: String]? = nil
    ) async throws -> Response {
        var request = makeRequest(base: base, path: path, method: method, query: query)
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data = try await data(for: request)
        return try Self.decode(Response.self, from: data)
    }

    private func data(for request: URLRequest) async throws -> Data {
        let (status, payload) = try await send(request)
        guard (200...299).contains(status) else {
            throw APIError.server(status: status, message: APIError.explain(data: payload, status: status))
        }
        return payload
    }

    private func send(_ request: URLRequest) async throws -> (Int, Data) {
        do {
            let (payload, response) = try await jsonSession.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw APIError.decoding }
            return (http.statusCode, payload)
        } catch let error as APIError {
            throw error
        } catch let error as URLError {
            throw APIError.transport(error)
        } catch {
            throw APIError.transport(URLError(.unknown))
        }
    }

    private func makeRequest(base: URL, path: String, method: String, query: [URLQueryItem]) -> URLRequest {
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        var components = URLComponents(url: base.appending(path: clean), resolvingAgainstBaseURL: false)
        if !query.isEmpty {
            components?.queryItems = query
        }
        var request = URLRequest(url: components?.url ?? base.appending(path: clean))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let seconds = ISO8601DateFormatter()
        seconds.formatOptions = [.withInternetDateTime]
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if let date = seconds.date(from: value) ?? precise.date(from: value) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: value)
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw APIError.decoding
        }
    }

    private func openUpload(
        session: String,
        digest: String,
        base: URL,
        image: Int64,
        video: Int64,
        thumbnail: Int64
    ) async throws -> (image: Int64, video: Int64, thumbnail: Int64) {
        var request = makeRequest(base: base, path: "v1/uploads", method: "POST", query: [])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "id": session,
            "sha256": digest,
            "image": NSNumber(value: image),
            "video": NSNumber(value: video),
            "thumbnail": NSNumber(value: thumbnail)
        ])
        let (status, payload) = try await send(request)
        if status == 409 {
            throw UploadSessionMismatch()
        }
        guard (200...299).contains(status),
              let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            throw APIError.server(status: status, message: APIError.explain(data: payload, status: status))
        }
        func offset(_ key: String, size: Int64) throws -> Int64 {
            guard let value = (object[key] as? NSNumber)?.int64Value, (0...size).contains(value)
            else { throw APIError.decoding }
            return value
        }
        return (
            try offset("image", size: image),
            try offset("video", size: video),
            try offset("thumbnail", size: thumbnail)
        )
    }

    private func pump(
        session: String,
        base: URL,
        role: String,
        file: URL,
        size: Int64,
        offset start: Int64,
        otherBytes: Int64,
        jobSize: Int64,
        trace: @escaping (String) -> Void,
        report: @escaping (Int64) -> Void
    ) async throws {
        var offset = start
        while offset < size {
            try Task.checkCancellation()
            let startAt = offset
            let next = try await putRemainder(
                session: session,
                base: base,
                role: role,
                file: file,
                offset: startAt,
                total: size,
                jobProgress: (otherBytes + startAt, jobSize),
                trace: trace
            ) { handed in
                report(min(startAt + handed, size))
            }
            if next <= offset || next > size {
                throw APIError.server(status: 409, message: "偏移对不上")
            }
            offset = next
            report(offset)
        }
    }

    private func putRemainder(
        session: String,
        base: URL,
        role: String,
        file: URL,
        offset: Int64,
        total: Int64,
        jobProgress: (sent: Int64, total: Int64),
        trace: @escaping (String) -> Void,
        handed: @escaping (Int64) -> Void
    ) async throws -> Int64 {
        // 后台 URLSession 只能从文件开头发送。首次直接交原文件，续传只暂存当前段。
        let length = offset == 0 ? total : min(total - offset, 64 * 1024 * 1024)
        guard length > 0 else { return offset }
        let end = offset + length - 1
        var request = makeRequest(base: base, path: "v1/uploads/\(session)/\(role)", method: "PUT", query: [])
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(String(length), forHTTPHeaderField: "Content-Length")
        request.setValue("bytes \(offset)-\(end)/\(total)", forHTTPHeaderField: "Content-Range")
        let label = Self.roleLabel(role)
        let resumed = offset > 0 ? "，从 \(byteText(offset)) 继续" : ""
        trace("开始发送\(label) \(byteText(length))\(resumed)")
        let started = Date()
        let status: Int
        let payload: Data
        do {
            let source: URL
            if offset == 0 {
                source = file
            } else {
                source = try Self.stageRange(file, offset: offset, length: length)
            }
            (status, payload) = try await UploadSession.shared.exchange(
                request: request, file: source, temporary: offset > 0, jobProgress: jobProgress,
                label: label, length: length, trace: trace
            ) { sent, _ in
                handed(min(max(sent, 0), length))
            }
        } catch {
            trace("\(label) 发送中断：\(error.localizedDescription)，已进行 \(spanText(Date().timeIntervalSince(started)))")
            throw error
        }
        let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
        let received = Self.number(object?["received"])
        trace("电脑回复\(label)，状态 \(status)，确认收到 \(byteText(received))，这一段用了 \(spanText(Date().timeIntervalSince(started)))")
        if status == 409, object?["received"] != nil {
            return received
        }
        guard (200...299).contains(status) else {
            throw APIError.server(status: status, message: APIError.explain(data: payload, status: status))
        }
        guard object?["received"] != nil else { throw APIError.decoding }
        return received
    }

    private static func stageRange(_ file: URL, offset: Int64, length: Int64) throws -> URL {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        try input.seek(toOffset: UInt64(offset))
        let part = MultipartBody.spoolDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: part.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let output = try FileHandle(forWritingTo: part)
            defer { try? output.close() }
            var remaining = length
            while remaining > 0 {
                try Task.checkCancellation()
                guard let data = try input.read(upToCount: min(Int(remaining), 1024 * 1024)), !data.isEmpty else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try output.write(contentsOf: data)
                remaining -= Int64(data.count)
            }
            return part
        } catch {
            try? FileManager.default.removeItem(at: part)
            throw error
        }
    }

    private func finishUpload(session: String, bundle: ExportBundle, base: URL) async throws -> CloudPhoto {
        var object: [String: Any] = [
            "device_id": device.id,
            "device_name": device.name,
            "kind": bundle.kind.rawValue,
            "width": bundle.width,
            "height": bundle.height
        ]
        if let duration = bundle.duration { object["duration"] = duration }
        if let takenAt = bundle.takenAt { object["taken_at"] = YunCeFormat.iso8601(takenAt) }
        if let contentID = bundle.contentID, !contentID.isEmpty { object["content_id"] = contentID }
        if let name = bundle.imageFilename { object["image_filename"] = name }
        if let name = bundle.videoFilename { object["video_filename"] = name }
        if let type = bundle.imageType { object["image_type"] = type }
        if let type = bundle.videoType { object["video_type"] = type }
        if let latitude = bundle.latitude, let longitude = bundle.longitude {
            object["latitude"] = latitude
            object["longitude"] = longitude
        }
        var request = makeRequest(base: base, path: "v1/uploads/\(session)/complete", method: "POST", query: [])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let metadata = MultipartBody.spoolDirectory.appendingPathComponent(UUID().uuidString)
        try JSONSerialization.data(withJSONObject: object).write(to: metadata, options: .atomic)
        let (status, payload) = try await UploadSession.shared.exchange(
            request: request, file: metadata, temporary: true
        )
        if status == 409 && APIError.explain(data: payload, status: status).contains("校验失败") {
            throw UploadSessionMismatch()
        }
        guard (200...299).contains(status) else {
            throw APIError.server(status: status, message: APIError.explain(data: payload, status: status))
        }
        return try Self.decode(CloudPhoto.self, from: payload)
    }

    private static func length(_ url: URL?) -> Int64 {
        guard let url, let size = fileSize(url), size > 0 else { return 0 }
        return size
    }

    private static func number(_ value: Any?) -> Int64 {
        (value as? NSNumber)?.int64Value ?? 0
    }

    private static func roleLabel(_ role: String) -> String {
        switch role {
        case "image": return "照片"
        case "video": return "视频"
        case "thumbnail": return "预览"
        default: return role
        }
    }

    private static func fileSize(_ url: URL) -> Int64? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value
    }
}

private func byteText(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(bytes, 0), countStyle: .file)
}

private func spanText(_ seconds: TimeInterval) -> String {
    if seconds >= 10 {
        return String(format: "%.0f 秒", seconds)
    }
    return String(format: "%.1f 秒", seconds)
}

private final class ByteProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Int64 = -1
    private var paced: TimeInterval = 0
    private var closed = false
    private let forward: (Int64, Int64) -> Void

    init(_ forward: @escaping (Int64, Int64) -> Void) {
        self.forward = forward
    }

    func submit(sent: Int64, expected: Int64) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        guard !closed, sent > last else { return }
        let due = (
            last < 0
                || now - paced >= 0.1
                || (expected > 0 && sent >= expected)
        )
        if due {
            last = sent
            paced = now
            forward(sent, expected)
        }
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }
}

private final class TransferBox {
    var progress: ((Double) -> Void)?
    var lastReport: TimeInterval = 0
    var destination: URL?
    var downloadResult: URL?
    var storedError: Error?
    var completion: ((Result<URL, Error>) -> Void)?
}

private final class TransferCenter: NSObject, URLSessionDownloadDelegate {
    private var session: URLSession!

    override init() {
        super.init()
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 180
        configuration.timeoutIntervalForResource = 60 * 60
        configuration.waitsForConnectivity = true
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    private let lock = NSLock()
    private var boxes: [Int: TransferBox] = [:]

    func download(request: URLRequest, to destination: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.downloadTask(with: request)
            let box = TransferBox()
            box.destination = destination
            box.progress = progress
            box.completion = { result in
                continuation.resume(with: result)
            }
            store(box, for: task)
            task.resume()
        }
    }

    private func store(_ box: TransferBox, for task: URLSessionTask) {
        lock.lock()
        boxes[task.taskIdentifier] = box
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        report(downloadTask, fraction: Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        if !(200...299).contains(status) {
            let payload = (try? Data(contentsOf: location)) ?? Data()
            lock.lock()
            boxes[downloadTask.taskIdentifier]?.storedError = APIError.server(
                status: status,
                message: APIError.explain(data: payload, status: status)
            )
            lock.unlock()
            return
        }
        lock.lock()
        let destination = boxes[downloadTask.taskIdentifier]?.destination
        lock.unlock()
        guard let destination else { return }
        do {
            let size = (try location.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
            let expected = downloadTask.countOfBytesExpectedToReceive
            guard size > 0, expected < 0 || Int64(size) == expected else { throw APIError.decoding }
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            lock.lock()
            boxes[downloadTask.taskIdentifier]?.downloadResult = destination
            lock.unlock()
        } catch {
            lock.lock()
            boxes[downloadTask.taskIdentifier]?.storedError = error
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let box = boxes.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let box else { return }
        if let error = error ?? box.storedError {
            box.completion?(.failure(Self.mapped(error)))
        } else if let url = box.downloadResult {
            box.completion?(.success(url))
        } else {
            box.completion?(.failure(APIError.decoding))
        }
    }

    private func report(_ task: URLSessionTask, fraction: Double) {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        guard let box = boxes[task.taskIdentifier], fraction >= 1 || now - box.lastReport >= 0.1 else {
            lock.unlock()
            return
        }
        box.lastReport = now
        let progress = box.progress
        lock.unlock()
        progress?(min(max(fraction, 0), 1))
    }

    private static func mapped(_ error: Error) -> Error {
        if let urlError = error as? URLError {
            return urlError.code == .cancelled ? CancellationError() : APIError.transport(urlError)
        }
        return error
    }
}

extension Notification.Name {
    static let yunceUploadsNeedRefresh = Notification.Name("yunceUploadsNeedRefresh")
}

final class UploadSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = UploadSession()
    static let identifier = "com.yunce.photo.uploads"

    private let lock = NSLock()
    private var boxes: [Int: UploadBox] = [:]
    private var waiters: [UUID: (taskID: Int, ready: CheckedContinuation<Void, Never>, progress: ByteProgress)] = [:]
    private var eventsHandler: (() -> Void)?
    private var finishedBeforeHandler = false
    private var deliveredOrphan = false
    private var didSweep = false
    private override init() { super.init() }

    // 冷启动时先保存 UIKit 的 completionHandler，再用同一标识恢复系统会话。
    // static let 也确保多路上传同时首次访问时只创建一次。
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: UploadSession.identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.allowsCellularAccess = true
        configuration.timeoutIntervalForRequest = 180
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        // AppModel 分开计算发送和确认名额，连接数需同时覆盖两者。
        configuration.httpMaximumConnectionsPerHost = UploadLimits.connections
        return URLSession(configuration: configuration, delegate: UploadSession.shared, delegateQueue: nil)
    }()

    func handleEvents(_ handler: @escaping () -> Void) {
        lock.lock()
        let previous = eventsHandler
        let finished = finishedBeforeHandler
        finishedBeforeHandler = false
        eventsHandler = finished ? nil : handler
        lock.unlock()
        if let previous {
            DispatchQueue.main.async { previous() }
        }
        if finished { DispatchQueue.main.async { handler() } }
        reconnect()
    }

    func reconnect() {
        _ = Self.session
        lock.lock()
        let needsSweep = !didSweep
        didSweep = true
        lock.unlock()
        if needsSweep {
            DispatchQueue.global(qos: .utility).async { self.sweepOldFiles() }
        }
    }

    private static func uploadID(_ task: URLSessionTask) -> String? {
        guard let path = (task.originalRequest ?? task.currentRequest)?.url?.pathComponents,
              path.count >= 4, path[path.count - 3] == "uploads" else { return nil }
        return path[path.count - 2]
    }

    // 旧进程可能已经退出，但系统仍持有文件任务。用服务器的上传 ID 认回任务。
    func activeUploads() async -> [String: URLSessionTask] {
        var active: [String: URLSessionTask] = [:]
        for task in await Self.session.allTasks where task.state == .running {
            if let id = Self.uploadID(task) {
                active[id] = task
            }
        }
        return active
    }

    func waitForTransfer(
        _ task: URLSessionTask,
        progress: @escaping (Int64, Int64) -> Void = { _, _ in }
    ) async throws {
        try Task.checkCancellation()
        guard task.state == .running else { return }
        let taskID = task.taskIdentifier
        let checkpoint = UploadCheckpoint.read(task)
        let gate = ByteProgress { sent, expected in
            guard let checkpoint, checkpoint.total > 0 else { return }
            let bytes = expected > 0 ? min(sent, expected) : sent
            progress(min(checkpoint.sent + max(bytes, 0), checkpoint.total), checkpoint.total)
        }
        let key = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
                self.lock.lock()
                self.waiters[key] = (taskID, ready, gate)
                self.lock.unlock()
                if Task.isCancelled {
                    self.releaseWaiter(key)
                    return
                }
                gate.submit(sent: task.countOfBytesSent, expected: task.countOfBytesExpectedToSend)
                // 登记后再核对一次，避免系统在查询和登记之间已经送达完成事件。
                Self.session.getAllTasks { tasks in
                    if !tasks.contains(where: { $0.taskIdentifier == taskID && $0.state == .running }) {
                        self.releaseWaiter(key)
                    }
                }
            }
        } onCancel: {
            self.releaseWaiter(key)
        }
        try Task.checkCancellation()
    }

    private func releaseWaiter(_ key: UUID) {
        lock.lock()
        let waiter = waiters.removeValue(forKey: key)
        lock.unlock()
        waiter?.progress.close()
        waiter?.ready.resume()
    }

    func cancel(session id: String) {
        Self.session.getAllTasks { tasks in
            for task in tasks where task.state == .running && Self.uploadID(task) == id {
                task.cancel()
            }
        }
    }

    func upload(request: URLRequest, file: URL, progress: @escaping (Int64, Int64) -> Void) async throws -> Data {
        let (status, data) = try await exchange(request: request, file: file, temporary: true, progress: progress)
        guard (200...299).contains(status) else {
            throw APIError.server(status: status, message: APIError.explain(data: data, status: status))
        }
        return data
    }

    func exchange(
        request: URLRequest,
        file: URL,
        temporary: Bool,
        jobProgress: (sent: Int64, total: Int64) = (0, 0),
        label: String? = nil,
        length: Int64 = 0,
        trace: @escaping (String) -> Void = { _ in },
        progress: @escaping (Int64, Int64) -> Void = { _, _ in }
    ) async throws -> (Int, Data) {
        // 原片由队列在整项确认后释放。此处只删除本次请求独有的临时正文。
        defer { if temporary { try? FileManager.default.removeItem(at: file) } }
        try Task.checkCancellation()
        let checkpoint = UploadCheckpoint(
            sent: jobProgress.sent, total: jobProgress.total, temporaryFile: temporary ? file.lastPathComponent : nil
        )
        let description = try JSONEncoder().encode(checkpoint)
        let task = Self.session.uploadTask(with: request, fromFile: file)
        task.taskDescription = String(data: description, encoding: .utf8)
        let gate = ByteProgress(progress)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let box = UploadBox()
                box.progress = { sent, expected in
                    gate.submit(sent: sent, expected: length > 0 ? length : expected)
                }
                box.completion = { result in
                    gate.close()
                    continuation.resume(with: result)
                }
                self.lock.lock()
                self.boxes[task.taskIdentifier] = box
                self.lock.unlock()
                task.resume()
                if Task.isCancelled { task.cancel() }
                if let label { self.watch(task, gate, label: label, length: length, trace: trace) }
            }
        } onCancel: {
            // 注册前取消可能使完成事件丢失；这种情况由上面的 Task.isCancelled 处理。
            self.lock.lock()
            let registered = self.boxes[task.taskIdentifier] != nil
            self.lock.unlock()
            if registered { task.cancel() }
        }
    }

    private func watch(
        _ task: URLSessionTask,
        _ progress: ByteProgress,
        label: String,
        length: Int64,
        trace: @escaping (String) -> Void
    ) {
        Task {
            var mark: Int64 = 0
            var markAt = ProcessInfo.processInfo.systemUptime
            var movedAt = markAt
            var sent: Int64 = 0
            while !Task.isCancelled && (task.state == .running || task.state == .suspended) {
                let now = ProcessInfo.processInfo.systemUptime
                let bytes = min(task.countOfBytesSent, length)
                if bytes > sent {
                    sent = bytes
                    movedAt = now
                }
                progress.submit(sent: sent, expected: length)
                let elapsed = now - markAt
                if elapsed >= 1 {
                    let rate = Int64(Double(sent - mark) / elapsed)
                    let state = sent == length ? "等待电脑回复" : Self.describe(task)
                    let idle = sent == mark ? "，计数未变 \(spanText(now - movedAt))" : ""
                    trace("\(label) 系统计数 \(rate) B/s，\(sent) / \(length)，\(state)\(idle)")
                    mark = sent
                    markAt = now
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private static func describe(_ task: URLSessionTask) -> String {
        switch task.state {
        case .running:
            return "状态 正在发送"
        case .suspended:
            return "状态 暂停，可能在等网络"
        case .canceling:
            return "状态 正在取消"
        case .completed:
            return "状态 已结束"
        @unknown default:
            return "状态 未知"
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        boxes[dataTask.taskIdentifier]?.data.append(data)
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        lock.lock()
        let callback = boxes[task.taskIdentifier]?.progress
        let restored = waiters.values.first(where: { $0.taskID == task.taskIdentifier })?.progress
        lock.unlock()
        callback?(totalBytesSent, totalBytesExpectedToSend)
        restored?.submit(sent: totalBytesSent, expected: totalBytesExpectedToSend)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let box = boxes.removeValue(forKey: task.taskIdentifier)
        if box == nil { deliveredOrphan = true }
        let finished = waiters.compactMap { key, waiter in waiter.taskID == task.taskIdentifier ? key : nil }
        lock.unlock()
        for key in finished { releaseWaiter(key) }
        guard let box else {
            // 进程重建后原来等待 exchange 的协程已消失，仅清理它自己的续传段或确认 JSON。
            if let name = UploadCheckpoint.read(task)?.temporaryFile ?? task.taskDescription, UUID(uuidString: name) != nil {
                try? FileManager.default.removeItem(at: MultipartBody.spoolDirectory.appendingPathComponent(name))
            }
            return
        }
        if let error {
            box.completion?(.failure(Self.map(error)))
            return
        }
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        box.completion?(.success((status, box.data)))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = eventsHandler
        finishedBeforeHandler = handler == nil
        let orphan = deliveredOrphan
        eventsHandler = nil
        deliveredOrphan = false
        lock.unlock()
        DispatchQueue.main.async {
            if orphan {
                NotificationCenter.default.post(name: .yunceUploadsNeedRefresh, object: nil)
            }
            handler?()
        }
    }

    private func sweepOldFiles() {
        let cutoff = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: MultipartBody.spoolDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for file in files {
            guard let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  date < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func map(_ error: Error) -> Error {
        if let urlError = error as? URLError {
            return urlError.code == .cancelled ? CancellationError() : APIError.transport(urlError)
        }
        return error
    }
}

// 系统保存的请求描述只用于重建显示进度和回收临时文件。续传位置始终以服务器响应为准。
private struct UploadCheckpoint: Codable {
    let sent: Int64
    let total: Int64
    let temporaryFile: String?

    static func read(_ task: URLSessionTask) -> UploadCheckpoint? {
        guard let text = task.taskDescription else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(text.utf8))
    }
}

private final class UploadBox {
    var data = Data()
    var progress: ((Int64, Int64) -> Void)?
    var completion: ((Result<(Int, Data), Error>) -> Void)?
}
