import AVFoundation
import Photos
import PhotosUI
import SwiftUI
import UIKit

// 委托回调与请求结束均在主队列，磁盘和网络工作交给 VideoRanges。
private final class VideoLoader: NSObject, AVAssetResourceLoaderDelegate {
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var remote: URL?
    private var file: URL?

    func asset(_ url: URL, file: URL) -> AVURLAsset {
        guard !url.isFileURL, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return AVURLAsset(url: url) }
        parts.scheme = "yunce-video"
        guard let playback = parts.url else { return AVURLAsset(url: url) }
        self.remote = url
        self.file = file
        let asset = AVURLAsset(url: playback)
        asset.resourceLoader.setDelegate(self, queue: .main)
        return asset
    }

    func stop() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        tasks.removeValue(forKey: ObjectIdentifier(loadingRequest))?.cancel()
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard let remote, let file else { return false }
        let id = ObjectIdentifier(request)
        tasks[id] = Task { @MainActor [weak self] in
            defer { self?.tasks[id] = nil }
            do {
                let data = request.dataRequest
                var offset = max(data?.requestedOffset ?? 0, data?.currentOffset ?? 0)
                let size = VideoRanges.blockSize
                while !Task.isCancelled {
                    let start = offset / size * size
                    let block = try await VideoRanges.shared.block(remote: remote, file: file, at: start)
                    guard !Task.isCancelled, !request.isCancelled else { return }
                    if let info = request.contentInformationRequest {
                        info.contentType = block.type
                        info.contentLength = block.total
                        info.isByteRangeAccessSupported = true
                    }
                    guard let data else { break }
                    let end = data.requestsAllDataToEndOfResource ? block.total
                        : min(block.total, data.requestedOffset + Int64(data.requestedLength))
                    let next = min(end, start + Int64(block.bytes.count))
                    guard offset < next else { break }
                    data.respond(with: block.bytes.subdata(in: Int(offset - start)..<Int(next - start)))
                    offset = next
                    if offset >= end { break }
                }
                if !Task.isCancelled { request.finishLoading() }
            } catch {
                if !Task.isCancelled { request.finishLoading(with: error) }
            }
        }
        return true
    }
}

struct ViewerInput {
    var zoomed = false
    var reserveBottom = false
    var onTap: () -> Void = {}
    var onDoubleTap: () -> Void = {}
    var onMotionBegan: () -> Void = {}
    var onMotion: (CGFloat, CGFloat, CGFloat, CGFloat, Bool) -> Void = { _, _, _, _, _ in }
    var onPinchBegan: () -> Void = {}
    var onPinch: (CGFloat) -> Void = { _ in }
    var onPinchEnded: () -> Void = {}
}

struct LivePhotoPlayer: UIViewRepresentable {
    var livePhoto: PHLivePhoto
    var input: ViewerInput

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        view.clipsToBounds = true
        view.delegate = context.coordinator
        view.playbackGestureRecognizer.isEnabled = true
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped))
        view.addGestureRecognizer(tap)
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.panned(_:)))
        pan.delegate = context.coordinator
        pan.cancelsTouchesInView = false
        view.addGestureRecognizer(pan)
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinched(_:)))
        pinch.delegate = context.coordinator
        view.addGestureRecognizer(pinch)
        return view
    }

    func updateUIView(_ uiView: PHLivePhotoView, context: Context) {
        context.coordinator.input = input
        guard uiView.livePhoto !== livePhoto else { return }
        uiView.livePhoto = livePhoto
        guard !context.coordinator.didHint else { return }
        context.coordinator.didHint = true
        try? AVAudioSession.sharedInstance().setCategory(.ambient, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        uiView.startPlayback(with: .hint)
    }

    final class Coordinator: NSObject, PHLivePhotoViewDelegate, UIGestureRecognizerDelegate {
        var input = ViewerInput()
        var didHint = false
        private var playing = false
        private var suppressNextTap = false
        private var startPoint: CGPoint = .zero
        private var lastTap: TimeInterval = 0

        func livePhotoView(_ livePhotoView: PHLivePhotoView, willBeginPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
            guard playbackStyle == .full else { return }
            playing = true
        }

        func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
            guard playbackStyle == .full else { return }
            playing = false
            suppressNextTap = true
        }

        @objc func tapped() {
            if suppressNextTap {
                suppressNextTap = false
                return
            }
            guard !playing else { return }
            let now = CACurrentMediaTime()
            if now - lastTap < 0.3 {
                lastTap = 0
                input.onDoubleTap()
                return
            }
            lastTap = now
            input.onTap()
        }

        @objc func pinched(_ pinch: UIPinchGestureRecognizer) {
            switch pinch.state {
            case .began:
                input.onPinchBegan()
            case .changed:
                input.onPinch(pinch.scale)
            case .ended, .cancelled, .failed:
                input.onPinchEnded()
            default:
                break
            }
        }

        @objc func panned(_ pan: UIPanGestureRecognizer) {
            let point = pan.location(in: nil)
            let velocity = pan.velocity(in: nil)
            switch pan.state {
            case .began:
                startPoint = point
                suppressNextTap = true
                input.onMotionBegan()
            case .changed:
                input.onMotion(point.x - startPoint.x, point.y - startPoint.y, velocity.x, velocity.y, false)
            case .ended, .cancelled, .failed:
                input.onMotion(point.x - startPoint.x, point.y - startPoint.y, velocity.x, velocity.y, true)
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            if input.zoomed { return true }
            let velocity = pan.velocity(in: nil)
            if input.reserveBottom {
                let location = pan.location(in: pan.view)
                let height = pan.view?.bounds.height ?? 0
                if location.y > height - 88 { return false }
            }
            return hypot(velocity.x, velocity.y) > 40
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }
}

enum LivePhotoLoader {
    static func load(imageURL: URL, videoURL: URL, placeholder: UIImage?) async throws -> PHLivePhoto {
        try await withCheckedThrowingContinuation { continuation in
            let gate = LivePhotoGate(continuation)
            PHLivePhoto.request(
                withResourceFileURLs: [imageURL, videoURL],
                placeholderImage: placeholder,
                targetSize: CGSize(width: 1800, height: 1800),
                contentMode: .aspectFit
            ) { livePhoto, info in
                if (info[PHLivePhotoInfoCancelledKey] as? Bool) == true {
                    gate.fail(CancellationError())
                    return
                }
                if (info[PHLivePhotoInfoIsDegradedKey] as? Bool) == true {
                    return
                }
                if let error = info[PHLivePhotoInfoErrorKey] as? Error {
                    gate.fail(error)
                    return
                }
                guard let livePhoto else {
                    gate.fail(ArchiveError.missingLiveVideo)
                    return
                }
                gate.succeed(livePhoto)
            }
        }
    }
}

private final class LivePhotoGate: @unchecked Sendable {
    private var resumed = false
    private let lock = NSLock()
    private let continuation: CheckedContinuation<PHLivePhoto, Error>

    init(_ continuation: CheckedContinuation<PHLivePhoto, Error>) {
        self.continuation = continuation
    }

    func succeed(_ value: PHLivePhoto) {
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

struct StillPhotoView: View {
    var image: UIImage
    var onSingleTap: () -> Void = {}
    var onDoubleTap: () -> Void = {}
    @State private var lastTap: Date?

    var body: some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onTapGesture {
                let now = Date()
                if let lastTap, now.timeIntervalSince(lastTap) < 0.3 {
                    self.lastTap = nil
                    onDoubleTap()
                    return
                }
                lastTap = now
                onSingleTap()
            }
    }
}

@Observable
final class VideoPlayback {
    var playing = false
    var buffering = false
    var started = false
    var current: Double = 0
    var duration: Double = 0
    private(set) var scrubbing = false
    private var onBegin: () -> Void = {}
    private var onSeek: (Double) -> Void = { _ in }
    private var onSetPlaying: (Bool) -> Void = { _ in }

    func bind(begin: @escaping () -> Void, seek: @escaping (Double) -> Void, setPlaying: @escaping (Bool) -> Void) {
        onBegin = begin
        onSeek = seek
        onSetPlaying = setPlaying
    }

    func unbind() {
        onBegin = {}
        onSeek = { _ in }
        onSetPlaying = { _ in }
    }

    func reset() {
        playing = false
        buffering = false
        started = false
        current = 0
        duration = 0
        scrubbing = false
    }

    func toggle() {
        onSetPlaying(!playing)
    }

    func play() {
        onSetPlaying(true)
    }

    func beginScrub() {
        scrubbing = true
        onBegin()
    }

    func scrub(to time: Double) {
        guard scrubbing else { return }
        current = time
    }

    func endScrub() {
        onSeek(current)
    }

    func finishScrub() {
        scrubbing = false
    }

    func apply(playing: Bool, buffering: Bool, time: Double, duration: Double) {
        if duration.isFinite, duration > 0 {
            self.duration = duration
        }
        guard !scrubbing else { return }
        self.buffering = buffering
        self.playing = playing
        if playing { started = true }
        guard time.isFinite else { return }
        let upper = self.duration > 0 ? self.duration : time
        current = min(max(time, 0), upper)
    }
}

struct StreamingVideoPlayer: UIViewRepresentable {
    var url: URL
    var cacheFile: URL
    var attempt: Int
    var poster: UIImage?
    var input: ViewerInput
    var playback: VideoPlayback
    var onFailure: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> PlayerSurface {
        let view = PlayerSurface()
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ view: PlayerSurface, context: Context) {
        context.coordinator.parent = self
        context.coordinator.attach(to: view)
    }

    static func dismantleUIView(_ view: PlayerSurface, coordinator: Coordinator) {
        view.playerLayer.player?.pause()
        coordinator.invalidate()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: StreamingVideoPlayer
        private let loader = VideoLoader()
        private var loaded: URL?
        private var loadedAttempt = -1
        private var statusObs: NSKeyValueObservation?
        private var controlObs: NSKeyValueObservation?
        private var keepUpObs: NSKeyValueObservation?
        private var tick: Any?
        private var posterView: UIImageView?
        private var startPoint: CGPoint = .zero
        private var reportedFailure = false
        private var hasStarted = false
        private var userPaused = false
        private var holding = false
        private var resumeAfterScrub = false
        private var seekGeneration = 0
        private var lastTap: TimeInterval = 0
        private weak var surface: PlayerSurface?
        private weak var player: AVPlayer?

        init(_ parent: StreamingVideoPlayer) {
            self.parent = parent
        }

        func attach(to view: PlayerSurface) {
            surface = view
            installGestures(on: view)
            bindPlayback()
            guard loaded != parent.url || loadedAttempt != parent.attempt else {
                updatePoster(parent.poster, on: view, reset: false)
                requestAutoPlay()
                return
            }
            releasePlayer()
            loaded = parent.url
            loadedAttempt = parent.attempt
            reportedFailure = false
            hasStarted = false
            userPaused = false
            holding = false
            resumeAfterScrub = false
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let asset = loader.asset(parent.url, file: parent.cacheFile)
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 2
            let player = AVPlayer(playerItem: item)
            player.automaticallyWaitsToMinimizeStalling = true
            self.player = player
            view.playerLayer.player = player
            updatePoster(parent.poster, on: view, reset: true)
            statusObs = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                if item.status == .readyToPlay {
                    Task { @MainActor in self?.requestAutoPlay() }
                    return
                }
                guard item.status == .failed else { return }
                let message = item.error?.localizedDescription ?? "视频打不开"
                Task { @MainActor in
                    guard let self, !self.reportedFailure else { return }
                    self.reportedFailure = true
                    self.parent.onFailure(message)
                }
            }
            controlObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in
                    self?.noteControl()
                }
            }
            keepUpObs = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
                let keepUp = item.isPlaybackLikelyToKeepUp
                Task { @MainActor in
                    guard let self else { return }
                    if keepUp {
                        self.resumeIfStalled()
                    }
                    self.publish()
                }
            }
            let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
            tick = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
                self?.publish()
            }
            requestAutoPlay()
        }

        private func bindPlayback() {
            parent.playback.bind(
                begin: { [weak self] in self?.beginScrub() },
                seek: { [weak self] time in self?.seek(to: time) },
                setPlaying: { [weak self] play in self?.setPlaying(play) }
            )
        }

        private func beginScrub() {
            seekGeneration += 1
            if !holding {
                resumeAfterScrub = !userPaused && (player.map { !isAtEnd($0) } ?? false)
            }
            holding = true
            player?.pause()
        }

        private func seek(to seconds: Double) {
            seekGeneration += 1
            let generation = seekGeneration
            guard let player else {
                holding = false
                parent.playback.finishScrub()
                return
            }
            let time = CMTime(seconds: max(seconds, 0), preferredTimescale: 600)
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.seekGeneration == generation else { return }
                    let resume = self.resumeAfterScrub
                    self.resumeAfterScrub = false
                    self.holding = false
                    self.parent.playback.finishScrub()
                    if resume {
                        self.userPaused = false
                        self.player?.play()
                    } else {
                        self.userPaused = true
                    }
                    self.publish()
                }
            }
        }

        private func setPlaying(_ play: Bool) {
            guard let player else { return }
            if play {
                userPaused = false
                holding = false
                let now = player.currentTime().seconds
                let dur = player.currentItem?.duration.seconds ?? .nan
                if now.isFinite, dur.isFinite, dur > 0, now >= dur - 0.15 {
                    player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak player] _ in
                        player?.play()
                    }
                } else {
                    player.play()
                }
            } else {
                userPaused = true
                player.pause()
            }
        }

        private func noteControl() {
            guard let player else { return }
            if player.timeControlStatus == .playing {
                hasStarted = true
                posterView?.isHidden = true
            } else if player.timeControlStatus == .paused {
                resumeIfStalled()
            }
            publish()
        }

        private func resumeIfStalled() {
            guard !userPaused, !holding, let player, !isAtEnd(player) else { return }
            guard player.timeControlStatus != .playing else { return }
            player.play()
        }

        private func isAtEnd(_ player: AVPlayer) -> Bool {
            let now = player.currentTime().seconds
            let dur = player.currentItem?.duration.seconds ?? .nan
            return now.isFinite && dur.isFinite && dur > 0 && now >= dur - 0.15
        }

        private func isWaiting(_ player: AVPlayer) -> Bool {
            if player.timeControlStatus == .waitingToPlayAtSpecifiedRate { return true }
            if player.reasonForWaitingToPlay != nil { return true }
            return player.currentItem?.isPlaybackBufferEmpty == true && player.timeControlStatus != .playing
        }

        private func publish() {
            guard let player else { return }
            let waiting = !userPaused && !holding && !isAtEnd(player) && isWaiting(player)
            let playing = player.timeControlStatus == .playing || waiting
            parent.playback.apply(
                playing: playing,
                buffering: waiting,
                time: player.currentTime().seconds,
                duration: player.currentItem?.duration.seconds ?? .nan
            )
        }

        private func requestAutoPlay() {
            guard !userPaused, !holding, let player, !isAtEnd(player) else { return }
            if player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                return
            }
            player.play()
        }

        func invalidate() {
            releasePlayer()
            parent.playback.unbind()
        }

        private func releasePlayer() {
            loader.stop()
            statusObs?.invalidate()
            controlObs?.invalidate()
            keepUpObs?.invalidate()
            statusObs = nil
            controlObs = nil
            keepUpObs = nil
            if let tick, let player {
                player.removeTimeObserver(tick)
            }
            tick = nil
            player?.pause()
            surface?.playerLayer.player = nil
            player = nil
        }

        private func updatePoster(_ image: UIImage?, on view: PlayerSurface, reset: Bool) {
            if reset {
                posterView?.removeFromSuperview()
                posterView = nil
            }
            if posterView == nil {
                guard let image else { return }
                let imageView = UIImageView(image: image)
                imageView.contentMode = .scaleAspectFit
                imageView.frame = view.bounds
                imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                view.addSubview(imageView)
                posterView = imageView
            } else if let image {
                posterView?.image = image
            }
            posterView?.isHidden = hasStarted
        }

        private func installGestures(on view: PlayerSurface) {
            guard !(view.gestureRecognizers ?? []).contains(where: { $0.name == "yunce.pull" }) else { return }
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
            pan.name = "yunce.pull"
            pan.delegate = self
            pan.cancelsTouchesInView = false
            view.addGestureRecognizer(pan)
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
            pinch.name = "yunce.pinch"
            pinch.delegate = self
            view.addGestureRecognizer(pinch)
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            tap.name = "yunce.tap"
            tap.cancelsTouchesInView = false
            tap.delegate = self
            view.addGestureRecognizer(tap)
        }

        @objc private func tapped() {
            let now = CACurrentMediaTime()
            if now - lastTap < 0.3 {
                lastTap = 0
                parent.input.onDoubleTap()
                return
            }
            lastTap = now
            parent.input.onTap()
        }

        @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
            switch pinch.state {
            case .began:
                parent.input.onPinchBegan()
            case .changed:
                parent.input.onPinch(pinch.scale)
            case .ended, .cancelled, .failed:
                parent.input.onPinchEnded()
            default:
                break
            }
        }

        @objc private func panned(_ pan: UIPanGestureRecognizer) {
            let point = pan.location(in: nil)
            let velocity = pan.velocity(in: nil)
            switch pan.state {
            case .began:
                startPoint = point
                parent.input.onMotionBegan()
            case .changed:
                parent.input.onMotion(point.x - startPoint.x, point.y - startPoint.y, velocity.x, velocity.y, false)
            case .ended, .cancelled, .failed:
                parent.input.onMotion(point.x - startPoint.x, point.y - startPoint.y, velocity.x, velocity.y, true)
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            if parent.input.zoomed { return true }
            let velocity = pan.velocity(in: nil)
            if parent.input.reserveBottom {
                let location = pan.location(in: pan.view)
                let height = pan.view?.bounds.height ?? 0
                if location.y > height - 88 { return false }
            }
            return hypot(velocity.x, velocity.y) > 40
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }
}

struct LiveStreamPlayer: UIViewRepresentable {
    var url: URL
    var cacheFile: URL
    var still: UIImage?
    var input: ViewerInput
    var onBuffer: (Double) -> Void
    var onFailure: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> LiveStage {
        let view = LiveStage()
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ view: LiveStage, context: Context) {
        context.coordinator.parent = self
        context.coordinator.attach(to: view)
        context.coordinator.refreshStill()
    }

    static func dismantleUIView(_ view: LiveStage, coordinator: Coordinator) {
        view.playerView.playerLayer.player?.pause()
        coordinator.invalidate()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: LiveStreamPlayer
        private let loader = VideoLoader()
        private var loaded: URL?
        private var observations: [NSKeyValueObservation] = []
        private var endObs: NSObjectProtocol?
        private var pressing = false
        private var introPlayed = false
        private var playingClip = false
        private var playGeneration = 0
        private var reportedPercent = -1
        private var startPoint: CGPoint = .zero
        private var lastTap: TimeInterval = 0
        private weak var stage: LiveStage?
        private weak var player: AVPlayer?

        init(_ parent: LiveStreamPlayer) {
            self.parent = parent
        }

        func attach(to view: LiveStage) {
            stage = view
            installGestures(on: view)
            guard loaded != parent.url else {
                refreshStill()
                return
            }
            releasePlayer()
            loaded = parent.url
            pressing = false
            introPlayed = false
            playingClip = false
            playGeneration += 1
            reportedPercent = -1
            refreshStill()
            view.playerView.isHidden = true
            let asset = loader.asset(parent.url, file: parent.cacheFile)
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 3
            let player = AVPlayer(playerItem: item)
            player.automaticallyWaitsToMinimizeStalling = true
            player.actionAtItemEnd = .pause
            self.player = player
            view.playerView.playerLayer.player = player
            observations.append(item.observe(\.status, options: [.new]) { [weak self] item, _ in
                if item.status == .failed {
                    let message = item.error?.localizedDescription ?? "实况视频打不开"
                    DispatchQueue.main.async { self?.parent.onFailure(message) }
                    return
                }
                DispatchQueue.main.async {
                    self?.reportBuffer()
                    self?.considerPlayback()
                }
            })
            observations.append(item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async {
                    self?.reportBuffer()
                    self?.considerPlayback()
                }
            })
            observations.append(item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async {
                    self?.reportBuffer()
                    self?.considerPlayback()
                }
            })
            reportBuffer()
            endObs = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                self?.introPlayed = true
                self?.settle()
            }
        }

        func refreshStill() {
            stage?.stillView.image = parent.still
        }

        private func reportBuffer() {
            let fraction: Double
            if bufferCoversClip() {
                fraction = 1
            } else if let item = player?.currentItem {
                let duration = item.duration.seconds
                if duration.isFinite, duration > 0.2 {
                    let need = min(duration, 3.0)
                    var covered = 0.0
                    for value in item.loadedTimeRanges {
                        let range = value.timeRangeValue
                        let start = range.start.seconds
                        let end = CMTimeGetSeconds(CMTimeRangeGetEnd(range))
                        if start <= 0.25 { covered = max(covered, end) }
                    }
                    fraction = min(max(covered / need, 0), 0.99)
                } else {
                    fraction = 0
                }
            } else {
                fraction = 0
            }
            let percent = fraction >= 1 ? 100 : Int((fraction * 100).rounded(.down))
            guard percent != reportedPercent else { return }
            reportedPercent = percent
            parent.onBuffer(fraction)
        }

        private func bufferCoversClip() -> Bool {
            guard let item = player?.currentItem, item.status == .readyToPlay else { return false }
            let duration = item.duration.seconds
            guard duration.isFinite, duration > 0.2 else { return false }
            let need = min(duration, 3.0)
            for value in item.loadedTimeRanges {
                let range = value.timeRangeValue
                let start = range.start.seconds
                let end = CMTimeGetSeconds(CMTimeRangeGetEnd(range))
                guard start <= 0.25, end + 0.2 >= need else { continue }
                if need + 0.25 >= duration { return true }
                if item.isPlaybackLikelyToKeepUp { return true }
            }
            return false
        }

        private func considerPlayback() {
            guard !playingClip, bufferCoversClip() else { return }
            guard pressing || !introPlayed else { return }
            if !pressing { introPlayed = true }
            startClip()
        }

        private func startClip() {
            playingClip = true
            playGeneration += 1
            let generation = playGeneration
            player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.playingClip, self.playGeneration == generation else { return }
                    self.stage?.playerView.isHidden = false
                    self.player?.play()
                }
            }
        }

        private func settle() {
            playingClip = false
            playGeneration += 1
            stage?.playerView.isHidden = true
            player?.pause()
            player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }

        func invalidate() {
            releasePlayer()
        }

        private func releasePlayer() {
            loader.stop()
            observations.forEach { $0.invalidate() }
            observations.removeAll()
            if let endObs {
                NotificationCenter.default.removeObserver(endObs)
                self.endObs = nil
            }
            player?.pause()
            stage?.playerView.playerLayer.player = nil
            player = nil
        }

        private func installGestures(on view: LiveStage) {
            guard !(view.gestureRecognizers ?? []).contains(where: { $0.name == "yunce.live.press" }) else { return }
            let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
            press.name = "yunce.live.press"
            press.minimumPressDuration = 0.2
            press.delegate = self
            view.addGestureRecognizer(press)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
            pan.name = "yunce.pull"
            pan.delegate = self
            pan.cancelsTouchesInView = false
            view.addGestureRecognizer(pan)
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
            pinch.name = "yunce.pinch"
            pinch.delegate = self
            view.addGestureRecognizer(pinch)
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            tap.name = "yunce.tap"
            tap.cancelsTouchesInView = false
            tap.delegate = self
            view.addGestureRecognizer(tap)
        }

        @objc private func pressed(_ press: UILongPressGestureRecognizer) {
            switch press.state {
            case .began:
                pressing = true
                playingClip = false
                playGeneration += 1
                player?.pause()
                stage?.playerView.isHidden = true
                if bufferCoversClip() { introPlayed = true }
                considerPlayback()
            case .ended, .cancelled, .failed:
                pressing = false
                if playingClip {
                    introPlayed = true
                    settle()
                }
            default:
                break
            }
        }

        @objc private func tapped() {
            let now = CACurrentMediaTime()
            if now - lastTap < 0.3 {
                lastTap = 0
                parent.input.onDoubleTap()
                return
            }
            lastTap = now
            parent.input.onTap()
        }

        @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
            switch pinch.state {
            case .began:
                parent.input.onPinchBegan()
            case .changed:
                parent.input.onPinch(pinch.scale)
            case .ended, .cancelled, .failed:
                parent.input.onPinchEnded()
            default:
                break
            }
        }

        @objc private func panned(_ pan: UIPanGestureRecognizer) {
            let point = pan.location(in: nil)
            let velocity = pan.velocity(in: nil)
            switch pan.state {
            case .began:
                startPoint = point
                parent.input.onMotionBegan()
            case .changed:
                parent.input.onMotion(point.x - startPoint.x, point.y - startPoint.y, velocity.x, velocity.y, false)
            case .ended, .cancelled, .failed:
                parent.input.onMotion(point.x - startPoint.x, point.y - startPoint.y, velocity.x, velocity.y, true)
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            if parent.input.zoomed { return true }
            let velocity = pan.velocity(in: nil)
            return hypot(velocity.x, velocity.y) > 40
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer is UILongPressGestureRecognizer || otherGestureRecognizer is UILongPressGestureRecognizer {
                return false
            }
            return true
        }
    }
}

final class LiveStage: UIView {
    let stillView = UIImageView()
    let playerView = PlayerSurface()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        stillView.contentMode = .scaleAspectFit
        stillView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        playerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        playerView.isHidden = true
        addSubview(stillView)
        addSubview(playerView)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        stillView.frame = bounds
        playerView.frame = bounds
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class PlayerSurface: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        playerLayer.backgroundColor = UIColor.clear.cgColor
        playerLayer.videoGravity = .resizeAspect
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for subview in subviews {
            subview.frame = bounds
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
