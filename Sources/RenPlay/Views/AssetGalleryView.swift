// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import AVFoundation
import RenPlayCore
import SwiftUI
import UIKit

struct AssetGalleryView: View {
    let gameDir: URL
    var gameID: UUID? = nil
    var screenshotsDir: URL? = nil
    var remoteSource: SMBGameSource? = nil
    var remotePassword: String = ""

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var assets: [AssetItem] = []
    @State private var filterKind: AssetItem.Kind = .image
    @State private var selectedFolder = "All"
    @State private var searchText = ""
    @State private var hideUIAssets = true
    @State private var aspectFitGrid = false
    @State private var showFilenames = false
    @State private var isLoading = true
    private struct LightboxSession: Identifiable {
        let id: String
        let items: [AssetItem]
        let initialID: String
    }

    private struct VideoPlayerSession: Identifiable {
        let id: String
        let items: [AssetItem]
        let initialID: String
    }

    @State private var pendingDimensions = PendingDimensionStore()
    @State private var smbReader: SMBPooledReader?
    @State private var smbOfflineMessage: String?
    @State private var thumbReloadToken = 0
    @State private var lightboxSession: LightboxSession?
    @State private var videoSession: VideoPlayerSession?
    @State private var isRefreshingIndex = false

    @State private var playingAudioID: String?
    @State private var isAudioPlaying = false
    @State private var audioPlayer: AVAudioPlayer?
    @State private var vlcAudioPlayer: RenPlayVLCPlayer?
    @State private var audioStreamSessionID = UUID()
    @State private var audioTempFile: URL?
    @State private var audioCurrentTime: TimeInterval = 0
    @State private var audioDuration: TimeInterval = 0
    @State private var isScrubbingAudio = false
    @State private var audioErrorMessage: String?

    private var allKindAssets: [AssetItem] {
        assets.filter { $0.kind == filterKind }
    }

    private func effectiveClass(for item: AssetItem) -> GalleryAssetClass {
        item.assetClass
    }

    private var hiddenUICount: Int {
        guard filterKind == .image else { return 0 }
        return allKindAssets.reduce(0) { $0 + (effectiveClass(for: $1) == .uiElement ? 1 : 0) }
    }

    private var visibleKindAssets: [AssetItem] {
        guard filterKind == .image && hideUIAssets else { return allKindAssets }
        return allKindAssets.filter { effectiveClass(for: $0) == .artwork }
    }

    private var folderCounts: [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for item in visibleKindAssets {
            counts[item.folderCategory, default: 0] += 1
        }
        return counts
            .map { (name: $0.key, count: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var filtered: [AssetItem] {
        let byFolder = selectedFolder == "All"
            ? visibleKindAssets
            : visibleKindAssets.filter { $0.folderCategory == selectedFolder }
        return GalleryAssetSearch.filterAndRank(
            items: byFolder,
            query: searchText,
            entry: \.searchEntry
        )
    }

    private var hiddenUISearchMatchCount: Int {
        guard filterKind == .image && hideUIAssets && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return 0
        }
        let uiOnly = allKindAssets.filter { effectiveClass(for: $0) == .uiElement }
        return GalleryAssetSearch.filterAndRank(
            items: uiOnly,
            query: searchText,
            entry: \.searchEntry
        ).count
    }

    private var videoGridColumns: [GridItem] {
        if horizontalSizeClass == .regular {
            return [GridItem(.adaptive(minimum: 180), spacing: 8)]
        }
        return Array(repeating: GridItem(.flexible(), spacing: 8), count: 2)
    }

    private var currentAudioTrack: AssetItem? {
        guard let playingAudioID else { return nil }
        return assets.first { $0.id == playingAudioID && $0.kind == .audio }
    }

    private var gridColumns: [GridItem] {
        if horizontalSizeClass == .regular {
            return [GridItem(.adaptive(minimum: 132), spacing: 2)]
        }
        return Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let offlineMsg = smbOfflineMessage {
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.xmark")
                        .foregroundStyle(.orange)
                    Text(offlineMsg)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer()
                    Button("Retry") {
                        smbReader?.resetOfflineState()
                        smbOfflineMessage = nil
                        thumbReloadToken += 1
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.14))
                .overlay(alignment: .bottom) { Divider() }
            }

            if !isLoading && folderCounts.count > 1 {
                folderChipBar
            }

            Group {
                if isLoading {
                    ProgressView("Scanning game assets...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filtered.isEmpty {
                    emptyStateView
                } else if filterKind == .image {
                    imageGrid
                } else if filterKind == .video {
                    videoGrid
                } else {
                    audioList
                }
            }
        }
        .navigationTitle("Gallery")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search name, subfolder, or folder")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Kind", selection: $filterKind) {
                    Text("Images").tag(AssetItem.Kind.image)
                    Text("Videos").tag(AssetItem.Kind.video)
                    Text("Audio").tag(AssetItem.Kind.audio)
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
            }

            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if filterKind == .image {
                        Toggle(isOn: $hideUIAssets) {
                            Label(
                                hiddenUICount > 0
                                    ? "Hide UI & Icons (\(hiddenUICount))"
                                    : "Hide UI & Icons",
                                systemImage: "sparkles.rectangle.stack"
                            )
                        }

                        Divider()

                        Picker("Grid Aspect", selection: $aspectFitGrid) {
                            Label("Square Grid", systemImage: "square.grid.3x3").tag(false)
                            Label("Aspect Fit Grid", systemImage: "rectangle.arrowtriangle.2.inward").tag(true)
                        }

                        Toggle(isOn: $showFilenames) {
                            Label("Show Filenames", systemImage: "textformat")
                        }

                        Divider()
                    }

                    Button {
                        Task { await scanAssets(forceRefresh: true) }
                    } label: {
                        Label(
                            isRefreshingIndex ? "Refreshing Index..." : "Rescan Assets",
                            systemImage: "arrow.clockwise"
                        )
                    }
                    .disabled(isLoading || isRefreshingIndex)
                } label: {
                    Image(
                        systemName: filterKind == .image && hideUIAssets && hiddenUICount > 0
                            ? "line.3.horizontal.decrease.circle.fill"
                            : "line.3.horizontal.decrease.circle"
                    )
                }
                .accessibilityLabel("Gallery display options")
            }
        }
        .onChange(of: filterKind) {
            selectedFolder = "All"
        }
        .onChange(of: hideUIAssets) {
            if selectedFolder != "All" && !folderCounts.contains(where: { $0.name == selectedFolder }) {
                selectedFolder = "All"
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let track = currentAudioTrack {
                audioMiniPlayerBar(track: track)
            }
        }
        .fullScreenCover(item: $lightboxSession) { session in
            FullscreenGalleryViewer(items: session.items, initialID: session.initialID, gameID: gameID, smbReader: smbReader)
                .presentationBackground(.clear)
        }
        .fullScreenCover(item: $videoSession) { session in
            FullscreenVideoPlayerView(items: session.items, initialID: session.initialID, smbReader: smbReader)
        }
        .task {
            if let remoteSource, smbReader == nil {
                smbReader = SMBPooledReader(source: remoteSource, password: remotePassword)
            }
            await scanAssets(forceRefresh: false)
        }
        .task(id: playingAudioID) {
            guard playingAudioID != nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                if let player = audioPlayer {
                    if !isScrubbingAudio {
                        audioCurrentTime = player.currentTime
                    }
                    audioDuration = player.duration
                    if !player.isPlaying && isAudioPlaying && player.currentTime >= max(0, player.duration - 0.15) {
                        isAudioPlaying = false
                    }
                } else if let vlc = vlcAudioPlayer {
                    if !isScrubbingAudio {
                        audioCurrentTime = vlc.currentTimeSeconds
                    }
                    if vlc.durationSeconds > 0 {
                        audioDuration = vlc.durationSeconds
                    }
                } else {
                    break
                }
            }
        }
        .onDisappear {
            stopAudio()
            LocalMediaStreamServer.shared.releaseSession(audioStreamSessionID)
            smbReader?.close()
            let byPath = pendingDimensions.drainByPath(for: assets)
            let targetDir = gameDir
            if !byPath.isEmpty {
                Task.detached(priority: .utility) {
                    GalleryIndexCache.updateDimensions(byPath, for: targetDir)
                }
            }
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if filterKind == .image && hideUIAssets && hiddenUISearchMatchCount > 0 {
            ContentUnavailableView {
                Label("Matches Hidden in UI Assets", systemImage: "eye.slash")
            } description: {
                Text("\(hiddenUISearchMatchCount) match\(hiddenUISearchMatchCount == 1 ? "" : "es") for \"\(searchText)\" are inside UI or icon folders.")
            } actions: {
                Button("Show UI & Icons") {
                    hideUIAssets = false
                }
                .buttonStyle(.borderedProminent)
            }
        } else if filterKind == .image && hideUIAssets && hiddenUICount > 0 && searchText.isEmpty {
            ContentUnavailableView {
                Label("Only UI Assets Found", systemImage: "photo.stack")
            } description: {
                Text("\(hiddenUICount) interface icons or UI strips are hidden by the artwork filter.")
            } actions: {
                Button("Show All Assets") {
                    hideUIAssets = false
                }
                .buttonStyle(.borderedProminent)
            }
        } else if remoteSource != nil && assets.isEmpty && searchText.isEmpty {
            ContentUnavailableView(
                "No Assets Available",
                systemImage: "externaldrive.badge.xmark",
                description: Text("Check that the SMB share is reachable, or run Sync Scripts to refresh the index.")
            )
        } else {
            let icon: String = switch filterKind {
            case .image: "photo"
            case .video: "film"
            case .audio: "waveform"
            }
            ContentUnavailableView(
                "No \(filterKind.rawValue)",
                systemImage: icon
            )
        }
    }

    private var folderChipBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                folderChip(title: "All (\(visibleKindAssets.count))", isSelected: selectedFolder == "All") {
                    selectedFolder = "All"
                }
                ForEach(folderCounts, id: \.name) { entry in
                    folderChip(title: "\(entry.name) (\(entry.count))", isSelected: selectedFolder == entry.name) {
                        selectedFolder = entry.name
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(Color(.systemBackground))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private func folderChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(isSelected ? Color.accentColor : Color(.secondarySystemFill))
                .clipShape(.capsule)
        }
        .buttonStyle(.plain)
    }

    private var imageGrid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear
                        .frame(height: 0)
                        .id("gallery-top")
                    LazyVGrid(columns: gridColumns, spacing: 2) {
                        ForEach(filtered) { item in
                            Button {
                                lightboxSession = LightboxSession(id: item.id, items: filtered, initialID: item.id)
                            } label: {
                                AssetThumbView(
                                    item: item,
                                    aspectFit: aspectFitGrid,
                                    showFilename: showFilenames,
                                    gameID: gameID,
                                    smbReader: smbReader,
                                    reloadToken: thumbReloadToken,
                                    onDimensionsDecoded: { width, height in
                                        pendingDimensions.record(id: item.id, width: width, height: height)
                                    },
                                    onSMBError: { msg in
                                        if smbOfflineMessage == nil {
                                            smbOfflineMessage = msg
                                        }
                                    }
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .id("grid-image-\(selectedFolder)-\(hideUIAssets)")
            .onChange(of: searchText) {
                proxy.scrollTo("gallery-top", anchor: .top)
            }
            .refreshable {
                await scanAssets(forceRefresh: true)
            }
            .background(Color(.systemBackground))
        }
    }

    private var videoGrid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear
                        .frame(height: 0)
                        .id("gallery-top")
                    LazyVGrid(columns: videoGridColumns, spacing: 8) {
                        ForEach(filtered) { item in
                            Button {
                                stopAudio()
                                videoSession = VideoPlayerSession(id: item.id, items: filtered, initialID: item.id)
                            } label: {
                                VideoThumbView(item: item, gameID: gameID)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
            .id("grid-video-\(selectedFolder)")
            .onChange(of: searchText) {
                proxy.scrollTo("gallery-top", anchor: .top)
            }
            .refreshable {
                await scanAssets(forceRefresh: true)
            }
            .background(Color(.systemBackground))
        }
    }

    private var audioList: some View {
        VStack(spacing: 0) {
            if let audioErrorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(audioErrorMessage)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        self.audioErrorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.14))
                .overlay(alignment: .bottom) { Divider() }
            }
            ScrollViewReader { proxy in
                List(filtered) { item in
                    let isCurrent = playingAudioID == item.id
                    Button {
                        toggleAudio(item)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: (isCurrent && isAudioPlaying) ? "pause.circle.fill" : "play.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.displayName)
                                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(item.relativePath)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
                .id("list-audio-\(selectedFolder)")
                .onChange(of: searchText) {
                    if let firstID = filtered.first?.id {
                        proxy.scrollTo(firstID, anchor: .top)
                    }
                }
                .refreshable {
                    await scanAssets(forceRefresh: true)
                }
            }
        }
    }

    private func audioMiniPlayerBar(track: AssetItem) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.displayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text("\(formatAudioTime(audioCurrentTime)) / \(formatAudioTime(audioDuration))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Previous", systemImage: "backward.fill") {
                    stepAudioTrack(delta: -1)
                }
                .labelStyle(.iconOnly)
                .font(.body)

                Button(isAudioPlaying ? "Pause" : "Play", systemImage: isAudioPlaying ? "pause.fill" : "play.fill") {
                    togglePlayPauseCurrent()
                }
                .labelStyle(.iconOnly)
                .font(.title3)
                .frame(width: 34, height: 34)

                Button("Next", systemImage: "forward.fill") {
                    stepAudioTrack(delta: 1)
                }
                .labelStyle(.iconOnly)
                .font(.body)

                Button("Close", systemImage: "xmark.circle.fill") {
                    stopAudio()
                }
                .labelStyle(.iconOnly)
                .foregroundStyle(.secondary)
                .font(.title3)
            }

            if audioDuration > 0 {
                Slider(
                    value: Binding(
                        get: { min(audioCurrentTime, audioDuration) },
                        set: { audioCurrentTime = $0 }
                    ),
                    in: 0...max(audioDuration, 0.1)
                ) { editing in
                    isScrubbingAudio = editing
                    if !editing {
                        if let player = audioPlayer {
                            player.currentTime = audioCurrentTime
                        } else if let vlc = vlcAudioPlayer {
                            vlc.seek(toSeconds: audioCurrentTime)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private func formatAudioTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }

    private func toggleAudio(_ item: AssetItem) {
        if playingAudioID == item.id {
            togglePlayPauseCurrent()
            return
        }
        playTrack(item)
    }

    private func playTrack(_ item: AssetItem) {
        audioErrorMessage = nil
        stopAudio()
        let reader = smbReader

        if item.isNativelyPlayableAudio {
            Task {
                let data = await Task.detached(priority: .userInitiated) {
                    item.loadData(smbReader: reader)
                }.value
                guard let data else {
                    audioErrorMessage = reader?.currentOfflineMessage
                        ?? "Could not load '\(item.displayName)'. Check that the file or SMB share is accessible."
                    return
                }
                do {
                    let player = try AVAudioPlayer(data: data)
                    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                    try? AVAudioSession.sharedInstance().setActive(true)
                    audioPlayer = player
                    audioDuration = player.duration
                    audioCurrentTime = 0
                    player.play()
                    playingAudioID = item.id
                    isAudioPlaying = true
                } catch {
                    if RenPlayVLCPlayer.isAvailable() {
                        await playTrackWithVLC(item)
                    } else {
                        audioErrorMessage = "Cannot play '\(item.displayName)': \(error.localizedDescription)"
                    }
                }
            }
            return
        }

        if RenPlayVLCPlayer.isAvailable() {
            Task {
                await playTrackWithVLC(item)
            }
        } else {
            audioErrorMessage = "Cannot play .\(item.fileExtensionLower) audio because MobileVLCKit is not bundled."
        }
    }

    private func playTrackWithVLC(_ item: AssetItem) async {
        let reader = smbReader
        let sessionID = audioStreamSessionID
        LocalMediaStreamServer.shared.releaseSession(sessionID)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("renplay-gallery-audio", isDirectory: true)
        do {
            let playbackURL: URL
            if let stream = await Task.detached(priority: .userInitiated, operation: {
                LocalMediaStreamServer.shared.streamURL(for: item, sessionID: sessionID)
            }).value {
                playbackURL = stream.url
            } else {
                let result = try await Task.detached(priority: .userInitiated) {
                    try item.materializeToLocalURL(tempDir: tempDir, smbReader: reader)
                }.value
                if result.isTemporary {
                    audioTempFile = result.url
                }
                playbackURL = result.url
            }
            guard let vlc = RenPlayVLCPlayer(drawable: nil) else {
                audioErrorMessage = "MobileVLCKit runtime is unavailable."
                return
            }
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try? AVAudioSession.sharedInstance().setActive(true)
            vlc.onStateChanged = { state, errMsg in
                switch state {
                case .playing:
                    isAudioPlaying = true
                    if vlc.durationSeconds > 0 { audioDuration = vlc.durationSeconds }
                case .paused:
                    isAudioPlaying = false
                case .ended:
                    isAudioPlaying = false
                case .error:
                    isAudioPlaying = false
                    audioErrorMessage = errMsg ?? "Cannot play '\(item.displayName)'."
                default:
                    break
                }
            }
            vlc.onTimeChanged = { cur, dur in
                if !isScrubbingAudio {
                    audioCurrentTime = cur
                }
                if dur > 0 {
                    audioDuration = dur
                }
            }
            vlcAudioPlayer = vlc
            audioCurrentTime = 0
            audioDuration = 0
            playingAudioID = item.id
            isAudioPlaying = true
            vlc.loadURL(playbackURL)
            vlc.play()
        } catch {
            audioErrorMessage = reader?.currentOfflineMessage
                ?? "Could not load '\(item.displayName)': \(error.localizedDescription)"
        }
    }

    private func togglePlayPauseCurrent() {
        if let player = audioPlayer {
            if player.isPlaying {
                player.pause()
                isAudioPlaying = false
            } else {
                player.play()
                isAudioPlaying = true
            }
        } else if let vlc = vlcAudioPlayer {
            if vlc.isPlaying {
                vlc.pause()
                isAudioPlaying = false
            } else {
                vlc.play()
                isAudioPlaying = true
            }
        }
    }

    private func stepAudioTrack(delta: Int) {
        let audioItems = assets.filter { $0.kind == .audio }
        guard !audioItems.isEmpty,
              let idx = audioItems.firstIndex(where: { $0.id == playingAudioID }) else {
            return
        }
        let nextIndex = (idx + delta + audioItems.count) % audioItems.count
        playTrack(audioItems[nextIndex])
    }

    private func stopAudio() {
        audioPlayer?.stop()
        audioPlayer = nil
        vlcAudioPlayer?.stop()
        vlcAudioPlayer = nil
        LocalMediaStreamServer.shared.releaseSession(audioStreamSessionID)
        if let audioTempFile {
            try? FileManager.default.removeItem(at: audioTempFile)
            self.audioTempFile = nil
        }
        playingAudioID = nil
        isAudioPlaying = false
        audioCurrentTime = 0
        audioDuration = 0
    }

    private func scanAssets(forceRefresh: Bool = false) async {
        let refreshStart = forceRefresh ? ContinuousClock.now : nil
        let dir = gameDir
        let shotsDir = screenshotsDir
        let smbSource = remoteSource
        let smbPass = remotePassword

        let cachedCheck = await Task.detached(priority: .userInitiated) { () -> (fingerprint: GallerySourceFingerprint, cached: GalleryAssetIndex?, hydrated: [AssetItem]?) in
            let fp = GalleryIndexCache.computeFingerprint(gameDir: dir, screenshotsDir: shotsDir)
            guard let cached = GalleryIndexCache.load(for: dir) else {
                return (fp, nil, nil)
            }
            let hydrated = Self.hydrateItems(
                from: cached.records,
                gameDir: dir,
                screenshotsDir: shotsDir,
                smbSource: smbSource,
                smbPass: smbPass
            )
            return (fp, cached, hydrated)
        }.value

        if !forceRefresh,
           let cached = cachedCheck.cached,
           cached.fingerprint == cachedCheck.fingerprint,
           let hydrated = cachedCheck.hydrated {
            assets = hydrated
            isLoading = false
            return
        }

        // Stale-while-revalidate: show previous index immediately while rescanning in the background.
        if let hydrated = cachedCheck.hydrated, !hydrated.isEmpty, assets.isEmpty {
            assets = hydrated
            isLoading = false
            isRefreshingIndex = true
        } else if assets.isEmpty {
            isLoading = true
        } else {
            isRefreshingIndex = true
        }

        let targetFingerprint = cachedCheck.fingerprint
        let found = await Task.detached(priority: .userInitiated) { () -> [AssetItem] in
            let maxAssets = 100_000
            let maxProbedLooseImages = 800
            let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp"]
            let videoExts: Set<String> = ["mp4", "m4v", "mov", "webm", "ogv", "mkv", "avi", "flv", "wmv", "ts", "mpg", "mpeg"]
            let audioExts: Set<String> = ["mp3", "ogg", "opus", "flac", "wav", "m4a", "aac"]
            var collected: [AssetItem] = []
            var records: [GalleryIndexRecord] = []
            let fm = FileManager.default
            var probedLooseImages = 0

            func fileSize(at url: URL) -> UInt64? {
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey])
                return vals?.fileSize.map { UInt64(max(0, $0)) }
            }

            if let shotsDir,
               let shotURLs = try? fm.contentsOfDirectory(at: shotsDir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) {
                for url in shotURLs where imageExts.contains(url.pathExtension.lowercased()) {
                    let rel = "Screenshots/\(url.lastPathComponent)"
                    let size = fileSize(at: url)
                    collected.append(AssetItem(
                        id: "shot:\(url.path)",
                        relativePath: rel,
                        kind: .image,
                        source: .loose(url),
                        estimatedByteCount: size
                    ))
                    records.append(GalleryIndexRecord(
                        relativePath: rel,
                        kind: .image,
                        source: .screenshot,
                        byteCount: size,
                        assetClass: .artwork
                    ))
                }
            }

            let scanRoot = dir.appendingPathComponent("game")
            let targetDir = fm.fileExists(atPath: scanRoot.path) ? scanRoot : dir
            let basePrefix = targetDir.standardizedFileURL.path.hasSuffix("/")
                ? targetDir.standardizedFileURL.path
                : targetDir.standardizedFileURL.path + "/"

            var rpaURLs: [URL] = []
            var seenRelative = Set<String>()
            if let enumerator = fm.enumerator(at: targetDir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
                while let url = enumerator.nextObject() as? URL {
                    let ext = url.pathExtension.lowercased()
                    if ext == "rpa" {
                        rpaURLs.append(url)
                    } else if imageExts.contains(ext) {
                        let stdPath = url.standardizedFileURL.path
                        let rel = stdPath.hasPrefix(basePrefix) ? String(stdPath.dropFirst(basePrefix.count)) : url.lastPathComponent
                        if seenRelative.insert(rel.lowercased()).inserted {
                            let size = fileSize(at: url)
                            let dims: (width: Int, height: Int)?
                            if !GalleryAssetClassifier.isLikelyUIPath(rel) && probedLooseImages < maxProbedLooseImages {
                                probedLooseImages += 1
                                dims = ThumbnailCache.probePixelDimensions(at: url)
                            } else {
                                dims = nil
                            }
                            let item = AssetItem(
                                id: "file:\(url.path)",
                                relativePath: rel,
                                kind: .image,
                                source: .loose(url),
                                pixelWidth: dims?.width,
                                pixelHeight: dims?.height,
                                estimatedByteCount: size
                            )
                            collected.append(item)
                            records.append(GalleryIndexRecord(
                                relativePath: rel,
                                kind: .image,
                                source: .loose,
                                byteCount: size,
                                pixelWidth: dims?.width,
                                pixelHeight: dims?.height,
                                assetClass: item.assetClass
                            ))
                        }
                    } else if videoExts.contains(ext) {
                        let stdPath = url.standardizedFileURL.path
                        let rel = stdPath.hasPrefix(basePrefix) ? String(stdPath.dropFirst(basePrefix.count)) : url.lastPathComponent
                        if seenRelative.insert(rel.lowercased()).inserted {
                            let size = fileSize(at: url)
                            collected.append(AssetItem(
                                id: "file:\(url.path)",
                                relativePath: rel,
                                kind: .video,
                                source: .loose(url),
                                estimatedByteCount: size
                            ))
                            records.append(GalleryIndexRecord(
                                relativePath: rel,
                                kind: .video,
                                source: .loose,
                                byteCount: size,
                                assetClass: .artwork
                            ))
                        }
                    } else if audioExts.contains(ext) {
                        let stdPath = url.standardizedFileURL.path
                        let rel = stdPath.hasPrefix(basePrefix) ? String(stdPath.dropFirst(basePrefix.count)) : url.lastPathComponent
                        if seenRelative.insert(rel.lowercased()).inserted {
                            let size = fileSize(at: url)
                            collected.append(AssetItem(
                                id: "file:\(url.path)",
                                relativePath: rel,
                                kind: .audio,
                                source: .loose(url),
                                estimatedByteCount: size
                            ))
                            records.append(GalleryIndexRecord(
                                relativePath: rel,
                                kind: .audio,
                                source: .loose,
                                byteCount: size,
                                assetClass: .artwork
                            ))
                        }
                    }
                    if collected.count >= maxAssets { break }
                }
            }

            // Scan .rpa archives descending so patch archives shadow base archives.
            rpaURLs.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
            for url in rpaURLs where collected.count < maxAssets {
                if let archive = RPAArchiveCache.shared.archive(for: url) {
                    let archiveName = url.lastPathComponent
                    for entry in archive.listEntries() {
                        guard seenRelative.insert(entry.lowercased()).inserted else { continue }
                        let eExt = URL(fileURLWithPath: entry).pathExtension.lowercased()
                        let segBytes = archive.entries[entry]?.reduce(UInt64(0)) { acc, seg in
                            let (sum, ovf) = acc.addingReportingOverflow(seg.length)
                            return ovf ? UInt64.max : sum
                        }
                        if imageExts.contains(eExt) {
                            let item = AssetItem(
                                id: "rpa:\(archiveName):\(entry)",
                                relativePath: entry,
                                kind: .image,
                                source: .rpa(archiveURL: url, entryPath: entry),
                                estimatedByteCount: segBytes
                            )
                            collected.append(item)
                            records.append(GalleryIndexRecord(
                                relativePath: entry,
                                kind: .image,
                                source: .rpa,
                                archiveName: archiveName,
                                byteCount: segBytes,
                                assetClass: item.assetClass
                            ))
                        } else if videoExts.contains(eExt) {
                            collected.append(AssetItem(
                                id: "rpa:\(archiveName):\(entry)",
                                relativePath: entry,
                                kind: .video,
                                source: .rpa(archiveURL: url, entryPath: entry),
                                estimatedByteCount: segBytes
                            ))
                            records.append(GalleryIndexRecord(
                                relativePath: entry,
                                kind: .video,
                                source: .rpa,
                                archiveName: archiveName,
                                byteCount: segBytes,
                                assetClass: .artwork
                            ))
                        } else if audioExts.contains(eExt) {
                            collected.append(AssetItem(
                                id: "rpa:\(archiveName):\(entry)",
                                relativePath: entry,
                                kind: .audio,
                                source: .rpa(archiveURL: url, entryPath: entry),
                                estimatedByteCount: segBytes
                            ))
                            records.append(GalleryIndexRecord(
                                relativePath: entry,
                                kind: .audio,
                                source: .rpa,
                                archiveName: archiveName,
                                byteCount: segBytes,
                                assetClass: .artwork
                            ))
                        }
                        if collected.count >= maxAssets { break }
                    }
                }
            }

            let manifestURL = dir.appendingPathComponent(SMBIndexManifest.manifestFileName)
            if let smbSource,
               let manifestText = try? String(contentsOf: manifestURL, encoding: .utf8) {
                let manifest = SMBIndexManifest.parse(manifestText)
                for entry in manifest.entries {
                    if collected.count >= maxAssets { break }
                    let ext = URL(fileURLWithPath: entry.logicalPath).pathExtension.lowercased()
                    let size = entry.totalSize
                    if imageExts.contains(ext) {
                        let item = AssetItem(
                            id: "smb:\(entry.logicalPath)",
                            relativePath: entry.logicalPath,
                            kind: .image,
                            source: .smb(entry: entry, source: smbSource, password: smbPass),
                            estimatedByteCount: size
                        )
                        collected.append(item)
                        records.append(GalleryIndexRecord(
                            relativePath: entry.logicalPath,
                            kind: .image,
                            source: .smb,
                            byteCount: size,
                            assetClass: item.assetClass
                        ))
                    } else if videoExts.contains(ext) {
                        collected.append(AssetItem(
                            id: "smb:\(entry.logicalPath)",
                            relativePath: entry.logicalPath,
                            kind: .video,
                            source: .smb(entry: entry, source: smbSource, password: smbPass),
                            estimatedByteCount: size
                        ))
                        records.append(GalleryIndexRecord(
                            relativePath: entry.logicalPath,
                            kind: .video,
                            source: .smb,
                            byteCount: size,
                            assetClass: .artwork
                        ))
                    } else if audioExts.contains(ext) {
                        collected.append(AssetItem(
                            id: "smb:\(entry.logicalPath)",
                            relativePath: entry.logicalPath,
                            kind: .audio,
                            source: .smb(entry: entry, source: smbSource, password: smbPass),
                            estimatedByteCount: size
                        ))
                        records.append(GalleryIndexRecord(
                            relativePath: entry.logicalPath,
                            kind: .audio,
                            source: .smb,
                            byteCount: size,
                            assetClass: .artwork
                        ))
                    }
                }
            }

            let sortedCollected = collected.sorted {
                $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
            }
            let sortedRecords = records.sorted {
                $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
            }
            let index = GalleryAssetIndex(fingerprint: targetFingerprint, records: sortedRecords)
            GalleryIndexCache.save(index, for: dir)
            return sortedCollected
        }.value

        if let refreshStart {
            let elapsed = ContinuousClock.now - refreshStart
            if elapsed < .milliseconds(250) {
                try? await Task.sleep(for: .milliseconds(250) - elapsed)
            }
        }
        assets = found
        isLoading = false
        isRefreshingIndex = false
    }

    nonisolated private static func hydrateItems(
        from records: [GalleryIndexRecord],
        gameDir: URL,
        screenshotsDir: URL?,
        smbSource: SMBGameSource?,
        smbPass: String
    ) -> [AssetItem] {
        let fm = FileManager.default
        let scanRoot = gameDir.appendingPathComponent("game")
        let targetDir = fm.fileExists(atPath: scanRoot.path) ? scanRoot : gameDir

        var smbByPath: [String: SMBIndexEntry] = [:]
        if smbSource != nil {
            let manifestURL = gameDir.appendingPathComponent(SMBIndexManifest.manifestFileName)
            if let manifestText = try? String(contentsOf: manifestURL, encoding: .utf8) {
                let manifest = SMBIndexManifest.parse(manifestText)
                smbByPath.reserveCapacity(manifest.entries.count)
                for entry in manifest.entries {
                    smbByPath[entry.logicalPath] = entry
                }
            }
        }

        var items: [AssetItem] = []
        items.reserveCapacity(records.count)
        for rec in records {
            let kind: AssetItem.Kind
            switch rec.kind {
            case .image: kind = .image
            case .video: kind = .video
            case .audio: kind = .audio
            }

            switch rec.source {
            case .screenshot:
                guard let shotsDir = screenshotsDir else { continue }
                let filename = URL(fileURLWithPath: rec.relativePath).lastPathComponent
                let url = shotsDir.appendingPathComponent(filename)
                items.append(AssetItem(
                    id: "shot:\(url.path)",
                    relativePath: rec.relativePath,
                    kind: kind,
                    source: .loose(url),
                    pixelWidth: rec.pixelWidth,
                    pixelHeight: rec.pixelHeight,
                    estimatedByteCount: rec.byteCount
                ))
            case .loose:
                let url = targetDir.appendingPathComponent(rec.relativePath)
                items.append(AssetItem(
                    id: "file:\(url.path)",
                    relativePath: rec.relativePath,
                    kind: kind,
                    source: .loose(url),
                    pixelWidth: rec.pixelWidth,
                    pixelHeight: rec.pixelHeight,
                    estimatedByteCount: rec.byteCount
                ))
            case .rpa:
                guard let archiveName = rec.archiveName else { continue }
                let archiveURL = targetDir.appendingPathComponent(archiveName)
                items.append(AssetItem(
                    id: "rpa:\(archiveName):\(rec.relativePath)",
                    relativePath: rec.relativePath,
                    kind: kind,
                    source: .rpa(archiveURL: archiveURL, entryPath: rec.relativePath),
                    pixelWidth: rec.pixelWidth,
                    pixelHeight: rec.pixelHeight,
                    estimatedByteCount: rec.byteCount
                ))
            case .smb:
                guard let smbSource, let entry = smbByPath[rec.relativePath] else { continue }
                items.append(AssetItem(
                    id: "smb:\(rec.relativePath)",
                    relativePath: rec.relativePath,
                    kind: kind,
                    source: .smb(entry: entry, source: smbSource, password: smbPass),
                    pixelWidth: rec.pixelWidth,
                    pixelHeight: rec.pixelHeight,
                    estimatedByteCount: rec.byteCount
                ))
            }
        }
        return items
    }
}
#endif
