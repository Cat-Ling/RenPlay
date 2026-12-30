// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import AVFoundation
import AVKit
import Photos
import RenPlayCore
import SwiftUI
import UIKit

struct VideoThumbView: View {
    let item: AssetItem
    var gameID: UUID? = nil
    @State private var cached: CachedVideoThumb?

    private var sourceTag: String? {
        switch item.source {
        case .loose: return nil
        case .rpa: return "RPA"
        case .smb: return "SMB"
        }
    }

    var body: some View {
        ZStack {
            Color(white: 0.11)

            if let image = cached?.image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                VStack(spacing: 6) {
                    Image(systemName: item.isNativelyPlayableVideo || RenPlayVLCPlayer.isAvailable() ? "film" : "film.stack")
                        .font(.title2)
                        .foregroundStyle(.white.opacity(0.75))
                    HStack(spacing: 4) {
                        Text(item.fileExtensionUpper)
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.16), in: .capsule)
                        if let sourceTag {
                            Text(sourceTag)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.45), in: .capsule)
                        }
                    }
                    .foregroundStyle(.white.opacity(0.9))
                    if let bytes = item.estimatedByteCount, bytes > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
            }

            if cached?.image != nil {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.white.opacity(0.92))
                    .shadow(radius: 6)
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .clipped()
        .overlay(alignment: .bottom) {
            LinearGradient(
                colors: [.clear, .black.opacity(0.78)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 30)
            .overlay(alignment: .bottom) {
                HStack(spacing: 6) {
                    Text(item.displayName)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let dur = cached?.durationSeconds, dur > 0 {
                        Text(formatMediaDuration(dur))
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.black.opacity(0.55), in: .capsule)
                    } else if cached?.image != nil {
                        Text(item.fileExtensionUpper)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 5)
            }
        }
        .clipShape(.rect(cornerRadius: 8))
        .contentShape(.rect)
        .task(id: item.id) {
            guard item.isNativelyPlayableVideo || RenPlayVLCPlayer.isAvailable() else { return }
            if let hit = VideoThumbnailCache.shared.entry(forKey: item.id) {
                cached = hit
                return
            }
            let generated = await VideoThumbnailLoader.shared.load(for: item, gameID: gameID)
            guard !Task.isCancelled, let generated else { return }
            cached = generated
        }
        .onDisappear {
            cached = nil
        }
    }
}

struct FullscreenVideoPlayerView: View {
    private enum Backend {
        case none
        case avPlayer
        case vlc
        case externalFallback
    }

    let items: [AssetItem]
    var smbReader: SMBPooledReader? = nil

    @State private var currentIndex: Int
    @State private var backend: Backend = .none
    @State private var avPlayer: AVPlayer?
    @State private var vlcController = VLCVideoController()
    @State private var showVLCControls = true
    @State private var isScrubbingVLC = false
    @State private var vlcScrubSeconds: Double = 0
    @State private var currentPlaybackURL: URL?
    @State private var localVideoURL: URL?
    @State private var tempFileToDelete: URL?
    @State private var streamSessionID = UUID()
    @State private var loadGeneration = 0
    @State private var isPreparing = false
    @State private var prepProgress: Double = 0
    @State private var prepStatus: String = ""
    @State private var playbackError: String?
    @State private var loopEnabled = false
    @State private var showInfoSheet = false
    @State private var videoMeta: DecodedImageMeta?
    @State private var saveToastMessage: String?
    @State private var shareActivityURL: URL?
    @State private var endObserver: NSObjectProtocol?
    @State private var statusObservation: NSKeyValueObservation?
    @State private var isExporting = false
    @State private var triedVLCFallback = false

    @Environment(\.dismiss) private var dismiss

    init(items: [AssetItem], initialID: String, smbReader: SMBPooledReader? = nil) {
        self.items = items
        self.smbReader = smbReader
        let idx = items.firstIndex(where: { $0.id == initialID }) ?? 0
        _currentIndex = State(initialValue: idx)
    }

    private var currentItem: AssetItem? {
        guard !items.isEmpty else { return nil }
        return items[min(max(0, currentIndex), items.count - 1)]
    }

    private var tempDir: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("renplay-gallery-video", isDirectory: true)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar

                ZStack {
                    if let item = currentItem {
                        if isPreparing {
                            VStack(spacing: 12) {
                                ProgressView(value: prepProgress > 0 ? prepProgress : nil)
                                    .tint(.white)
                                    .frame(maxWidth: 240)
                                Text(prepStatus.isEmpty ? "Loading video..." : prepStatus)
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                            .padding(24)
                        } else if backend == .avPlayer, let avPlayer {
                            NativeAVPlayerView(player: avPlayer)
                                .ignoresSafeArea(edges: .bottom)
                        } else if backend == .vlc {
                            vlcPlayerSurface
                        } else if backend == .externalFallback {
                            externalPlayerFallback(for: item, reason: playbackError)
                        } else {
                            ProgressView()
                                .tint(.white)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let toast = saveToastMessage {
                VStack {
                    Spacer()
                    Label(toast, systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: .capsule)
                        .environment(\.colorScheme, .dark)
                        .padding(.bottom, 48)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(false)
        .task(id: currentIndex) {
            await loadCurrentVideo()
        }
        .sheet(isPresented: $showInfoSheet) {
            if let item = currentItem {
                AssetInfoSheet(item: item, meta: videoMeta)
                    .presentationDetents([.medium])
            }
        }
        .sheet(
            isPresented: Binding(
                get: { shareActivityURL != nil },
                set: { if !$0 { shareActivityURL = nil } }
            )
        ) {
            if let url = shareActivityURL {
                ActivityShareSheet(activityItems: [url])
                    .ignoresSafeArea()
            }
        }
        .onAppear {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        .onDisappear {
            teardownPlayers()
            LocalMediaStreamServer.shared.releaseSession(streamSessionID)
            cleanupTempFile()
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private var vlcPlayerSurface: some View {
        ZStack {
            VLCVideoSurfaceView(controller: vlcController)
                .ignoresSafeArea(edges: .bottom)
                .contentShape(.rect)
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showVLCControls.toggle()
                    }
                }

            if vlcController.isBuffering {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.2)
                    .allowsHitTesting(false)
            }

            if showVLCControls {
                VStack {
                    Spacer()
                    vlcTransportBar
                }
                .transition(.opacity)
            }
        }
    }

    private var vlcTransportBar: some View {
        let displayTime = isScrubbingVLC ? vlcScrubSeconds : vlcController.currentTime
        let duration = max(0, vlcController.duration)
        return VStack(spacing: 10) {
            if duration > 0 {
                HStack(spacing: 8) {
                    Text(formatMediaDuration(displayTime))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.9))
                    Slider(
                        value: Binding(
                            get: { min(displayTime, duration) },
                            set: { vlcScrubSeconds = $0 }
                        ),
                        in: 0...max(duration, 0.1)
                    ) { editing in
                        isScrubbingVLC = editing
                        if !editing {
                            vlcController.seek(to: vlcScrubSeconds)
                        }
                    }
                    .tint(.white)
                    Text(formatMediaDuration(duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.9))
                }
            }

            HStack(spacing: 28) {
                Button {
                    vlcController.seek(by: -10)
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.title2)
                }
                .accessibilityLabel("Back 10 seconds")

                Button {
                    vlcController.togglePlayPause()
                } label: {
                    Image(systemName: vlcController.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 46))
                }
                .accessibilityLabel(vlcController.isPlaying ? "Pause" : "Play")

                Button {
                    vlcController.seek(by: 10)
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.title2)
                }
                .accessibilityLabel("Forward 10 seconds")
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(.ultraThinMaterial)
        .environment(\.colorScheme, .dark)
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .contentShape(.circle)
            }
            .accessibilityLabel("Close video player")

            VStack(alignment: .leading, spacing: 1) {
                if let item = currentItem {
                    Text(item.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    let engineSuffix = backend == .vlc ? " • VLC" : ""
                    Text("\(currentIndex + 1) of \(items.count) • \(item.fileExtensionUpper)\(engineSuffix)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if items.count > 1 {
                Button {
                    currentIndex = (currentIndex - 1 + items.count) % items.count
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("Previous video")

                Button {
                    currentIndex = (currentIndex + 1) % items.count
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("Next video")
            }

            Button {
                loopEnabled.toggle()
            } label: {
                Image(systemName: "repeat")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(loopEnabled ? Color.accentColor : .white)
                    .frame(width: 32, height: 32)
            }
            .accessibilityLabel("Toggle loop playback")

            Button {
                showInfoSheet = true
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 16))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
            }
            .accessibilityLabel("Video info")

            Button {
                exportCurrentVideo()
            } label: {
                if isExporting {
                    ProgressView().tint(.white).controlSize(.small).frame(width: 32, height: 32)
                } else {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 16))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                }
            }
            .disabled(isExporting)
            .accessibilityLabel("Share video")

            if currentItem?.isNativelyPlayableVideo == true {
                Button {
                    saveCurrentVideoToPhotos()
                } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 16))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("Save video to Photos")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(white: 0.08))
    }

    private func externalPlayerFallback(for item: AssetItem, reason: String?) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "film.stack")
                .font(.system(size: 48))
                .foregroundStyle(.white.opacity(0.8))

            Text(item.fileExtensionUpper)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.16), in: .capsule)

            if let bytes = item.estimatedByteCount, bytes > 0 {
                Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.65))
            }

            Text(
                reason ?? "Cannot play .\(item.fileExtensionUpper.lowercased()) videos in-app. You can export or open it in an external player such as VLC or Infuse."
            )
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.85))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 28)

            Button {
                exportCurrentVideo()
            } label: {
                if isExporting {
                    HStack(spacing: 8) {
                        ProgressView().tint(.white).controlSize(.small)
                        Text(prepStatus.isEmpty ? "Preparing..." : prepStatus)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                } else {
                    Label("Share / Open in External Player", systemImage: "square.and.arrow.up")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isExporting)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loadCurrentVideo() async {
        loadGeneration += 1
        let gen = loadGeneration
        cleanupTempFile()
        currentPlaybackURL = nil
        playbackError = nil
        videoMeta = nil
        prepProgress = 0
        prepStatus = ""
        triedVLCFallback = false

        guard let item = currentItem else {
            teardownPlayers()
            backend = .none
            return
        }

        let canUseVLC = RenPlayVLCPlayer.isAvailable()
        if !item.isNativelyPlayableVideo && !canUseVLC {
            teardownPlayers()
            LocalMediaStreamServer.shared.releaseSession(streamSessionID)
            isPreparing = false
            backend = .externalFallback
            return
        }

        let targetBackend: Backend = item.isNativelyPlayableVideo ? .avPlayer : .vlc
        if targetBackend == .vlc && backend == .vlc {
            // Keep VLCVideoSurfaceView mounted across cycling so the drawable never goes stale.
            teardownAVPlayer()
            vlcController.stop()
        } else {
            teardownPlayers()
            backend = .none
        }

        let sessionID = streamSessionID
        LocalMediaStreamServer.shared.releaseSession(sessionID)

        let streamResult = await Task.detached(priority: .userInitiated) {
            LocalMediaStreamServer.shared.streamURL(for: item, sessionID: sessionID)
        }.value

        guard !Task.isCancelled, gen == loadGeneration else { return }

        let fileBytes = Int(item.estimatedByteCount ?? 0)
        if let streamResult {
            currentPlaybackURL = streamResult.url
            if !streamResult.isProxied {
                localVideoURL = streamResult.url
            }
            isPreparing = false
            if targetBackend == .avPlayer {
                await startAVPlayer(url: streamResult.url, item: item, fileBytes: fileBytes, generation: gen)
            } else {
                startVLCPlayer(url: streamResult.url, fileBytes: fileBytes)
            }
            return
        }

        // Fallback: materialize locally if HTTP range proxy could not be opened.
        isPreparing = true
        prepStatus = "Preparing \(item.displayName)..."
        let targetDir = tempDir
        let reader = smbReader
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try item.materializeToLocalURL(tempDir: targetDir, smbReader: reader) { frac, msg in
                    Task { @MainActor in
                        self.prepProgress = frac
                        self.prepStatus = msg
                    }
                }
            }.value
            guard !Task.isCancelled, gen == loadGeneration else {
                if result.isTemporary {
                    try? FileManager.default.removeItem(at: result.url)
                }
                return
            }

            currentPlaybackURL = result.url
            localVideoURL = result.url
            if result.isTemporary {
                tempFileToDelete = result.url
            }

            let resolvedBytes = (try? result.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? fileBytes
            isPreparing = false
            if targetBackend == .avPlayer {
                await startAVPlayer(url: result.url, item: item, fileBytes: resolvedBytes, generation: gen)
            } else {
                startVLCPlayer(url: result.url, fileBytes: resolvedBytes)
            }
        } catch {
            guard !Task.isCancelled, gen == loadGeneration else { return }
            isPreparing = false
            playbackError = error.localizedDescription
            backend = .externalFallback
        }
    }

    private func startAVPlayer(url: URL, item: AssetItem, fileBytes: Int, generation: Int) async {
        let asset = AVURLAsset(url: url)
        videoMeta = DecodedImageMeta(
            pixelWidth: 0,
            pixelHeight: 0,
            byteCount: fileBytes,
            durationSeconds: nil
        )

        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)
        player.actionAtItemEnd = .none

        statusObservation = playerItem.observe(\.status, options: [.new]) { obsItem, _ in
            if obsItem.status == .failed {
                let msg = obsItem.error?.localizedDescription ?? "iOS could not decode this video stream."
                Task { @MainActor in
                    guard generation == self.loadGeneration else { return }
                    if !self.triedVLCFallback && RenPlayVLCPlayer.isAvailable(),
                       let fallbackURL = self.currentPlaybackURL ?? self.localVideoURL {
                        self.triedVLCFallback = true
                        self.teardownAVPlayer()
                        self.startVLCPlayer(url: fallbackURL, fileBytes: fileBytes)
                    } else {
                        self.teardownAVPlayer()
                        self.playbackError = "\(msg) Try opening it in an external player such as VLC or Infuse."
                        self.backend = .externalFallback
                    }
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak player] _ in
            Task { @MainActor in
                guard let player else { return }
                if self.loopEnabled {
                    player.seek(to: .zero)
                    player.play()
                }
            }
        }

        avPlayer = player
        backend = .avPlayer
        isPreparing = false
        player.play()

        // Fetch duration and video dimensions after playback starts so HTTP startup never stalls.
        Task {
            let dur = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
            var pixelW = 0
            var pixelH = 0
            if let track = (try? await asset.loadTracks(withMediaType: .video))?.first,
               let nat = try? await track.load(.naturalSize),
               let tf = try? await track.load(.preferredTransform) {
                let sz = nat.applying(tf)
                pixelW = Int(abs(sz.width).rounded())
                pixelH = Int(abs(sz.height).rounded())
            }
            guard !Task.isCancelled, generation == loadGeneration else { return }
            videoMeta = DecodedImageMeta(
                pixelWidth: pixelW,
                pixelHeight: pixelH,
                byteCount: fileBytes,
                durationSeconds: (dur.isFinite && dur > 0) ? dur : nil
            )
        }
    }

    private func startVLCPlayer(url: URL, fileBytes: Int) {
        videoMeta = DecodedImageMeta(pixelWidth: 0, pixelHeight: 0, byteCount: fileBytes, durationSeconds: nil)
        showVLCControls = true
        vlcController.onEnded = {
            if loopEnabled {
                vlcController.replay()
            }
        }
        vlcController.onError = { msg in
            vlcController.stop()
            playbackError = "\(msg) Try opening it in an external player such as VLC or Infuse."
            backend = .externalFallback
        }
        vlcController.onMetadataUpdate = { width, height, duration in
            videoMeta = DecodedImageMeta(
                pixelWidth: width,
                pixelHeight: height,
                byteCount: fileBytes,
                durationSeconds: duration > 0 ? duration : nil
            )
        }
        backend = .vlc
        isPreparing = false
        vlcController.loadAndPlay(url: url)
    }

    private func teardownAVPlayer() {
        avPlayer?.pause()
        avPlayer = nil
        statusObservation?.invalidate()
        statusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    private func teardownPlayers() {
        teardownAVPlayer()
        vlcController.stop()
    }

    private func cleanupTempFile() {
        if let tempFileToDelete {
            try? FileManager.default.removeItem(at: tempFileToDelete)
            self.tempFileToDelete = nil
        }
        localVideoURL = nil
    }

    private func exportCurrentVideo() {
        guard let item = currentItem else { return }
        if let localVideoURL, FileManager.default.fileExists(atPath: localVideoURL.path) {
            shareActivityURL = localVideoURL
            return
        }
        isExporting = true
        prepStatus = "Preparing \(item.displayName)..."
        let targetDir = tempDir
        let reader = smbReader
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try item.materializeToLocalURL(tempDir: targetDir, smbReader: reader) { frac, msg in
                        Task { @MainActor in
                            self.prepProgress = frac
                            self.prepStatus = msg
                        }
                    }
                }.value
                localVideoURL = result.url
                if result.isTemporary {
                    tempFileToDelete = result.url
                }
                isExporting = false
                shareActivityURL = result.url
            } catch {
                isExporting = false
                showToast("Could not prepare video")
            }
        }
    }

    private func saveCurrentVideoToPhotos() {
        guard let item = currentItem, item.isNativelyPlayableVideo else { return }
        let reader = smbReader
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                showToast("Photos access denied")
                return
            }
            do {
                let urlToSave: URL
                if let localVideoURL, FileManager.default.fileExists(atPath: localVideoURL.path) {
                    urlToSave = localVideoURL
                } else {
                    let targetDir = tempDir
                    let result = try await Task.detached(priority: .userInitiated) {
                        try item.materializeToLocalURL(tempDir: targetDir, smbReader: reader)
                    }.value
                    localVideoURL = result.url
                    if result.isTemporary { tempFileToDelete = result.url }
                    urlToSave = result.url
                }
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: urlToSave)
                }
                showToast("Saved to Photos")
            } catch {
                showToast("Could not save video")
            }
        }
    }

    private func showToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            saveToastMessage = message
        }
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            withAnimation(.easeInOut(duration: 0.25)) {
                if saveToastMessage == message {
                    saveToastMessage = nil
                }
            }
        }
    }
}

@MainActor
@Observable
private final class VLCVideoController {
    var isPlaying = false
    var isBuffering = false
    var currentTime: Double = 0
    var duration: Double = 0

    var onEnded: (() -> Void)?
    var onError: ((String) -> Void)?
    var onMetadataUpdate: ((Int, Int, Double) -> Void)?

    private var player: RenPlayVLCPlayer?
    private var containerView: UIView?
    private var activeVideoView: UIView?
    private var pendingURL: URL?
    private var hasStartedPlayback = false
    private var hasReportedVideoSize = false
    private var lastTimePublish: Double = -1

    func attach(drawable container: UIView) {
        containerView = container
        if let pendingURL {
            self.pendingURL = nil
            start(url: pendingURL, in: container)
        } else if let activeVideoView, activeVideoView.superview !== container {
            activeVideoView.frame = container.bounds
            activeVideoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(activeVideoView)
        }
    }

    func detach(drawable container: UIView) {
        guard containerView === container else { return }
        containerView = nil
        activeVideoView?.removeFromSuperview()
        player?.setDrawable(nil)
    }

    func loadAndPlay(url: URL) {
        stop()
        if let containerView {
            start(url: url, in: containerView)
        } else {
            pendingURL = url
        }
    }

    private func start(url: URL, in container: UIView) {
        activeVideoView?.removeFromSuperview()
        for sub in container.subviews {
            sub.removeFromSuperview()
        }
        let videoView = UIView(frame: container.bounds)
        videoView.backgroundColor = .black
        videoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(videoView)
        activeVideoView = videoView

        guard let vlc = RenPlayVLCPlayer(drawable: videoView) else {
            activeVideoView?.removeFromSuperview()
            activeVideoView = nil
            onError?("MobileVLCKit runtime is unavailable.")
            return
        }
        hasStartedPlayback = false
        hasReportedVideoSize = false
        lastTimePublish = -1
        currentTime = 0
        duration = 0
        isBuffering = true
        vlc.onStateChanged = { [weak self] state, errMsg in
            guard let self else { return }
            switch state {
            case .opening:
                if !self.hasStartedPlayback {
                    self.isBuffering = true
                }
            case .buffering:
                // Only show the spinner before initial playback starts; VLCKit 3.x fires
                // transient buffering notifications during smooth playback.
                if !self.hasStartedPlayback {
                    self.isBuffering = true
                }
            case .playing:
                self.hasStartedPlayback = true
                self.isBuffering = false
                self.isPlaying = true
                if !self.hasReportedVideoSize {
                    let sz = vlc.videoSize
                    if sz.width > 0 && sz.height > 0 {
                        self.hasReportedVideoSize = true
                        self.onMetadataUpdate?(Int(sz.width.rounded()), Int(sz.height.rounded()), self.duration)
                    }
                }
            case .paused:
                self.isBuffering = false
                self.isPlaying = false
            case .stopped:
                self.isBuffering = false
                self.isPlaying = false
            case .ended:
                self.isBuffering = false
                self.isPlaying = false
                self.onEnded?()
            case .error:
                self.isBuffering = false
                self.isPlaying = false
                self.onError?(errMsg ?? "MobileVLCKit could not play this video.")
            }
        }
        vlc.onTimeChanged = { [weak self] cur, dur in
            guard let self else { return }
            if cur > 0 || cur != self.lastTimePublish {
                self.hasStartedPlayback = true
                if self.isBuffering { self.isBuffering = false }
                if !self.isPlaying { self.isPlaying = true }
            }
            if dur > 0 && abs(dur - self.duration) >= 0.5 {
                self.duration = dur
            }
            if self.lastTimePublish < 0 || abs(cur - self.lastTimePublish) >= 0.25 {
                self.lastTimePublish = cur
                self.currentTime = cur
            }
            if !self.hasReportedVideoSize {
                let sz = vlc.videoSize
                if sz.width > 0 && sz.height > 0 {
                    self.hasReportedVideoSize = true
                    self.onMetadataUpdate?(Int(sz.width.rounded()), Int(sz.height.rounded()), self.duration)
                }
            }
        }
        player = vlc
        vlc.loadURL(url)
        vlc.play()
        isPlaying = true
    }

    func togglePlayPause() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        guard let player else { return }
        let target = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
        player.seek(toSeconds: target)
        currentTime = target
    }

    func seek(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func replay() {
        guard let player else { return }
        player.setPositionFraction(0)
        player.play()
        currentTime = 0
        isPlaying = true
    }

    func stop() {
        pendingURL = nil
        player?.stop()
        player = nil
        activeVideoView?.removeFromSuperview()
        activeVideoView = nil
        hasStartedPlayback = false
        hasReportedVideoSize = false
        lastTimePublish = -1
        isPlaying = false
        isBuffering = false
        currentTime = 0
        duration = 0
    }
}

private struct VLCVideoSurfaceView: UIViewRepresentable {
    let controller: VLCVideoController

    final class Coordinator {
        let controller: VLCVideoController
        init(controller: VLCVideoController) {
            self.controller = controller
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        controller.attach(drawable: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.controller.detach(drawable: uiView)
    }
}

private struct NativeAVPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.entersFullScreenWhenPlaybackBegins = false
        controller.view.backgroundColor = .black
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}
#endif
