import AVFoundation
import CoreLocation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

struct ExportBundle: Sendable {
    var directory: URL
    var kind: PhotoKind
    var imageURL: URL?
    var videoURL: URL?
    var thumbnailURL: URL?
    var imageFilename: String?
    var videoFilename: String?
    var imageType: String?
    var videoType: String?
    var width: Int
    var height: Int
    var duration: Double?
    var takenAt: Date?
    var contentID: String?
    var latitude: Double?
    var longitude: Double?
}

enum ArchiveError: LocalizedError {
    case missingAsset
    case missingImage
    case missingLiveVideo
    case emptyFile
    case unsupported
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingAsset:
            return "在相册里找不到这张照片。请允许云册访问照片后再试。"
        case .missingImage:
            return "没有读到照片原文件。"
        case .missingLiveVideo:
            return "没有取到实况图的配套视频。如果它还在 iCloud，请先在「照片」里打开一次，等原片下载完再上传。"
        case .emptyFile:
            return "原文件是空的，已取消上传。"
        case .unsupported:
            return "这种媒体暂时不能上传。"
        case .saveFailed(let reason):
            return "保存到相册失败：\(reason)"
        }
    }
}

/// 实况图必须原样带走静图和 paired video。
/// 不要转码、不要只传 JPEG，否则存回相册后就不再是实况图。
/// 读取和导出都离开主线程。全选时这些调用若占着主线程，导出完成回调进不来，任务和手机会一起停住。
enum PhotoArchive {
    // 沙盒路径可能在重装更新时改变。队列只保存导出子目录名，丢失时重新导出。
    private static let exportRoot = URL.cachesDirectory.appendingPathComponent("YunCeExport", isDirectory: true)

    static func exportDirectory(_ folder: String?) -> URL? {
        guard let folder, UUID(uuidString: folder) != nil else { return nil }
        return exportRoot.appendingPathComponent(folder, isDirectory: true)
    }

    static func sweepExports(keeping folders: Set<String>) {
        let manager = FileManager.default
        let cutoff = Date().addingTimeInterval(-86400)
        let files = try? manager.contentsOfDirectory(at: exportRoot, includingPropertiesForKeys: [.contentModificationDateKey])
        for file in files ?? [] {
            guard UUID(uuidString: file.lastPathComponent) != nil, !folders.contains(file.lastPathComponent),
                  let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified < cutoff else { continue }
            try? manager.removeItem(at: file)
        }
    }

    static func previewTitle(for localIdentifier: String) -> String {
        guard let asset = fetch(localIdentifier) else { return "照片" }
        let resources = PHAssetResource.assetResources(for: asset)
        if let name = resources.first?.originalFilename, !name.isEmpty {
            return URL(fileURLWithPath: name).lastPathComponent
        }
        if asset.mediaSubtypes.contains(.photoLive) { return "实况图" }
        if asset.mediaType == .video { return "视频" }
        return "照片"
    }

    static func export(
        localIdentifier: String,
        progress: @escaping (String, Double) -> Void
    ) async throws -> ExportBundle {
        let relay = ProgressRelay(progress)
        let task = Task.detached(priority: .userInitiated) {
            try await Self.exportOffMain(localIdentifier: localIdentifier) { phase, value in
                relay.send(phase, value)
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func exportOffMain(
        localIdentifier: String,
        progress: @escaping (String, Double) -> Void
    ) async throws -> ExportBundle {
        try Task.checkCancellation()
        guard let asset = fetch(localIdentifier) else { throw ArchiveError.missingAsset }
        let directory = exportRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )

        do {
            let resources = PHAssetResource.assetResources(for: asset)
            let kind: PhotoKind
            if asset.mediaSubtypes.contains(.photoLive) {
                kind = .live
            } else if asset.mediaType == .video {
                kind = .video
            } else if asset.mediaType == .image {
                kind = .image
            } else {
                throw ArchiveError.unsupported
            }

            var imageURL: URL?
            var videoURL: URL?
            var imageFilename: String?
            var videoFilename: String?
            var imageType: String?
            var videoType: String?

            switch kind {
            case .live:
                let renderedImage = pick(resources, [.photo])
                let renderedVideo = pick(resources, [.pairedVideo])
                let originalImage = pick(resources, [.fullSizePhoto])
                let originalVideo = pick(resources, [.fullSizePairedVideo])
                let imageResource: PHAssetResource?
                let videoResource: PHAssetResource?
                if let renderedImage, let renderedVideo {
                    imageResource = renderedImage
                    videoResource = renderedVideo
                } else if let originalImage, let originalVideo {
                    imageResource = originalImage
                    videoResource = originalVideo
                } else {
                    imageResource = renderedImage ?? originalImage
                    videoResource = renderedVideo ?? originalVideo
                }
                guard let imageResource else { throw ArchiveError.missingImage }
                guard let videoResource else { throw ArchiveError.missingLiveVideo }
                let image = try await write(imageResource, to: directory, fallback: "photo.heic", phase: "正在导出静图", range: 0.05...0.42, progress: progress)
                var videoFallback = filename(for: videoResource, fallback: "paired.mov")
                if videoFallback == image.name {
                    videoFallback = "paired-\(videoFallback)"
                }
                let video = try await write(videoResource, to: directory, name: videoFallback, phase: "正在导出实况视频", range: 0.42...0.9, progress: progress)
                imageURL = image.url
                videoURL = video.url
                imageFilename = image.name
                videoFilename = video.name
                imageType = image.mime
                videoType = video.mime
            case .image:
                guard let imageResource = pick(resources, [.photo, .fullSizePhoto, .alternatePhoto]) else {
                    throw ArchiveError.missingImage
                }
                let image = try await write(imageResource, to: directory, fallback: "photo.jpg", phase: "正在导出照片", range: 0.05...0.88, progress: progress)
                imageURL = image.url
                imageFilename = image.name
                imageType = image.mime
            case .video:
                guard let videoResource = pick(resources, [.video, .fullSizeVideo]) else {
                    throw ArchiveError.missingImage
                }
                let video = try await write(videoResource, to: directory, fallback: "video.mov", phase: "正在导出视频", range: 0.05...0.88, progress: progress)
                videoURL = video.url
                videoFilename = video.name
                videoType = video.mime
            }

            if let imageURL, fileSize(imageURL) <= 0 { throw ArchiveError.emptyFile }
            if let videoURL, fileSize(videoURL) <= 0 { throw ArchiveError.emptyFile }

            var thumbnailURL: URL?
            let originalSize: Int64
            switch kind {
            case .image, .live:
                originalSize = imageURL.map { fileSize($0) } ?? 0
            case .video:
                originalSize = videoURL.map { fileSize($0) } ?? 0
            }
            if kind == .video || originalSize >= 300 * 1024 {
                report(progress, "正在生成预览", 0.94)
                let thumb = directory.appendingPathComponent("thumbnail.jpg")
                if let data = try? await thumbnailData(asset) {
                    try data.write(to: thumb, options: .atomic)
                    thumbnailURL = thumb
                }
            }

            try Task.checkCancellation()
            let contentID = await contentIdentifier(image: imageURL, video: videoURL)
            let located = await PhotoLocation.read(image: imageURL, video: videoURL)
                ?? PhotoLocation.coordinate(asset.location)
            report(progress, "正在准备上传", 1)
            return ExportBundle(
                directory: directory,
                kind: kind,
                imageURL: imageURL,
                videoURL: videoURL,
                thumbnailURL: thumbnailURL,
                imageFilename: imageFilename,
                videoFilename: videoFilename,
                imageType: imageType,
                videoType: videoType,
                width: asset.pixelWidth,
                height: asset.pixelHeight,
                duration: asset.duration > 0 ? asset.duration : nil,
                takenAt: asset.creationDate,
                contentID: contentID,
                latitude: located?.latitude,
                longitude: located?.longitude
            )
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    enum Saved { case original, separate }

    static func save(_ photo: CloudPhoto, image: URL?, video: URL?) async throws -> Saved {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw ArchiveError.saveFailed("没有写入相册的权限")
        }
        if photo.hasImage && image == nil { throw ArchiveError.missingImage }
        if photo.hasVideo && video == nil { throw ArchiveError.missingLiveVideo }
        for url in [image, video].compactMap({ $0 }) where fileSize(url) <= 0 { throw ArchiveError.emptyFile }

        func write(still: URL?, movie: URL?, paired: Bool, converted: Bool = false) async throws {
            try await PHPhotoLibrary.shared().performChanges {
                func makeAsset() -> PHAssetCreationRequest {
                    let request = PHAssetCreationRequest.forAsset()
                    if let taken = photo.takenAt { request.creationDate = taken }
                    if let lat = photo.latitude, let lon = photo.longitude {
                        request.location = CLLocation(latitude: lat, longitude: lon)
                    }
                    return request
                }
                let request = makeAsset()
                if let still {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = converted ? "YunCe.jpg" : photo.imageFilename
                    request.addResource(with: .photo, fileURL: still, options: options)
                }
                if let movie {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = converted ? "YunCe.mov" : photo.videoFilename
                    let target = paired || still == nil ? request : makeAsset()
                    target.addResource(with: paired ? .pairedVideo : .video, fileURL: movie, options: options)
                }
            }
        }

        if photo.kind != .live {
            guard image != nil || video != nil else { throw ArchiveError.emptyFile }
            try await write(still: image, movie: video, paired: false)
            return .original
        }
        guard let image, let video else { throw ArchiveError.missingLiveVideo }
        if let id = makerAppleIdentifier(image), await quickTimeIdentifier(video) == id {
            try await write(still: image, movie: video, paired: true)
            return .original
        }
        // Android 动态照片的两部分没有 Apple 配对标识，只处理保存用的临时副本。
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let still = dir.appendingPathComponent("YunCe.jpg")
        let movie = dir.appendingPathComponent("YunCe.mov")
        do {
            let id = UUID().uuidString
            try pairedImage(image, to: still, id: id)
            try await pairedMovie(video, to: movie, id: id, timeUs: Int64(photo.contentId ?? "") ?? 0)
            try await write(still: still, movie: movie, paired: true, converted: true)
            return .original
        } catch {
            try Task.checkCancellation()
            // 不支持的编解码格式保留两个原件。一次事务避免只保存其中一半。
            try await write(still: image, movie: video, paired: false)
            return .separate
        }
    }

    private static func pairedImage(_ source: URL, to dest: URL, id: String) throws {
        guard let input = CGImageSourceCreateWithURL(source as CFURL, nil),
              let output = CGImageDestinationCreateWithURL(dest as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw ArchiveError.unsupported }
        var info = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [String: Any] ?? [:]
        info[kCGImagePropertyMakerAppleDictionary as String] = ["17": id]
        info[kCGImageDestinationLossyCompressionQuality as String] = 0.98
        CGImageDestinationAddImageFromSource(output, input, 0, info as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw ArchiveError.unsupported }
    }

    private static func pairedMovie(_ source: URL, to dest: URL, id: String, timeUs: Int64) async throws {
        let asset = AVURLAsset(url: source)
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: dest, fileType: .mov)
        let identifier = AVMutableMetadataItem()
        identifier.identifier = .quickTimeMetadataContentIdentifier
        identifier.value = id as NSString
        identifier.dataType = kCMMetadataBaseDataType_UTF8 as String
        writer.metadata = [identifier]
        var tracks: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for track in try await asset.load(.tracks) {
            guard track.mediaType == .video || track.mediaType == .audio else { continue }
            let descriptions = try await track.load(.formatDescriptions)
            let input = AVAssetWriterInput(mediaType: track.mediaType, outputSettings: nil, sourceFormatHint: descriptions.first)
            if track.mediaType == .video { input.transform = try await track.load(.preferredTransform) }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output), writer.canAdd(input) else { throw ArchiveError.unsupported }
            reader.add(output)
            writer.add(input)
            tracks.append((output, input))
        }
        guard tracks.contains(where: { $0.1.mediaType == .video }) else { throw ArchiveError.unsupported }
        let key = "com.apple.quicktime.still-image-time"
        let spec: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/" + key,
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_SInt8
        ]
        var format: CMMetadataFormatDescription?
        let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &format
        )
        guard status == noErr, let format else { throw ArchiveError.unsupported }
        let marker = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format)
        let adaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: marker)
        guard writer.canAdd(marker) else { throw ArchiveError.unsupported }
        writer.add(marker)
        let duration = try await asset.load(.duration)
        guard reader.startReading(), writer.startWriting() else { throw ArchiveError.unsupported }
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        writer.startSession(atSourceTime: .zero)
        let item = AVMutableMetadataItem()
        item.keySpace = .quickTimeMetadata
        item.key = key as NSString
        item.value = NSNumber(value: Int8(0))
        item.dataType = kCMMetadataBaseDataType_SInt8 as String
        let stamp = CMTime(value: max(0, timeUs), timescale: 1_000_000)
        let range = CMTimeRange(start: stamp < duration ? stamp : .zero, duration: CMTime(value: 1, timescale: 30))
        guard adaptor.append(AVTimedMetadataGroup(items: [item], timeRange: range)) else { throw ArchiveError.unsupported }
        marker.markAsFinished()
        // 交替写各轨道，避免音频或视频单独占满写入缓冲区。
        var open = Set(tracks.indices)
        while !open.isEmpty {
            try Task.checkCancellation()
            guard writer.status == .writing, reader.status != .failed else { throw ArchiveError.unsupported }
            var advanced = false
            for index in tracks.indices where open.contains(index) {
                let (output, input) = tracks[index]
                guard input.isReadyForMoreMediaData else { continue }
                advanced = true
                if let sample = output.copyNextSampleBuffer() {
                    guard input.append(sample) else { throw ArchiveError.unsupported }
                } else {
                    input.markAsFinished()
                    open.remove(index)
                }
            }
            if !advanced { try await Task.sleep(for: .milliseconds(5)) }
        }
        guard reader.status == .completed else { throw ArchiveError.unsupported }
        await writer.finishWriting()
        guard writer.status == .completed else { throw ArchiveError.unsupported }
    }

    private static func fetch(_ identifier: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
    }

    private static func pick(_ resources: [PHAssetResource], _ types: [PHAssetResourceType]) -> PHAssetResource? {
        for type in types {
            if let found = resources.first(where: { $0.type == type }) {
                return found
            }
        }
        return nil
    }

    private struct WrittenFile {
        var url: URL
        var name: String
        var mime: String
    }

    private static func write(
        _ resource: PHAssetResource,
        to directory: URL,
        fallback: String? = nil,
        name preferredName: String? = nil,
        phase: String,
        range: ClosedRange<Double>,
        progress: @escaping (String, Double) -> Void
    ) async throws -> WrittenFile {
        let name = preferredName ?? filename(for: resource, fallback: fallback ?? "file.bin")
        // 导出文件名和用户文件名分离，防止名为 thumbnail.jpg 的原片被覆盖。
        let ext = MediaCache.ext(name, default: "bin")
        let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let pace = ReportPace()
        options.progressHandler = { value in
            let mapped = range.lowerBound + (range.upperBound - range.lowerBound) * min(max(value, 0), 1)
            guard pace.ready(mapped) else { return }
            report(progress, phase, mapped)
        }
        report(progress, phase, range.lowerBound)
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        try Task.checkCancellation()
        return WrittenFile(url: url, name: name, mime: mime(for: resource, fallback: "application/octet-stream"))
    }

    private static func filename(for resource: PHAssetResource, fallback: String) -> String {
        let name = URL(fileURLWithPath: resource.originalFilename).lastPathComponent
        if name.isEmpty || name == "." || name == ".." { return fallback }
        return name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }

    private static func mime(for resource: PHAssetResource, fallback: String) -> String {
        if let type = UTType(resource.uniformTypeIdentifier), let value = type.preferredMIMEType {
            return value
        }
        return fallback
    }

    private static func thumbnailData(_ asset: PHAsset) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.version = .current
            options.isNetworkAccessAllowed = true
            let gate = ResumeGate(continuation)
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 384, height: 384),
                contentMode: .aspectFill,
                options: options
            ) { image, info in
                if (info?[PHImageCancelledKey] as? Bool) == true {
                    gate.fail(ArchiveError.missingImage)
                    return
                }
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true {
                    return
                }
                if let error = info?[PHImageErrorKey] as? Error {
                    gate.fail(error)
                    return
                }
                guard let image else {
                    gate.fail(ArchiveError.missingImage)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let data = image.jpegData(compressionQuality: 0.74) else {
                        gate.fail(ArchiveError.missingImage)
                        return
                    }
                    gate.succeed(data)
                }
            }
        }
    }

    private static func report(_ progress: @escaping (String, Double) -> Void, _ phase: String, _ value: Double) {
        progress(phase, value)
    }

    private static func contentIdentifier(image: URL?, video: URL?) async -> String? {
        if let image, let identifier = makerAppleIdentifier(image) {
            return identifier
        }
        if let video, let identifier = await quickTimeIdentifier(video) {
            return identifier
        }
        return nil
    }

    private static func makerAppleIdentifier(_ url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [AnyHashable: Any],
              let maker = properties[kCGImagePropertyMakerAppleDictionary] as? [AnyHashable: Any]
        else { return nil }
        let keys: [AnyHashable] = ["17", 17]
        for key in keys {
            if let text = maker[key] as? String, !text.isEmpty { return text }
            if let data = maker[key] as? Data, let text = String(data: data, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func quickTimeIdentifier(_ url: URL) async -> String? {
        let asset = AVURLAsset(url: url)
        guard let items = try? await asset.load(.metadata) else { return nil }
        for item in items {
            guard item.identifier == AVMetadataIdentifier.quickTimeMetadataContentIdentifier else { continue }
            if let value = try? await item.load(.stringValue), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func fileSize(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }
}

enum PhotoLocation {
    static func read(image: URL?, video: URL?) async -> (latitude: Double, longitude: Double)? {
        if let image, let coordinate = coordinate(image: image) {
            return coordinate
        }
        if let video, let coordinate = await coordinate(video: video) {
            return coordinate
        }
        return nil
    }

    static func cached(for photo: CloudPhoto) async -> (latitude: Double, longitude: Double)? {
        let image = MediaCache.file(id: photo.id, name: MediaRole.image.filename(for: photo))
        if fileExists(image), let coordinate = coordinate(image: image) {
            return coordinate
        }
        let video = MediaCache.file(id: photo.id, name: MediaRole.video.filename(for: photo))
        if fileExists(video), let coordinate = await coordinate(video: video) {
            return coordinate
        }
        return nil
    }

    static func coordinate(_ location: CLLocation?) -> (latitude: Double, longitude: Double)? {
        guard let coordinate = location?.coordinate else { return nil }
        return valid(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }

    static func coordinate(image url: URL) -> (latitude: Double, longitude: Double)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [AnyHashable: Any],
              let gps = properties[kCGImagePropertyGPSDictionary] as? [AnyHashable: Any],
              let rawLatitude = number(gps[kCGImagePropertyGPSLatitude]),
              let rawLongitude = number(gps[kCGImagePropertyGPSLongitude])
        else { return nil }
        let latitude = (gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S" ? -abs(rawLatitude) : abs(rawLatitude)
        let longitude = (gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W" ? -abs(rawLongitude) : abs(rawLongitude)
        return valid(latitude: latitude, longitude: longitude)
    }

    static func coordinate(video url: URL) async -> (latitude: Double, longitude: Double)? {
        let asset = AVURLAsset(url: url)
        guard let items = try? await asset.load(.metadata) else { return nil }
        for item in items {
            guard item.identifier == .quickTimeMetadataLocationISO6709 else { continue }
            if let value = try? await item.load(.stringValue), let coordinate = iso6709(value) {
                return coordinate
            }
        }
        return nil
    }

    private static func iso6709(_ raw: String) -> (latitude: Double, longitude: Double)? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = try? NSRegularExpression(pattern: #"^([+-]\d+(?:\.\d+)?)([+-]\d+(?:\.\d+)?)"#) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let latitudeRange = Range(match.range(at: 1), in: text),
              let longitudeRange = Range(match.range(at: 2), in: text),
              let latitude = Double(text[latitudeRange]),
              let longitude = Double(text[longitudeRange])
        else { return nil }
        return valid(latitude: latitude, longitude: longitude)
    }

    private static func valid(latitude: Double, longitude: Double) -> (latitude: Double, longitude: Double)? {
        guard latitude >= -90, latitude <= 90, longitude >= -180, longitude <= 180 else { return nil }
        return (latitude, longitude)
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text) }
        return nil
    }

    private static func fileExists(_ url: URL) -> Bool {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return size > 0
    }
}

private final class ProgressRelay: @unchecked Sendable {
    private let progress: (String, Double) -> Void

    init(_ progress: @escaping (String, Double) -> Void) {
        self.progress = progress
    }

    func send(_ phase: String, _ value: Double) {
        let progress = self.progress
        Task { @MainActor in
            progress(phase, value)
        }
    }
}

private final class ReportPace: @unchecked Sendable {
    private let lock = NSLock()
    private var last = CFAbsoluteTimeGetCurrent() - 1

    func ready(_ value: Double) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        if value < 0.999, now - last < 0.15 { return false }
        last = now
        return true
    }
}

private final class ResumeGate<T>: @unchecked Sendable {
    private var resumed = false
    private let lock = NSLock()
    private let continuation: CheckedContinuation<T, Error>

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func succeed(_ value: T) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        continuation.resume(returning: value)
    }

    func fail(_ error: Error) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        continuation.resume(throwing: error)
    }
}
