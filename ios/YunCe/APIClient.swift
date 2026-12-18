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
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost].contains(error.code)
        case .server(let status, _):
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
    private var fetching: [URL: Task<Block, Error>] = [:]

    func block(remote: URL, file: URL, at start: Int64, cache: Bool = true) async throws -> Block {
        let folder = file.deletingLastPathComponent().appendingPathComponent("ranges", isDirectory: true)
        let path = folder.appendingPathComponent(String(start))
        if let task = fetching[path] { return try await task.value }
        if FileManager.default.fileExists(atPath: file.path) {
            return try Self.readLocal(file, start: start)
        }
        if let encoded = try? Data(contentsOf: path),
           let cached = try? PropertyListDecoder().decode(Block.self, from: encoded),
           cached.total > start,
           Int64(cached.bytes.count) == min(Self.blockSize, cached.total - start) { return cached }
        let task = Task<Block, Error> {
            var request = URLRequest(url: remote, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("bytes=\(start)-\(start + Self.blockSize - 1)", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let (temporary, response) = try await URLSession.shared.download(for: request)
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard let http = response as? HTTPURLResponse else { throw APIError.decoding }
            if http.statusCode == 200 {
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
        fetching[path] = task
        defer { fetching[path] = nil }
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

    static func make(bundle: ExportBundle) throws -> PreparedBody {
        var fields: [String: String] = [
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
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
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
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
    }
}

final class APIClient {
    private let jsonSession: URLSession
    private let probeSession: URLSession
    private let transfers = TransferCenter()

    init() {
        let configuration = URLSessionConfiguration.default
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

    func listPhotos(base: URL, kind: String?, before: String?) async throws -> PhotoPage {
        var items = [URLQueryItem(name: "limit", value: "40")]
        if let kind { items.append(URLQueryItem(name: "kind", value: kind)) }
        if let before { items.append(URLQueryItem(name: "before", value: before)) }
        return try await sendJSON(base: base, path: "v1/photos", method: "GET", query: items)
    }

    func delete(photoID: String, base: URL) async throws {
        let request = makeRequest(base: base, path: "v1/photos/\(photoID)", method: "DELETE", query: [])
        _ = try await data(for: request)
    }

    func storedCopy(of bundle: ExportBundle, base: URL, digest: String) async throws -> CloudPhoto? {
        var request = makeRequest(base: base, path: "v1/photos/digest", method: "POST", query: [])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var object: [String: Any] = ["sha256": digest]
        if let latitude = bundle.latitude, let longitude = bundle.longitude {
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
        progress: @escaping (Int64, Int64, Bool) -> Void,
        trace: @escaping (String) -> Void = { _ in }
    ) async throws -> CloudPhoto {
        let imageSize = Self.length(bundle.imageURL)
        let videoSize = Self.length(bundle.videoURL)
        let thumbSize = Self.length(bundle.thumbnailURL)
        let total = imageSize + videoSize + thumbSize
        let log: (String) -> Void = { trace("[\(session.prefix(8))] \($0)") }
        var retries = 0
        var confirming = false
        while true {
            try Task.checkCancellation()
            // 重连后以电脑确认的位置为准，不能用 URLSession 已送入缓冲区的字节数。
            do {
                if confirming, let stored = try await storedCopy(of: bundle, base: base, digest: digest) {
                    return stored
                }
                confirming = false
                let opened = try await openUpload(
                    session: session, digest: digest, base: base, image: imageSize, video: videoSize, thumbnail: thumbSize
                )
                let parts = [
                    ("image", bundle.imageURL, imageSize, opened.image),
                    ("video", bundle.videoURL, videoSize, opened.video),
                    ("thumbnail", bundle.thumbnailURL, thumbSize, opened.thumbnail)
                ]
                var confirmed = opened.image + opened.video + opened.thumbnail
                progress(confirmed, total, false)
                for (role, file, size, offset) in parts {
                    guard let file, offset < size else { continue }
                    // 每个请求只捕获其他文件的固定字节数，避免异步进度回调改写下一项。
                    let otherBytes = confirmed - offset
                    try await pump(
                        session: session, base: base, role: role, file: file,
                        size: size, offset: offset, trace: log
                    ) { bytes in
                        progress(otherBytes + bytes, total, false)
                    }
                    confirmed = otherBytes + size
                }
                try Task.checkCancellation()
                progress(total, total, true)
                confirming = true
                log("文件已交完，开始等电脑保存")
                let saving = Date()
                let photo = try await finishUpload(session: session, bundle: bundle, base: base)
                log("电脑保存完成，用了 \(spanText(Date().timeIntervalSince(saving)))")
                return photo
            } catch let error as APIError where error.canResumeUpload && retries < 3 {
                try Task.checkCancellation()
                let wait = [2, 5, 15][retries]
                retries += 1
                log("传输中断，\(wait) 秒后重新核对断点（\(retries)/3）")
                try await Task.sleep(for: .seconds(wait))
            }
        }
    }

    func upload(bundle: ExportBundle, base: URL, progress: @escaping (Int64, Int64) -> Void) async throws -> CloudPhoto {
        let prepared = try await Task.detached(priority: .userInitiated) {
            try MultipartBody.make(bundle: bundle)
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
        trace: @escaping (String) -> Void,
        handed: @escaping (Int64) -> Void
    ) async throws -> Int64 {
        let length = total - offset
        guard length > 0 else { return offset }
        let end = total - 1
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
            (status, payload) = try await transfers.exchangeFile(
                request: request, file: file, offset: offset, label: label, length: length, trace: trace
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

    private func finishUpload(session: String, bundle: ExportBundle, base: URL) async throws -> CloudPhoto {
        var object: [String: Any] = [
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
        let body = try JSONSerialization.data(withJSONObject: object)
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("yunce-complete-\(UUID().uuidString)")
        try body.write(to: temporary, options: .atomic)
        defer { try? FileManager.default.removeItem(at: temporary) }
        var request = makeRequest(base: base, path: "v1/uploads/\(session)/complete", method: "POST", query: [])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (status, payload) = try await transfers.exchange(request: request, file: temporary)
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

private final class UploadTaskHolder: @unchecked Sendable {
    var task: URLSessionTask?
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
    var data = Data()
    var progress: ((Double) -> Void)?
    var lastReport: TimeInterval = 0
    var uploadProgress: ((Int64, Int64) -> Void)?
    var destination: URL?
    var downloadResult: URL?
    var storedError: Error?
    var completion: ((Result<Data, Error>) -> Void)?
    var downloadCompletion: ((Result<URL, Error>) -> Void)?
    var rawCompletion: ((Result<(Int, Data), Error>) -> Void)?
    var makeStream: (() -> InputStream?)?
}

private final class TransferCenter: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate {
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

    func upload(request: URLRequest, file: URL, progress: @escaping (Int64, Int64) -> Void) async throws -> Data {
        let holder = UploadTaskHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.uploadTask(with: request, fromFile: file)
                holder.task = task
                let box = TransferBox()
                box.uploadProgress = progress
                box.completion = { result in
                    continuation.resume(with: result)
                }
                store(box, for: task)
                task.resume()
            }
        } onCancel: {
            holder.task?.cancel()
        }
    }

    func exchange(request: URLRequest, file: URL) async throws -> (Int, Data) {
        let holder = UploadTaskHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.uploadTask(with: request, fromFile: file)
                holder.task = task
                let box = TransferBox()
                box.rawCompletion = { continuation.resume(with: $0) }
                store(box, for: task)
                task.resume()
            }
        } onCancel: {
            holder.task?.cancel()
        }
    }

    func exchangeFile(
        request: URLRequest,
        file: URL,
        offset: Int64,
        label: String,
        length: Int64,
        trace: @escaping (String) -> Void,
        progress: @escaping (Int64, Int64) -> Void
    ) async throws -> (Int, Data) {
        // 大文件和续传按 URLSession 的需求直接读文件流，不经过定时轮询的中间管道。
        let streamed = offset > 0 || length >= 1024 * 1024
        let task = streamed
            ? session.uploadTask(withStreamedRequest: request)
            : session.uploadTask(with: request, fromFile: file)
        let gate = ByteProgress(progress)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let box = TransferBox()
                if streamed {
                    // URLSession 重新请求正文时必须创建新流，始终从同一个已确认偏移开始。
                    box.makeStream = {
                        guard let input = InputStream(url: file) else { return nil }
                        if offset > 0, !input.setProperty(NSNumber(value: offset), forKey: .fileCurrentOffsetKey) {
                            return nil
                        }
                        return input
                    }
                }
                box.uploadProgress = { sent, _ in
                    gate.submit(sent: sent, expected: length)
                }
                box.rawCompletion = { result in
                    gate.close()
                    continuation.resume(with: result)
                }
                store(box, for: task)
                task.resume()
                if Task.isCancelled { task.cancel() }
                self.watch(task, gate, label: label, length: length, trace: trace)
            }
        } onCancel: {
            // 注册回调前不能取消 URLSessionTask，否则完成通知可能先于 continuation 到达。
            // 注册前的取消由 resume 后的 Task.isCancelled 处理。
            self.cancelIfRegistered(task)
        }
    }

    private func cancelIfRegistered(_ task: URLSessionTask) {
        lock.lock()
        let registered = boxes[task.taskIdentifier] != nil
        lock.unlock()
        if registered { task.cancel() }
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

    func download(request: URLRequest, to destination: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.downloadTask(with: request)
            let box = TransferBox()
            box.destination = destination
            box.progress = progress
            box.downloadCompletion = { result in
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
        task: URLSessionTask,
        needNewBodyStream completionHandler: @escaping (InputStream?) -> Void
    ) {
        lock.lock()
        let makeStream = boxes[task.taskIdentifier]?.makeStream
        lock.unlock()
        completionHandler(makeStream?())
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
        let callback = boxes[task.taskIdentifier]?.uploadProgress
        lock.unlock()
        callback?(totalBytesSent, totalBytesExpectedToSend)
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
        if box.rawCompletion != nil {
            if let error {
                box.rawCompletion?(.failure(Self.mapped(error)))
            } else {
                let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
                box.rawCompletion?(.success((status, box.data)))
            }
            return
        }

        if let error {
            fail(box, error)
            return
        }
        if let stored = box.storedError {
            fail(box, stored)
            return
        }
        if box.downloadCompletion != nil {
            if let url = box.downloadResult {
                box.downloadCompletion?(.success(url))
            } else {
                box.downloadCompletion?(.failure(APIError.decoding))
            }
            return
        }
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            box.completion?(.failure(APIError.server(
                status: status,
                message: APIError.explain(data: box.data, status: status)
            )))
            return
        }
        box.completion?(.success(box.data))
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

    private func fail(_ box: TransferBox, _ error: Error) {
        let mapped = Self.mapped(error)
        box.completion?(.failure(mapped))
        box.downloadCompletion?(.failure(mapped))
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

final class UploadSession: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate {
    static let shared = UploadSession()
    static let identifier = "com.yunce.photo.uploads"

    private let lock = NSLock()
    private var boxes: [Int: UploadBox] = [:]
    private var eventsHandler: (() -> Void)?
    private var deliveredOrphan = false
    private var didSweep = false

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.allowsCellularAccess = true
        configuration.httpMaximumConnectionsPerHost = 16
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    private override init() {
        super.init()
    }

    func handleEvents(_ handler: @escaping () -> Void) {
        lock.lock()
        let previous = eventsHandler
        eventsHandler = handler
        lock.unlock()
        if let previous {
            DispatchQueue.main.async { previous() }
        }
        reconnect()
    }

    func reconnect() {
        _ = session
        sweepOldFiles()
    }

    func upload(request: URLRequest, file: URL, progress: @escaping (Int64, Int64) -> Void) async throws -> Data {
        reconnect()
        let holder = UploadTaskHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.uploadTask(with: request, fromFile: file)
                holder.task = task
                let box = UploadBox()
                box.file = file
                box.progress = progress
                box.completion = { continuation.resume(with: $0) }
                lock.lock()
                boxes[task.taskIdentifier] = box
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            holder.task?.cancel()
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
        lock.unlock()
        callback?(totalBytesSent, totalBytesExpectedToSend)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let box = boxes.removeValue(forKey: task.taskIdentifier)
        if box == nil { deliveredOrphan = true }
        lock.unlock()
        if let file = box?.file {
            try? FileManager.default.removeItem(at: file)
        }
        guard let box else { return }
        if let error {
            box.completion?(.failure(Self.map(error)))
            return
        }
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            box.completion?(.failure(APIError.server(
                status: status,
                message: APIError.explain(data: box.data, status: status)
            )))
            return
        }
        box.completion?(.success(box.data))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = eventsHandler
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
        lock.lock()
        if didSweep {
            lock.unlock()
            return
        }
        didSweep = true
        lock.unlock()
        let cutoff = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: MultipartBody.spoolDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for file in files {
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if date < cutoff {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private static func map(_ error: Error) -> Error {
        if let urlError = error as? URLError {
            return urlError.code == .cancelled ? CancellationError() : APIError.transport(urlError)
        }
        return error
    }
}

private final class UploadBox {
    var data = Data()
    var file: URL?
    var progress: ((Int64, Int64) -> Void)?
    var completion: ((Result<Data, Error>) -> Void)?
}
