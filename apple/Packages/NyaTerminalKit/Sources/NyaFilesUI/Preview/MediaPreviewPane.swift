import AVFoundation
import AVKit
import NyaCore
import SwiftUI

#if canImport(AppKit)
import AppKit
#endif

/// Unified Video & Audio Preview pane supporting:
/// - Zero-copy local playback (`AVURLAsset(url:)`)
/// - Cached remote playback & on-demand byte-range streaming via `RemoteAVAssetResourceLoader`
/// - Native `AVPlayerView` on macOS (floating/inline controls, speed menu, PiP) and `VideoPlayer` on iOS
/// - Clean dedicated Audio player card with scrub slider, play/pause, rate, and elapsed/remaining time
/// - Live `AVAsset` metadata inspection (duration, resolution, FPS) reported back to `PreviewSession`
/// - Graceful fallback when AVFoundation does not natively support a container/codec (e.g. MKV/VP9)
struct MediaPreviewPane: View {
    @Bindable var session: PreviewSession
    let content: MediaPreviewContent
    let onSaveAs: () -> Void

    @StateObject private var playerController = MediaPlayerController()

    var body: some View {
        ZStack {
            if let errorMsg = playerController.errorMessage {
                unsupportedMediaView(errorMsg)
            } else if content.isAudioOnly {
                audioPlayerView
            } else {
                videoPlayerView
            }

            if playerController.isBuffering && playerController.errorMessage == nil {
                ProgressView()
                    .controlSize(.regular)
                    .padding(14)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            playerController.load(source: content.source, backend: session.backend) { meta in
                session.resolvedMediaMetadata = meta
            }
        }
        .onChange(of: content.source) { _, nextSource in
            playerController.load(source: nextSource, backend: session.backend) { meta in
                session.resolvedMediaMetadata = meta
            }
        }
        .onDisappear {
            playerController.teardown()
        }
        .onReceive(NotificationCenter.default.publisher(for: .nyaPreviewToggleMediaPlayback)) { _ in
            playerController.togglePlayPause()
        }
    }

    @ViewBuilder
    private var videoPlayerView: some View {
        ZStack {
            Color.black
            #if canImport(AppKit)
            MacAVPlayerContainer(player: playerController.player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            #else
            VideoPlayer(player: playerController.player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
        }
    }

    private var audioPlayerView: some View {
        VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [.pink.opacity(0.28), .purple.opacity(0.22)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 112, height: 112)
                Image(systemName: playerController.isPlaying ? "waveform" : "music.note")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.primary)
            }

            VStack(spacing: 4) {
                Text(session.currentItem?.name ?? "Audio")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if let meta = session.resolvedMediaMetadata {
                    Text(meta.durationText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 6) {
                Slider(
                    value: Binding(
                        get: { playerController.currentTime },
                        set: { playerController.seek(to: $0) }
                    ),
                    in: 0...max(playerController.duration, 0.1)
                )
                .frame(maxWidth: 380)

                HStack {
                    Text(formatSeconds(playerController.currentTime))
                    Spacer()
                    Text(formatSeconds(playerController.duration))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380)
            }

            HStack(spacing: 24) {
                Button {
                    playerController.seek(to: max(0, playerController.currentTime - 10))
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    playerController.togglePlayPause()
                } label: {
                    Image(systemName: playerController.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 52))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)

                Button {
                    playerController.seek(to: min(playerController.duration, playerController.currentTime + 10))
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                    Button("\(rate == 1.0 ? "1×" : String(format: "%.2g×", rate))") {
                        playerController.setRate(Float(rate))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(abs(Double(playerController.preferredRate) - rate) < 0.05 ? .accentColor : .secondary)
                }
            }
        }
        #if os(iOS)
        .padding(.horizontal, 20)
        .padding(.vertical, 24)
        #else
        .padding(32)
        #endif
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func unsupportedMediaView(_ errorMsg: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "film.stack")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(.secondary)
            Text("Cannot Play Media Format Natively")
                .font(.headline)
                .foregroundStyle(.primary)
            Text(errorMsg)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            HStack(spacing: 10) {
                Button("Copy Path") {
                    session.copyCurrentPath()
                }
                .buttonStyle(.bordered)
                Button(action: onSaveAs) {
                    #if os(iOS)
                    Label("Share / Save…", systemImage: "square.and.arrow.up")
                    #else
                    Label("Save As…", systemImage: "arrow.down.circle")
                    #endif
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func formatSeconds(_ secs: Double) -> String {
        guard secs.isFinite && secs >= 0 else { return "0:00" }
        let total = Int(secs)
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

extension Notification.Name {
    static let nyaPreviewToggleMediaPlayback = Notification.Name("moe.lyn.nyaterminal.v2.preview.toggleMediaPlayback")
}

@MainActor
private final class MediaPlayerController: ObservableObject {
    let player = AVPlayer()

    @Published var isPlaying: Bool = false
    @Published var isBuffering: Bool = true
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var preferredRate: Float = 1.0
    @Published var errorMessage: String?

    private var remoteLoader: RemoteAVAssetResourceLoader?
    nonisolated(unsafe) private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var bufferFullObservation: NSKeyValueObservation?
    private var metadataTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0

    func load(
        source: MediaSource,
        backend: any FileBackendProtocol,
        onMetadata: @escaping @MainActor (MediaMetadata) -> Void
    ) {
        teardown()
        loadGeneration &+= 1
        let gen = loadGeneration
        errorMessage = nil
        isBuffering = true
        currentTime = 0
        duration = 0

        let asset: AVURLAsset
        switch source {
        case .localFile(let url):
            asset = AVURLAsset(url: url)
        case .remoteStream(let nodeId, let path, let fileName, let totalSize):
            let loader = RemoteAVAssetResourceLoader(
                backend: backend,
                nodeId: nodeId,
                remotePath: path,
                fileName: fileName,
                totalSize: totalSize
            )
            self.remoteLoader = loader
            asset = loader.makeAsset()
        }

        let item = AVPlayerItem(asset: asset)
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            let status = observed.status
            let errText = observed.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                switch status {
                case .readyToPlay:
                    self.isBuffering = false
                    let dur = observed.duration.seconds
                    if dur.isFinite && dur > 0 {
                        self.duration = dur
                    }
                    self.player.playImmediately(atRate: self.preferredRate)
                case .failed:
                    self.isBuffering = false
                    self.errorMessage = errText ?? "Unsupported media codec or stream error."
                default:
                    break
                }
            }
        }

        rateObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
            let tc = observed.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.isPlaying = (tc == .playing)
                self.isBuffering = (tc == .waitingToPlayAtSpecifiedRate)
                self.syncLoaderBackpressure()
            }
        }

        bufferFullObservation = item.observe(\.isPlaybackBufferFull, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.syncLoaderBackpressure()
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let secs = time.seconds
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == gen, secs.isFinite else { return }
                self.currentTime = secs
            }
        }

        player.replaceCurrentItem(with: item)

        metadataTask = Task { [weak self] in
            do {
                let durTime = try await asset.load(.duration)
                let videoTracks = try await asset.loadTracks(withMediaType: .video)
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                var width = 0
                var height = 0
                var fps: Double? = nil
                if let vTrack = videoTracks.first {
                    let natural = try await vTrack.load(.naturalSize)
                    let transform = try await vTrack.load(.preferredTransform)
                    let transformed = natural.applying(transform)
                    width = Int(abs(transformed.width).rounded())
                    height = Int(abs(transformed.height).rounded())
                    let nominal = try await vTrack.load(.nominalFrameRate)
                    if nominal > 0 { fps = Double(nominal) }
                }
                guard !Task.isCancelled else { return }
                let meta = MediaMetadata(
                    durationSeconds: durTime.seconds.isFinite ? durTime.seconds : 0,
                    pixelWidth: width,
                    pixelHeight: height,
                    frameRate: fps,
                    hasVideo: !videoTracks.isEmpty,
                    hasAudio: !audioTracks.isEmpty
                )
                await MainActor.run {
                    guard let self, self.loadGeneration == gen else { return }
                    if meta.durationSeconds > 0 {
                        self.duration = meta.durationSeconds
                    }
                    onMetadata(meta)
                }
            } catch {
                // Metadata loading is best-effort.
            }
        }
    }

    func togglePlayPause() {
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            player.playImmediately(atRate: preferredRate)
        }
    }

    func setRate(_ rate: Float) {
        preferredRate = rate
        if player.timeControlStatus == .playing {
            player.rate = rate
        }
    }

    private func syncLoaderBackpressure() {
        guard let loader = remoteLoader else { return }
        let bufferFull = player.currentItem?.isPlaybackBufferFull ?? false
        let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        loader.setFetchAllowed(!bufferFull || waiting)
    }

    func seek(to seconds: Double) {
        remoteLoader?.setFetchAllowed(true)
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = seconds
    }

    func teardown() {
        loadGeneration &+= 1
        metadataTask?.cancel()
        metadataTask = nil
        statusObservation?.invalidate()
        statusObservation = nil
        rateObservation?.invalidate()
        rateObservation = nil
        bufferFullObservation?.invalidate()
        bufferFullObservation = nil
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        remoteLoader?.invalidate()
        remoteLoader = nil
        isPlaying = false
    }

    deinit {
        metadataTask?.cancel()
        statusObservation?.invalidate()
        rateObservation?.invalidate()
        bufferFullObservation?.invalidate()
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        remoteLoader?.invalidate()
    }
}

#if canImport(AppKit)
private struct MacAVPlayerContainer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.allowsPictureInPicturePlayback = true
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
        }
    }
}
#endif
