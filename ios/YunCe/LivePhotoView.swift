import AVFoundation
import AVKit
import Photos
import PhotosUI
import SwiftUI
import UIKit

struct ViewerInput {
    var zoomed = false
    var reserveBottom = false
    var onTap: () -> Void = {}
    var onDoubleTap: () -> Void = {}
    var onMotionBegan: () -> Void = {}
    var onMotion: (CGFloat, CGFloat, Bool) -> Void = { _, _, _ in }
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
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped))
        tap.require(toFail: doubleTap)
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
            input.onTap()
        }

        @objc func doubleTapped() {
            input.onDoubleTap()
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
            switch pan.state {
            case .began:
                startPoint = point
                suppressNextTap = true
                input.onMotionBegan()
            case .changed:
                input.onMotion(point.x - startPoint.x, point.y - startPoint.y, false)
            case .ended, .cancelled, .failed:
                input.onMotion(point.x - startPoint.x, point.y - startPoint.y, true)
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
    @State private var singleTap: Task<Void, Never>?

    var body: some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onTapGesture(count: 2) {
                singleTap?.cancel()
                onDoubleTap()
            }
            .onTapGesture(count: 1) {
                singleTap?.cancel()
                singleTap = Task {
                    try? await Task.sleep(for: .milliseconds(260))
                    guard !Task.isCancelled else { return }
                    onSingleTap()
                }
            }
    }
}

struct StreamingVideoPlayer: UIViewControllerRepresentable {
    var url: URL
    var attempt: Int
    var poster: UIImage?
    var input: ViewerInput
    var onFailure: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> YunCePlayerController {
        let controller = YunCePlayerController()
        controller.showsPlaybackControls = true
        controller.videoGravity = .resizeAspect
        controller.allowsPictureInPicturePlayback = false
        controller.updatesNowPlayingInfoCenter = false
        context.coordinator.attach(to: controller)
        return controller
    }

    func updateUIViewController(_ controller: YunCePlayerController, context: Context) {
        context.coordinator.parent = self
        context.coordinator.attach(to: controller)
    }

    static func dismantleUIViewController(_ controller: YunCePlayerController, coordinator: Coordinator) {
        controller.player?.pause()
        coordinator.invalidate()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: StreamingVideoPlayer
        private var loaded: URL?
        private var loadedAttempt = -1
        private var statusObs: NSKeyValueObservation?
        private var timeObs: NSKeyValueObservation?
        private var posterView: UIImageView?
        private var startPoint: CGPoint = .zero
        private var reportedFailure = false
        private var hasStarted = false
        private var userPaused = false
        private weak var player: AVPlayer?

        init(_ parent: StreamingVideoPlayer) {
            self.parent = parent
        }

        func attach(to controller: YunCePlayerController) {
            installGestures(on: controller)
            controller.onAppear = { [weak self] in
                self?.requestAutoPlay()
            }
            guard loaded != parent.url || loadedAttempt != parent.attempt else {
                if posterView == nil {
                    installPoster(parent.poster, on: controller)
                } else if let poster = parent.poster {
                    posterView?.image = poster
                }
                return
            }
            loaded = parent.url
            loadedAttempt = parent.attempt
            reportedFailure = false
            hasStarted = false
            userPaused = false
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let asset = AVURLAsset(url: parent.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 2
            let player = AVPlayer(playerItem: item)
            player.automaticallyWaitsToMinimizeStalling = false
            self.player = player
            controller.player = player
            installPoster(parent.poster, on: controller)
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
            timeObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
                let status = player.timeControlStatus
                Task { @MainActor in
                    guard let self else { return }
                    if status == .playing {
                        self.hasStarted = true
                        self.posterView?.isHidden = true
                    } else if status == .paused, self.hasStarted {
                        self.userPaused = true
                    }
                }
            }
            requestAutoPlay()
        }

        private func requestAutoPlay() {
            guard !userPaused, let player else { return }
            player.playImmediately(atRate: 1)
        }

        func invalidate() {
            statusObs?.invalidate()
            timeObs?.invalidate()
            statusObs = nil
            timeObs = nil
        }

        private func installPoster(_ image: UIImage?, on controller: YunCePlayerController) {
            posterView?.removeFromSuperview()
            guard let image, let host = controller.contentOverlayView else { return }
            let view = UIImageView(image: image)
            view.contentMode = .scaleAspectFit
            view.frame = host.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(view)
            posterView = view
        }

        private func installGestures(on controller: YunCePlayerController) {
            guard !(controller.view.gestureRecognizers ?? []).contains(where: { $0.name == "yunce.pull" }) else { return }
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
            pan.name = "yunce.pull"
            pan.delegate = self
            pan.cancelsTouchesInView = false
            controller.view.addGestureRecognizer(pan)
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
            pinch.name = "yunce.pinch"
            pinch.delegate = self
            controller.view.addGestureRecognizer(pinch)
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.name = "yunce.double"
            doubleTap.cancelsTouchesInView = false
            controller.view.addGestureRecognizer(doubleTap)
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            tap.name = "yunce.tap"
            tap.cancelsTouchesInView = false
            tap.delegate = self
            tap.require(toFail: doubleTap)
            controller.view.addGestureRecognizer(tap)
        }

        @objc private func tapped() {
            parent.input.onTap()
        }

        @objc private func doubleTapped() {
            parent.input.onDoubleTap()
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
            switch pan.state {
            case .began:
                startPoint = point
                parent.input.onMotionBegan()
            case .changed:
                parent.input.onMotion(point.x - startPoint.x, point.y - startPoint.y, false)
            case .ended, .cancelled, .failed:
                parent.input.onMotion(point.x - startPoint.x, point.y - startPoint.y, true)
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

final class YunCePlayerController: AVPlayerViewController {
    var onAppear: (() -> Void)?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onAppear?()
    }
}
