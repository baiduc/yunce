import AVFoundation
import AVKit
import Photos
import PhotosUI
import SwiftUI
import UIKit

struct LivePhotoPlayer: UIViewRepresentable {
    var livePhoto: PHLivePhoto
    var onTap: () -> Void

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
        return view
    }

    func updateUIView(_ uiView: PHLivePhotoView, context: Context) {
        context.coordinator.onTap = onTap
        guard uiView.livePhoto !== livePhoto else { return }
        uiView.livePhoto = livePhoto
        guard !context.coordinator.didHint else { return }
        context.coordinator.didHint = true
        try? AVAudioSession.sharedInstance().setCategory(.ambient, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        uiView.startPlayback(with: .hint)
    }

    final class Coordinator: NSObject, PHLivePhotoViewDelegate {
        var onTap: () -> Void = {}
        var didHint = false
        private var playing = false
        private var suppressNextTap = false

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
            onTap()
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
    @State private var scale: CGFloat = 1
    @State private var singleTap: Task<Void, Never>?

    var body: some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .scaleEffect(scale)
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        scale = min(max(value, 1), 4)
                    }
                    .onEnded { _ in
                        withAnimation(.spring(duration: 0.25)) { scale = 1 }
                    }
            )
            .onTapGesture(count: 2) {
                singleTap?.cancel()
                withAnimation(.spring(duration: 0.25)) {
                    scale = scale > 1 ? 1 : 2.5
                }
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

struct LocalVideoPlayer: View {
    var url: URL
    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .onAppear {
                if player == nil {
                    player = AVPlayer(url: url)
                }
            }
            .onDisappear {
                player?.pause()
            }
    }
}
