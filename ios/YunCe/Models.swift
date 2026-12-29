import Darwin
import Foundation
import Observation

enum PhotoKind: String, Codable {
    case image
    case live
    case video

    var title: String {
        switch self {
        case .image: "照片"
        case .live: "实况图"
        case .video: "视频"
        }
    }
}

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all
    case live
    case image
    case video

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .live: "实况"
        case .image: "照片"
        case .video: "视频"
        }
    }

    var kindQuery: String? {
        self == .all ? nil : rawValue
    }
}

struct UploadDevice: Identifiable, Hashable, Decodable, Sendable {
    let id: String
    let name: String

    static let unknown = UploadDevice(id: "unknown", name: "未知设备")

    // 使用产品型号，避免将用户给手机起的私人名称传到云册。
    static func modelName(fallback: String) -> String {
        var info = utsname()
        guard uname(&info) == 0 else { return fallback }
        var machine = withUnsafeBytes(of: &info.machine) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        #if targetEnvironment(simulator)
        machine = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine
        #endif
        return modelNames[machine] ?? fallback
    }

    private static let modelNames: [String: String] = [
        "iPhone11,2": "iPhone XS", "iPhone11,4": "iPhone XS Max", "iPhone11,6": "iPhone XS Max",
        "iPhone11,8": "iPhone XR", "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro",
        "iPhone12,5": "iPhone 11 Pro Max", "iPhone12,8": "iPhone SE 2",
        "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12", "iPhone13,3": "iPhone 12 Pro",
        "iPhone13,4": "iPhone 12 Pro Max", "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13", "iPhone14,6": "iPhone SE 3",
        "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus", "iPhone15,2": "iPhone 14 Pro",
        "iPhone15,3": "iPhone 14 Pro Max", "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max", "iPhone17,1": "iPhone 16 Pro",
        "iPhone17,2": "iPhone 16 Pro Max", "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e", "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone Air", "iPhone18,5": "iPhone 17e",
        "iPhone19,2": "iPhone 18 Pro", "iPhone19,3": "iPhone 18 Pro Max", "iPhone19,7": "iPhone 18 Pro Max",
        "iPad7,5": "iPad 6", "iPad7,6": "iPad 6", "iPad7,11": "iPad 7", "iPad7,12": "iPad 7",
        "iPad11,6": "iPad 8", "iPad11,7": "iPad 8", "iPad12,1": "iPad 9", "iPad12,2": "iPad 9",
        "iPad13,18": "iPad 10", "iPad13,19": "iPad 10", "iPad15,7": "iPad A16", "iPad15,8": "iPad A16",
        "iPad13,16": "iPad Air 5", "iPad13,17": "iPad Air 5", "iPad14,1": "iPad mini 6", "iPad14,2": "iPad mini 6",
        "iPad16,3": "iPad Pro 11 (M4)", "iPad16,4": "iPad Pro 11 (M4)",
        "iPad16,5": "iPad Pro 13 (M4)", "iPad16,6": "iPad Pro 13 (M4)",
        "iPad17,1": "iPad Pro 11 (M5)", "iPad17,2": "iPad Pro 11 (M5)",
        "iPad17,3": "iPad Pro 13 (M5)", "iPad17,4": "iPad Pro 13 (M5)",
    ]
}

struct CloudPhoto: Identifiable, Hashable, Decodable {
    var id: String
    var kind: PhotoKind
    var width: Int
    var height: Int
    var duration: Double?
    var takenAt: Date?
    var createdAt: Date
    var byteSize: Int64
    var imageFilename: String?
    var videoFilename: String?
    var imageType: String?
    var videoType: String?
    var hasImage: Bool
    var hasVideo: Bool
    var hasThumbnail: Bool?
    var contentId: String?
    var deduped: Bool
    var latitude: Double?
    var longitude: Double?
    var devices: [UploadDevice]?

    var displayDate: Date { takenAt ?? createdAt }

    func isNewer(than other: CloudPhoto) -> Bool {
        displayDate == other.displayDate ? id > other.id : displayDate > other.displayDate
    }

    func matches(_ device: UploadDevice?) -> Bool {
        guard let device else { return true }
        guard let devices else { return false }
        return device.id == UploadDevice.unknown.id ? devices.isEmpty : devices.contains { $0.id == device.id }
    }
}

struct PhotoPage: Decodable {
    var items: [CloudPhoto]
    var total: Int
    var liveCount: Int
    var nextBefore: String?
    // 旧服务器不返回此字段，新服务器的空相册返回空数组。
    var devices: [UploadDevice]?
}

struct PhotoSection: Identifiable {
    var day: Date
    var photos: [CloudPhoto]
    var id: String { String(day.timeIntervalSince1970) }
    var title: String { YunCeFormat.dayTitle(day) }
}

@Observable
final class UploadJob: Identifiable, Equatable {
    let id: UUID
    let localIdentifier: String
    var title = "照片"
    var phase = "等待上传"
    var progress = 0.0
    var error: String?
    var speedText = ""
    var speedBytes = 0.0
    var bytesSent: Int64 = 0
    var bytesExpected: Int64 = 0
    var uploadSession: String?
    var exportFolder: String?
    var digest: String?

    init(localIdentifier: String, id: UUID = UUID()) {
        self.id = id
        self.localIdentifier = localIdentifier
    }

    var stored: StoredUpload {
        StoredUpload(id: id, localIdentifier: localIdentifier, session: uploadSession,
                     exportFolder: exportFolder, error: error, digest: digest)
    }

    convenience init(restoring row: StoredUpload) {
        self.init(localIdentifier: row.localIdentifier, id: row.id)
        uploadSession = row.session
        exportFolder = row.exportFolder
        digest = row.digest
        error = row.error
        if error != nil { phase = "上传失败" }
    }

    static func == (lhs: UploadJob, rhs: UploadJob) -> Bool { lhs === rhs }
}

struct UploadLogLine: Identifiable, Equatable {
    var id = UUID()
    var time: Date
    var message: String
}

enum ServerURL {
    static func normalize(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            text = "http://" + text
        }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        components.scheme = scheme
        return components.url
    }

    static func canonical(_ raw: String) -> String? {
        guard let url = normalize(raw) else { return nil }
        var text = url.absoluteString
        while text.hasSuffix("/") {
            text.removeLast()
        }
        return text
    }

    static func candidates(from raw: String) -> [URL] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var found: [String] = []
        if let data = text.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let urls = object["urls"] as? [String] {
            found.append(contentsOf: urls)
        } else {
            found = text.split(whereSeparator: { $0.isNewline || $0 == " " || $0 == "," || $0 == "，" }).map(String.init)
        }
        var result: [URL] = []
        var seen = Set<String>()
        for item in found {
            guard let canonical = canonical(item), let url = normalize(item), seen.insert(canonical).inserted else { continue }
            result.append(url)
        }
        return result
    }
}

enum YunCeFormat {
    static func dayTitle(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "今天" }
        if calendar.isDateInYesterday(date) { return "昨天" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            formatter.setLocalizedDateFormatFromTemplate("MMMdEEEE")
        } else {
            formatter.setLocalizedDateFormatFromTemplate("yMMMd")
        }
        return formatter.string(from: date)
    }

    static func fullDate(_ date: Date, weekday: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = weekday ? "yyyy年M月d日 EEEE HH:mm" : "yyyy年M月d日 HH:mm"
        return formatter.string(from: date)
    }

    static func viewerDate(_ date: Date, now: Date = Date()) -> (title: String, time: String) {
        let calendar = Calendar.current
        let title: String
        if calendar.isDateInToday(date) {
            title = "今天"
        } else if calendar.isDateInYesterday(date) {
            title = "昨天"
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
                formatter.setLocalizedDateFormatFromTemplate("MMMd")
            } else {
                formatter.setLocalizedDateFormatFromTemplate("yMMMd")
            }
            title = formatter.string(from: date)
        }
        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "zh_CN")
        timeFormatter.setLocalizedDateFormatFromTemplate("jm")
        return (title, timeFormatter.string(from: date))
    }

    static func duration(_ seconds: Double) -> String {
        if seconds < 60 {
            return String(format: "%.1f 秒", seconds)
        }
        let whole = Int(seconds.rounded())
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    private static let logClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        formatter.timeZone = .autoupdatingCurrent
        return formatter
    }()

    static func clock(_ date: Date) -> String {
        logClock.string(from: date)
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 1 else { return "0 KB/秒" }
        let text = ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond.rounded()), countStyle: .file)
        return "\(text)/秒"
    }

    static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

extension Int64 {
    var fileSizeText: String {
        ByteCountFormatter.string(fromByteCount: self, countStyle: .file)
    }
}

extension Array where Element == CloudPhoto {
    func groupedByDay() -> [PhotoSection] {
        let calendar = Calendar.current
        var sections: [PhotoSection] = []
        for photo in self {
            let day = calendar.startOfDay(for: photo.displayDate)
            if let index = sections.indices.last, calendar.isDate(sections[index].day, inSameDayAs: day) {
                sections[index].photos.append(photo)
            } else {
                sections.append(PhotoSection(day: day, photos: [photo]))
            }
        }
        return sections
    }
}
