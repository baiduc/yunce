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

    var displayDate: Date { takenAt ?? createdAt }
}

struct PhotoPage: Decodable {
    var items: [CloudPhoto]
    var total: Int
    var liveCount: Int
    var nextBefore: String?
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
