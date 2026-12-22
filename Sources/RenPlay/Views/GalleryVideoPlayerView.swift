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
                    Image(systemName: item.isNativelyPlayableVideo ? "film" : "film.stack")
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
            // Only probe loose native videos; never eagerly extract RPA or download SMB videos for grid thumbnails.
            guard item.isNativelyPlayableVideo, case .loose(let url) = item.source else { return }
            if let hit = VideoThumbnailCache.shared.entry(forKey: item.id) {
                cached = hit
                return
            }
            let generated = await VideoThumbnailCache.generate(for: url)
            guard !Task.isCancelled, let generated else { return }
            VideoThumbnailCache.shared.setEntry(generated, forKey: item.id)
            cached = generated
        }
    }
}

struct FullscreenVideoPlayerView: View {
    let items: [AssetItem]

    @State private var currentIndex: Int
    @State private var player: AVPlayer?
    @State private var localVideoURL: URL?
    @State private var tempFileToDelete: URL?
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

    @Environment(\.dismiss) private var dismiss

    init(items: [AssetItem], initialID: String) {
        self.items = items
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
                        if !item.isNativelyPlayableVideo || playbackError != nil {
                            externalPlayerFallback(for: item, reason: playbackError)
                        } else if isPreparing {
                            VStack(spacing: 12) {
                                ProgressView(value: prepProgress > 0 ? prepProgress : nil)
                                    .tint(.white)
                                    .frame(maxWidth: 240)
                                Text(prepStatus.isEmpty ? "Loading video..." : prepStatus)
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                            .padding(24)
                        } else if let player {
                            NativeAVPlayerView(player: player)
                                .ignoresSafeArea(edges: .bottom)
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
            teardownPlayer()
            cleanupTempFile()
            try? FileManager.default.removeItem(at: tempDir)
        }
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
                    Text("\(currentIndex + 1) of \(items.count) • \(item.fileExtensionUpper)")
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
                reason ?? "iOS cannot natively play .\(item.fileExtensionUpper.lowercased()) videos. You can export or open it in an external player such as VLC or Infuse."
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
        teardownPlayer()
        cleanupTempFile()
        playbackError = nil
        videoMeta = nil
        prepProgress = 0
        prepStatus = ""

        guard let item = currentItem else { return }
        if !item.isNativelyPlayableVideo {
            isPreparing = false
            return
        }

        isPreparing = true
        prepStatus = "Preparing \(item.displayName)..."
        let targetDir = tempDir
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try item.materializeToLocalURL(tempDir: targetDir) { frac, msg in
                    Task { @MainActor in
                        self.prepProgress = frac
                        self.prepStatus = msg
                    }
                }
            }.value
            guard !Task.isCancelled else {
                if result.isTemporary {
                    try? FileManager.default.removeItem(at: result.url)
                }
                return
            }

            localVideoURL = result.url
            if result.isTemporary {
                tempFileToDelete = result.url
            }

            let asset = AVURLAsset(url: result.url)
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
            let fileBytes = (try? result.url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                ?? Int(item.estimatedByteCount ?? 0)
            videoMeta = DecodedImageMeta(
                pixelWidth: pixelW,
                pixelHeight: pixelH,
                byteCount: fileBytes,
                durationSeconds: (dur.isFinite && dur > 0) ? dur : nil
            )

            let playerItem = AVPlayerItem(asset: asset)
            let avPlayer = AVPlayer(playerItem: playerItem)
            avPlayer.actionAtItemEnd = .none

            statusObservation = playerItem.observe(\.status, options: [.new]) { obsItem, _ in
                if obsItem.status == .failed {
                    let msg = obsItem.error?.localizedDescription ?? "iOS could not decode this video stream."
                    Task { @MainActor in
                        self.playbackError = "\(msg) Try opening it in an external player such as VLC or Infuse."
                    }
                }
            }

            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: playerItem,
                queue: .main
            ) { [weak avPlayer] _ in
                Task { @MainActor in
                    guard let avPlayer else { return }
                    if self.loopEnabled {
                        avPlayer.seek(to: .zero)
                        avPlayer.play()
                    }
                }
            }

            player = avPlayer
            isPreparing = false
            avPlayer.play()
        } catch {
            guard !Task.isCancelled else { return }
            isPreparing = false
            playbackError = error.localizedDescription
        }
    }

    private func teardownPlayer() {
        player?.pause()
        player = nil
        statusObservation?.invalidate()
        statusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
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
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try item.materializeToLocalURL(tempDir: targetDir) { frac, msg in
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
                        try item.materializeToLocalURL(tempDir: targetDir)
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
