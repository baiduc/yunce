import CryptoKit
import Foundation

struct UploadSessionMismatch: Error {}

enum APIError: LocalizedError {
    case badURL
    case server(status: Int, message: String)
    case transport(URLError)
    case decoding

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

private final class UploadCursor {
    var image: Int64
    var video: Int64
    var thumbnail: Int64
    var total: Int64
    var progress: (Int64, Int64, Bool) -> Void

    init(image: Int64, video: Int64, thumbnail: Int64, total: Int64, progress: @escaping (Int64, Int64, Bool) -> Void) {
        self.image = image
        self.video = video
        self.thumbnail = thumbnail
        self.total = total
        self.progress = progress
    }

    func report(committed: Bool = false) {
        progress(image + video + thumbnail, total, committed)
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

    func storedCopy(of bundle: ExportBundle, base: URL) async throws -> CloudPhoto? {
        let digest = try await Task.detached(priority: .userInitiated) {
            try ContentDigest.hex(kind: bundle.kind, image: bundle.imageURL, video: bundle.videoURL)
        }.value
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
        bundle: ExportBundle,
        base: URL,
        progress: @escaping (Int64, Int64, Bool) -> Void,
        trace: @escaping (String) -> Void = { _ in }
    ) async throws -> CloudPhoto {
        let imageSize = Self.length(bundle.imageURL)
        let videoSize = Self.length(bundle.videoURL)
        let thumbSize = Self.length(bundle.thumbnailURL)
        let total = imageSize + videoSize + thumbSize
        let opened = try await openUpload(
            session: session,
            base: base,
            image: imageSize,
            video: videoSize,
            thumbnail: thumbSize
        )
        let cursor = UploadCursor(
            image: min(opened.image, imageSize),
            video: min(opened.video, videoSize),
            thumbnail: min(opened.thumbnail, thumbSize),
            total: total,
            progress: progress
        )
        if opened.image > 0 || opened.video > 0 || opened.thumbnail > 0 {
            trace("接着传：照片 \(byteText(opened.image))，视频 \(byteText(opened.video))，预览 \(byteText(opened.thumbnail))")
        }
        cursor.image = try await pump(
            session: session,
            base: base,
            role: "image",
            file: bundle.imageURL,
            size: imageSize,
            offset: cursor.image,
            trace: trace,
            report: { cursor.image = $0; cursor.report() }
        )
        cursor.video = try await pump(
            session: session,
            base: base,
            role: "video",
            file: bundle.videoURL,
            size: videoSize,
            offset: cursor.video,
            trace: trace,
            report: { cursor.video = $0; cursor.report() }
        )
        cursor.thumbnail = try await pump(
            session: session,
            base: base,
            role: "thumbnail",
            file: bundle.thumbnailURL,
            size: thumbSize,
            offset: cursor.thumbnail,
            trace: trace,
            report: { cursor.thumbnail = $0; cursor.report() }
        )
        cursor.report(committed: true)
        trace("文件已交完，开始等电脑保存")
        let saving = Date()
        let photo = try await finishUpload(session: session, bundle: bundle, base: base)
        trace("电脑保存完成，用了 \(spanText(Date().timeIntervalSince(saving)))")
        return photo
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
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: value) { return date }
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
        base: URL,
        image: Int64,
        video: Int64,
        thumbnail: Int64
    ) async throws -> (image: Int64, video: Int64, thumbnail: Int64) {
        var request = makeRequest(base: base, path: "v1/uploads", method: "POST", query: [])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "id": session,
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
        return (Self.number(object["image"]), Self.number(object["video"]), Self.number(object["thumbnail"]))
    }

    private func pump(
        session: String,
        base: URL,
        role: String,
        file: URL?,
        size: Int64,
        offset start: Int64,
        trace: @escaping (String) -> Void,
        report: @escaping (Int64) -> Void
    ) async throws -> Int64 {
        guard let file, size > 0 else {
            report(0)
            return 0
        }
        var offset = start
        report(offset)
        while offset < size {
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
            if next == offset || next < 0 || next > size {
                throw APIError.server(status: 409, message: "偏移对不上")
            }
            offset = next
            report(offset)
        }
        return offset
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
            if offset == 0 {
                (status, payload) = try await transfers.exchangeFile(
                    request: request,
                    file: file,
                    label: label,
                    length: length,
                    trace: trace
                ) { sent, _ in
                    handed(min(max(sent, 0), length))
                }
            } else {
                (status, payload) = try await transfers.exchangeStream(
                    request: request,
                    label: label,
                    length: length,
                    trace: trace
                ) {
                    SliceFeeder(url: file, offset: offset, length: length)
                } progress: { sent, _ in
                    handed(min(max(sent, 0), length))
                }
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
    var stop: (() -> Void)?
}

private final class SliceFeeder: @unchecked Sendable {
    let input: InputStream
    var onProgress: ((Int64) -> Void)?
    private let output: OutputStream
    private let url: URL
    private let offset: UInt64
    private let length: Int64
    private let lock = NSLock()
    private var stopped = false

    init?(url: URL, offset: Int64, length: Int64) {
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 1024 * 1024, inputStream: &input, outputStream: &output)
        guard let input, let output, offset >= 0, length > 0 else { return nil }
        self.input = input
        self.output = output
        self.url = url
        self.offset = UInt64(offset)
        self.length = length
    }

    func start() {
        let output = self.output
        let url = self.url
        let offset = self.offset
        let length = self.length
        let onProgress = self.onProgress
        Thread.detachNewThread { [weak self] in
            output.schedule(in: .current, forMode: .default)
            output.open()
            defer { self?.stop() }
            guard let handle = try? FileHandle(forReadingFrom: url) else { return }
            defer { try? handle.close() }
            do {
                try handle.seek(toOffset: offset)
            } catch {
                return
            }
            var left = length
            var handed: Int64 = 0
            var reported: Int64 = 0
            while left > 0 {
                if self?.isStopped() == true { return }
                let data = handle.readData(ofLength: Int(min(Int64(64 * 1024), left)))
                if data.isEmpty { return }
                var sent = 0
                var stalls = 0
                let finished = data.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                    while sent < data.count {
                        if self?.isStopped() == true { return false }
                        let count = output.write(base.advanced(by: sent), maxLength: data.count - sent)
                        if count > 0 {
                            sent += count
                            handed += Int64(count)
                            if handed - reported >= 32 * 1024 || handed == length {
                                reported = handed
                                onProgress?(handed)
                            }
                            stalls = 0
                            continue
                        }
                        if output.streamStatus == .error || output.streamStatus == .closed {
                            return false
                        }
                        stalls += 1
                        if stalls > 200 { return false }
                        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                    }
                    return true
                }
                if !finished { return }
                left -= Int64(data.count)
            }
        }
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        lock.unlock()
        output.close()
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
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
    private var paced = Date.distantPast
    private let forward: (Int64, Int64) -> Void

    init(_ forward: @escaping (Int64, Int64) -> Void) {
        self.forward = forward
    }

    func submit(sent: Int64, expected: Int64) {
        let now = Date()
        lock.lock()
        let due = sent != last && (
            last < 0
                || now.timeIntervalSince(paced) >= 0.1
                || (expected > 0 && sent >= expected)
        )
        if due {
            last = sent
            paced = now
        }
        lock.unlock()
        if due {
            forward(sent, expected)
        }
    }
}

private final class TransferBox {
    var data = Data()
    var progress: ((Double) -> Void)?
    var uploadProgress: ((Int64, Int64) -> Void)?
    var destination: URL?
    var downloadResult: URL?
    var storedError: Error?
    var completion: ((Result<Data, Error>) -> Void)?
    var downloadCompletion: ((Result<URL, Error>) -> Void)?
    var rawCompletion: ((Result<(Int, Data), Error>) -> Void)?
    var makeStream: (() -> InputStream?)?
    var stopStream: (() -> Void)?
}

private final class TransferCenter: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate {
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 180
        configuration.timeoutIntervalForResource = 60 * 60
        configuration.waitsForConnectivity = true
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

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
        label: String = "",
        length: Int64 = 0,
        trace: @escaping (String) -> Void = { _ in },
        progress: @escaping (Int64, Int64) -> Void
    ) async throws -> (Int, Data) {
        let holder = UploadTaskHolder()
        let gate = ByteProgress(progress)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.uploadTask(with: request, fromFile: file)
                holder.task = task
                let box = TransferBox()
                box.rawCompletion = { continuation.resume(with: $0) }
                box.uploadProgress = { sent, expected in
                    gate.submit(sent: sent, expected: expected)
                }
                store(box, for: task)
                task.resume()
                self.watch(task, gate)
                self.narrate(task, label: label, length: length, trace: trace)
            }
        } onCancel: {
            holder.task?.cancel()
        }
    }

    func exchangeStream(
        request: URLRequest,
        label: String = "",
        length: Int64 = 0,
        trace: @escaping (String) -> Void = { _ in },
        makeFeeder: @escaping () -> SliceFeeder?,
        progress: @escaping (Int64, Int64) -> Void
    ) async throws -> (Int, Data) {
        let holder = UploadTaskHolder()
        let gate = ByteProgress(progress)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.uploadTask(withStreamedRequest: request)
                holder.task = task
                let box = TransferBox()
                box.rawCompletion = { continuation.resume(with: $0) }
                box.uploadProgress = { sent, expected in
                    gate.submit(sent: sent, expected: expected)
                }
                box.makeStream = { [weak box] in
                    let feeder = makeFeeder()
                    box?.stopStream = { feeder?.stop() }
                    holder.stop = { feeder?.stop() }
                    feeder?.start()
                    return feeder?.input
                }
                store(box, for: task)
                task.resume()
                self.watch(task, gate)
                self.narrate(task, label: label, length: length, trace: trace)
            }
        } onCancel: {
            holder.stop?()
            holder.task?.cancel()
        }
    }

    private func narrate(
        _ task: URLSessionTask,
        label: String,
        length: Int64,
        trace: @escaping (String) -> Void
    ) {
        guard !label.isEmpty else { return }
        Task {
            var mark = task.countOfBytesSent
            var markAt = Date()
            while task.state == .running || task.state == .suspended {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if task.state != .running && task.state != .suspended { return }
                let sent = task.countOfBytesSent
                let now = Date()
                let expected = task.countOfBytesExpectedToSend
                let total = expected > 0 ? expected : length
                let state = Self.describe(task)
                let idle = now.timeIntervalSince(markAt)
                if sent != mark {
                    trace("\(label) 仍在发出：系统已发送 \(byteText(sent)) / \(byteText(total))，这 \(spanText(idle)) 增加了 \(byteText(sent - mark))，\(state)")
                    mark = sent
                    markAt = now
                } else if length > 0 && sent >= length {
                    trace("\(label) 字节已经交完 \(byteText(sent))，进度不动是在等电脑回复，已等 \(spanText(idle))，\(state)")
                } else {
                    trace("\(label) 停住：系统已发送 \(byteText(sent)) / \(byteText(total))，\(spanText(idle)) 没有新字节，\(state)")
                }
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

    private func watch(_ task: URLSessionTask, _ progress: ByteProgress) {
        Task {
            while task.state == .running {
                progress.submit(sent: task.countOfBytesSent, expected: task.countOfBytesExpectedToSend)
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            if task.state == .completed {
                progress.submit(sent: task.countOfBytesSent, expected: task.countOfBytesExpectedToSend)
            }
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
        box.stopStream?()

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
        let progress = boxes[task.taskIdentifier]?.progress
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
