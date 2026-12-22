// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import AVFoundation
import AVKit
import ImageIO
import Photos
import RenPlayCore
import SwiftUI
import UIKit

private struct AssetItem: Identifiable, Hashable, Sendable {
    enum Source: Hashable, Sendable {
        case loose(URL)
        case rpa(archiveURL: URL, entryPath: String)
        case smb(entry: SMBIndexEntry, source: SMBGameSource, password: String)

        var sourceLabel: String {
            switch self {
            case .loose:
                return "Local File"
            case .rpa(let archiveURL, _):
                return "RPA Archive (\(archiveURL.lastPathComponent))"
            case .smb:
                return "SMB Share"
            }
        }
    }

    enum Kind: String, Sendable {
        case image = "Images"
        case video = "Videos"
        case audio = "Audio"
    }

    static let nativelyPlayableVideoExts: Set<String> = ["mp4", "m4v", "mov"]

    let id: String
    let relativePath: String
    let displayName: String
    let folderCategory: String
    let kind: Kind
    let source: Source
    let assetClass: GalleryAssetClass
    let estimatedByteCount: UInt64?
    let searchEntry: GallerySearchEntry

    var fileExtensionUpper: String {
        let ext = URL(fileURLWithPath: relativePath).pathExtension
        return ext.isEmpty ? "FILE" : ext.uppercased()
    }

    var isNativelyPlayableVideo: Bool {
        guard kind == .video else { return false }
        let ext = URL(fileURLWithPath: relativePath).pathExtension.lowercased()
        return Self.nativelyPlayableVideoExts.contains(ext)
    }

    static func == (lhs: AssetItem, rhs: AssetItem) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    init(
        id: String,
        relativePath: String,
        kind: Kind,
        source: Source,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        estimatedByteCount: UInt64? = nil
    ) {
        self.id = id
        self.relativePath = relativePath
        self.displayName = URL(fileURLWithPath: relativePath).lastPathComponent
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count > 1 {
            self.folderCategory = String(parts[0])
        } else {
            self.folderCategory = "Root"
        }
        self.kind = kind
        self.source = source
        self.estimatedByteCount = estimatedByteCount
        self.searchEntry = GallerySearchEntry(relativePath: relativePath)
        if kind == .image {
            self.assetClass = GalleryAssetClassifier.classify(
                relativePath: relativePath,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight
            )
        } else {
            self.assetClass = .artwork
        }
    }

    func loadData() -> Data? {
        switch source {
        case .loose(let url):
            return try? Data(contentsOf: url)
        case .rpa(let archiveURL, let entryPath):
            return RPAArchiveCache.shared.archive(for: archiveURL)?.readEntryOrNil(entryPath)
        case .smb(let entry, let remoteSource, let password):
            return try? SMBClient.readManifestEntry(entry, source: remoteSource, password: password)
        }
    }

    func materializeToLocalURL(
        tempDir: URL,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) throws -> (url: URL, isTemporary: Bool) {
        switch source {
        case .loose(let url):
            return (url, false)
        case .rpa(let archiveURL, let entryPath):
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let dest = tempDir.appendingPathComponent("\(UUID().uuidString)-\(displayName)")
            guard let archive = RPAArchiveCache.shared.archive(for: archiveURL) else {
                throw NSError(domain: "RenPlayGallery", code: -1, userInfo: [NSLocalizedDescriptionKey: "Could not open archive \(archiveURL.lastPathComponent)."])
            }
            progress?(0.3, "Extracting \(displayName)...")
            let data = try archive.readEntry(entryPath)
            try data.write(to: dest, options: .atomic)
            progress?(1.0, "Ready")
            return (dest, true)
        case .smb(let entry, let remoteSource, let password):
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let dest = tempDir.appendingPathComponent("\(UUID().uuidString)-\(displayName)")
            try SMBClient.downloadManifestEntryToFile(
                entry,
                source: remoteSource,
                password: password,
                to: dest,
                progress: progress
            )
            return (dest, true)
        }
    }
}

private struct DecodedImageMeta: Sendable {
    let pixelWidth: Int
    let pixelHeight: Int
    let byteCount: Int
    let durationSeconds: Double?

    init(pixelWidth: Int, pixelHeight: Int, byteCount: Int, durationSeconds: Double? = nil) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.byteCount = byteCount
        self.durationSeconds = durationSeconds
    }

    var isExtremeAspectOrTiny: Bool {
        GalleryAssetClassifier.isExtremeAspectOrTiny(width: pixelWidth, height: pixelHeight)
    }

    var aspectRatioLabel: String {
        guard pixelWidth > 0, pixelHeight > 0 else { return "—" }
        let ratio = Double(pixelWidth) / Double(pixelHeight)
        return String(format: "%.2f:1", ratio)
    }
}

private final class CachedVideoThumb: NSObject, @unchecked Sendable {
    let image: UIImage?
    let durationSeconds: Double
    let pixelWidth: Int
    let pixelHeight: Int

    init(image: UIImage?, durationSeconds: Double, pixelWidth: Int, pixelHeight: Int) {
        self.image = image
        self.durationSeconds = durationSeconds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

private final class VideoThumbnailCache: @unchecked Sendable {
    static let shared = VideoThumbnailCache()
    private let cache = NSCache<NSString, CachedVideoThumb>()

    private init() {
        cache.countLimit = 120
        cache.totalCostLimit = 24 * 1024 * 1024
    }

    func entry(forKey key: String) -> CachedVideoThumb? {
        cache.object(forKey: key as NSString)
    }

    func setEntry(_ entry: CachedVideoThumb, forKey key: String) {
        let cost: Int
        if let cg = entry.image?.cgImage {
            cost = cg.bytesPerRow * cg.height
        } else {
            cost = 1024
        }
        cache.setObject(entry, forKey: key as NSString, cost: max(1, cost))
    }

    static func generate(for url: URL) async -> CachedVideoThumb? {
        let asset = AVURLAsset(url: url)
        let durationSeconds = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
        let validDuration = (durationSeconds.isFinite && durationSeconds > 0) ? durationSeconds : 0

        var pixelW = 0
        var pixelH = 0
        if let tracks = try? await asset.loadTracks(withMediaType: .video), let first = tracks.first {
            if let natural = try? await first.load(.naturalSize),
               let transform = try? await first.load(.preferredTransform) {
                let transformed = natural.applying(transform)
                pixelW = Int(abs(transformed.width).rounded())
                pixelH = Int(abs(transformed.height).rounded())
            }
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        let targetSec = validDuration > 1.0 ? min(1.0, validDuration * 0.15) : 0.0
        let time = CMTime(seconds: targetSec, preferredTimescale: 600)
        let image: UIImage?
        if let cgResult = try? await generator.image(at: time) {
            image = UIImage(cgImage: cgResult.image)
        } else {
            image = nil
        }

        return CachedVideoThumb(
            image: image,
            durationSeconds: validDuration,
            pixelWidth: pixelW,
            pixelHeight: pixelH
        )
    }
}

private func formatMediaDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "0:00" }
    let total = max(0, Int(seconds.rounded()))
    let hrs = total / 3600
    let mins = (total % 3600) / 60
    let secs = total % 60
    if hrs > 0 {
        return String(format: "%d:%02d:%02d", hrs, mins, secs)
    }
    return String(format: "%d:%02d", mins, secs)
}

private final class RPAArchiveCache: @unchecked Sendable {
    static let shared = RPAArchiveCache()
    private let cache = NSCache<NSString, RPAArchive>()

    private init() {
        cache.countLimit = 16
    }

    func archive(for url: URL) -> RPAArchive? {
        let key = cacheKey(for: url) as NSString
        if let hit = cache.object(forKey: key) {
            return hit
        }
        guard let parsed = try? RPAArchive(fileURL: url) else {
            return nil
        }
        cache.setObject(parsed, forKey: key)
        return parsed
    }

    private func cacheKey(for url: URL) -> String {
        let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = vals?.fileSize ?? -1
        let mtime = Int64(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)
        return "\(url.standardizedFileURL.path)|\(size)|\(mtime)"
    }
}

private extension RPAArchive {
    func readEntryOrNil(_ path: String) -> Data? {
        try? readEntry(path)
    }
}

private final class CachedThumbnail: NSObject, @unchecked Sendable {
    let image: UIImage
    let pixelWidth: Int
    let pixelHeight: Int

    init(image: UIImage, pixelWidth: Int, pixelHeight: Int) {
        self.image = image
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    var isExtremeAspectOrTiny: Bool {
        GalleryAssetClassifier.isExtremeAspectOrTiny(width: pixelWidth, height: pixelHeight)
    }
}

private final class ThumbnailCache: @unchecked Sendable {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSString, CachedThumbnail>()

    private init() {
        cache.countLimit = 450
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func entry(forKey key: String) -> CachedThumbnail? {
        cache.object(forKey: key as NSString)
    }

    func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)?.image
    }

    func setEntry(_ entry: CachedThumbnail, forKey key: String) {
        let cost: Int
        if let cg = entry.image.cgImage {
            cost = cg.bytesPerRow * cg.height
        } else {
            cost = Int(entry.image.size.width * entry.image.size.height * 4)
        }
        cache.setObject(entry, forKey: key as NSString, cost: max(1, cost))
    }

    static func probePixelDimensions(at url: URL) -> (width: Int, height: Int)? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options as CFDictionary) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        return (w, h)
    }

    static func downsampleThumbnail(data: Data, maxPixelSize: Int = 360) -> CachedThumbnail? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            guard let img = UIImage(data: data) else { return nil }
            return CachedThumbnail(
                image: img,
                pixelWidth: Int(img.size.width * img.scale),
                pixelHeight: Int(img.size.height * img.scale)
            )
        }

        var pixelW = 0
        var pixelH = 0
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions as CFDictionary) as? [CFString: Any] {
            pixelW = props[kCGImagePropertyPixelWidth] as? Int ?? 0
            pixelH = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            let uiImg = UIImage(cgImage: cgImage)
            return CachedThumbnail(
                image: uiImg,
                pixelWidth: pixelW > 0 ? pixelW : cgImage.width,
                pixelHeight: pixelH > 0 ? pixelH : cgImage.height
            )
        }
        guard let img = UIImage(data: data) else { return nil }
        return CachedThumbnail(
            image: img,
            pixelWidth: pixelW > 0 ? pixelW : Int(img.size.width * img.scale),
            pixelHeight: pixelH > 0 ? pixelH : Int(img.size.height * img.scale)
        )
    }
}

struct AssetGalleryView: View {
    let gameDir: URL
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

    @State private var discoveredDimensions: [String: (width: Int, height: Int)] = [:]
    @State private var lightboxSession: LightboxSession?
    @State private var videoSession: VideoPlayerSession?
    @State private var isRefreshingIndex = false

    @State private var playingAudioID: String?
    @State private var isAudioPlaying = false
    @State private var audioPlayer: AVAudioPlayer?
    @State private var audioCurrentTime: TimeInterval = 0
    @State private var audioDuration: TimeInterval = 0
    @State private var isScrubbingAudio = false
    @State private var audioErrorMessage: String?

    private var allKindAssets: [AssetItem] {
        assets.filter { $0.kind == filterKind }
    }

    private func effectiveClass(for item: AssetItem) -> GalleryAssetClass {
        if item.assetClass == .uiElement {
            return .uiElement
        }
        if let dims = discoveredDimensions[item.id] {
            return GalleryAssetClassifier.classify(
                relativePath: item.relativePath,
                pixelWidth: dims.width,
                pixelHeight: dims.height
            )
        }
        return item.assetClass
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
            FullscreenGalleryViewer(items: session.items, initialID: session.initialID)
                .presentationBackground(.clear)
        }
        .fullScreenCover(item: $videoSession) { session in
            FullscreenVideoPlayerView(items: session.items, initialID: session.initialID)
        }
        .task {
            await scanAssets(forceRefresh: false)
        }
        .task(id: playingAudioID) {
            guard playingAudioID != nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let player = audioPlayer else { break }
                if !isScrubbingAudio {
                    audioCurrentTime = player.currentTime
                }
                audioDuration = player.duration
                if !player.isPlaying && isAudioPlaying && player.currentTime >= max(0, player.duration - 0.15) {
                    isAudioPlaying = false
                }
            }
        }
        .onDisappear {
            stopAudio()
            let pendingDims = discoveredDimensions
            let targetDir = gameDir
            if !pendingDims.isEmpty {
                let byPath = Dictionary(
                    assets.compactMap { item -> (String, (width: Int, height: Int))? in
                        guard let dims = pendingDims[item.id] else { return nil }
                        return (item.relativePath.lowercased(), dims)
                    },
                    uniquingKeysWith: { _, latest in latest }
                )
                if !byPath.isEmpty {
                    Task.detached(priority: .utility) {
                        GalleryIndexCache.updateDimensions(byPath, for: targetDir)
                    }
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
        ScrollView {
            LazyVGrid(columns: gridColumns, spacing: 2) {
                ForEach(filtered) { item in
                    Button {
                        lightboxSession = LightboxSession(id: item.id, items: filtered, initialID: item.id)
                    } label: {
                        AssetThumbView(
                            item: item,
                            aspectFit: aspectFitGrid,
                            showFilename: showFilenames,
                            onDimensionsDecoded: { width, height in
                                if discoveredDimensions[item.id] == nil {
                                    discoveredDimensions[item.id] = (width, height)
                                }
                            }
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
        .refreshable {
            await scanAssets(forceRefresh: true)
        }
        .background(Color(.systemBackground))
    }

    private var videoGrid: some View {
        ScrollView {
            LazyVGrid(columns: videoGridColumns, spacing: 8) {
                ForEach(filtered) { item in
                    Button {
                        stopAudio()
                        videoSession = VideoPlayerSession(id: item.id, items: filtered, initialID: item.id)
                    } label: {
                        VideoThumbView(item: item)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .refreshable {
            await scanAssets(forceRefresh: true)
        }
        .background(Color(.systemBackground))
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
        .refreshable {
            await scanAssets(forceRefresh: true)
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
                        get: { audioCurrentTime },
                        set: { audioCurrentTime = $0 }
                    ),
                    in: 0...max(audioDuration, 0.1)
                ) { editing in
                    isScrubbingAudio = editing
                    if !editing {
                        audioPlayer?.currentTime = audioCurrentTime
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
        guard let data = item.loadData() else {
            audioErrorMessage = "Could not load '\(item.displayName)'. Check that the file or SMB share is accessible."
            return
        }
        do {
            let player = try AVAudioPlayer(data: data)
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try? AVAudioSession.sharedInstance().setActive(true)
            audioPlayer?.stop()
            audioPlayer = player
            audioDuration = player.duration
            audioCurrentTime = 0
            player.play()
            playingAudioID = item.id
            isAudioPlaying = true
        } catch {
            audioErrorMessage = "Cannot play '\(item.displayName)': \(error.localizedDescription)"
        }
    }

    private func togglePlayPauseCurrent() {
        guard let player = audioPlayer else { return }
        if player.isPlaying {
            player.pause()
            isAudioPlaying = false
        } else {
            player.play()
            isAudioPlaying = true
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
            let videoExts: Set<String> = ["mp4", "m4v", "mov", "webm", "ogv", "mkv", "avi"]
            let audioExts: Set<String> = ["mp3", "ogg", "wav", "m4a", "aac"]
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

private struct VideoThumbView: View {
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

private struct FullscreenVideoPlayerView: View {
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

private struct AssetThumbView: View {
    private enum LoadState {
        case loading
        case loaded(CachedThumbnail)
        case failed
    }

    let item: AssetItem
    let aspectFit: Bool
    let showFilename: Bool
    let onDimensionsDecoded: (Int, Int) -> Void

    @State private var loadState: LoadState = .loading

    var body: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(1.0, contentMode: .fit)
            .overlay {
                switch loadState {
                case .loaded(let entry):
                    let shouldFit = aspectFit || entry.isExtremeAspectOrTiny || item.assetClass == .uiElement
                    if shouldFit {
                        Image(uiImage: entry.image)
                            .resizable()
                            .scaledToFit()
                            .padding(entry.isExtremeAspectOrTiny ? 6 : 2)
                    } else {
                        Image(uiImage: entry.image)
                            .resizable()
                            .scaledToFill()
                    }
                case .failed:
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                case .loading:
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                if showFilename {
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.68)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 24)
                    .overlay(alignment: .bottomLeading) {
                        Text(item.displayName)
                            .font(.caption2)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.bottom, 3)
                    }
                }
            }
            .contentShape(.rect)
            .task(id: item.id) {
                if let cached = ThumbnailCache.shared.entry(forKey: item.id) {
                    loadState = .loaded(cached)
                    if cached.pixelWidth > 0 && cached.pixelHeight > 0 {
                        onDimensionsDecoded(cached.pixelWidth, cached.pixelHeight)
                    }
                    return
                }
                loadState = .loading
                let src = item
                let loaded = await Task.detached(priority: .utility) { () -> CachedThumbnail? in
                    guard let data = src.loadData() else { return nil }
                    return ThumbnailCache.downsampleThumbnail(data: data, maxPixelSize: 360)
                }.value
                guard !Task.isCancelled else { return }
                if let loaded {
                    ThumbnailCache.shared.setEntry(loaded, forKey: src.id)
                    loadState = .loaded(loaded)
                    if loaded.pixelWidth > 0 && loaded.pixelHeight > 0 {
                        onDimensionsDecoded(loaded.pixelWidth, loaded.pixelHeight)
                    }
                } else {
                    loadState = .failed
                }
            }
    }
}

// MARK: - Apple Photos-Style Fullscreen Viewer

private struct FullscreenGalleryViewer: View {
    let items: [AssetItem]

    @State private var currentIndex: Int
    @State private var showChrome = true
    @State private var showCheckerboard = false
    @State private var showInfoSheet = false
    @State private var decodedMeta: [String: DecodedImageMeta] = [:]
    @State private var dismissDragOffset: CGSize = .zero
    @State private var dismissProgress: CGFloat = 0
    @State private var isDismissing = false
    @State private var saveToastMessage: String?
    @State private var shareActivityURL: URL?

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

    private var backdropOpacity: Double {
        max(0, 1.0 - Double(dismissProgress) * 1.15)
    }

    private var dragScale: CGFloat {
        max(0.84, 1.0 - dismissProgress * 0.16)
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(backdropOpacity)
                .ignoresSafeArea()

            if !items.isEmpty {
                PhotosPageViewController(
                    items: items,
                    currentIndex: $currentIndex,
                    showCheckerboard: showCheckerboard,
                    onSingleTap: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showChrome.toggle()
                        }
                    },
                    onImageDecoded: { id, meta in
                        decodedMeta[id] = meta
                    },
                    onDismissDragChanged: { translation, progress in
                        guard !isDismissing else { return }
                        dismissDragOffset = translation
                        dismissProgress = progress
                    },
                    onDismissDragEnded: { shouldDismiss, direction in
                        if shouldDismiss {
                            guard !isDismissing else { return }
                            isDismissing = true
                            withAnimation(.easeOut(duration: 0.16)) {
                                dismissDragOffset = CGSize(width: dismissDragOffset.width, height: direction * 380)
                                dismissProgress = 1.0
                            }
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(160))
                                var transaction = Transaction()
                                transaction.disablesAnimations = true
                                withTransaction(transaction) {
                                    dismiss()
                                }
                            }
                        } else {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                dismissDragOffset = .zero
                                dismissProgress = 0
                            }
                        }
                    }
                )
                .ignoresSafeArea()
                .scaleEffect(dragScale)
                .offset(dismissDragOffset)
            }

            if showChrome && dismissProgress < 0.05 {
                chromeOverlay
                    .transition(.opacity)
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
                        .padding(.bottom, 130)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(!showChrome)
        .sheet(isPresented: $showInfoSheet) {
            if let item = currentItem {
                AssetInfoSheet(item: item, meta: decodedMeta[item.id])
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
    }

    private var chromeOverlay: some View {
        VStack(spacing: 0) {
            // Top Photos-style bar
            HStack(spacing: 12) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .contentShape(.circle)
                }
                .accessibilityLabel("Close viewer")

                VStack(spacing: 1) {
                    if let item = currentItem {
                        Text(item.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("\(currentIndex + 1) of \(items.count) • \(item.folderCategory)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity)

                Button {
                    showCheckerboard.toggle()
                } label: {
                    Image(systemName: showCheckerboard ? "checkerboard.rectangle" : "square.dashed")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(showCheckerboard ? Color.accentColor : .white)
                        .frame(width: 36, height: 36)
                        .contentShape(.circle)
                }
                .accessibilityLabel("Toggle transparency backdrop")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
            .environment(\.colorScheme, .dark)

            Spacer()

            // Bottom Photos-style filmstrip scrubber + action bar
            VStack(spacing: 0) {
                if items.count > 1 {
                    PhotoFilmstripScrubber(
                        items: items,
                        currentIndex: $currentIndex
                    )
                    .padding(.vertical, 8)
                }

                Divider()
                    .overlay(Color.white.opacity(0.15))

                HStack {
                    Button {
                        exportCurrentForShare()
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 20))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Share image")

                    Spacer()

                    Button {
                        showInfoSheet = true
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 20))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Image info")

                    Spacer()

                    Button {
                        saveCurrentToPhotos()
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 20))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Save to Photos")
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 28)
                .padding(.top, 4)
                .padding(.bottom, 6)
            }
            .background(.ultraThinMaterial)
            .environment(\.colorScheme, .dark)
        }
    }

    private func exportCurrentForShare() {
        guard let item = currentItem else { return }
        Task.detached(priority: .userInitiated) {
            guard let data = item.loadData() else {
                await MainActor.run {
                    showToast("Unable to export image")
                }
                return
            }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("renplay-gallery-share", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let url = dir.appendingPathComponent(item.displayName)
                try data.write(to: url, options: .atomic)
                await MainActor.run {
                    shareActivityURL = url
                }
            } catch {
                await MainActor.run {
                    showToast("Unable to export image")
                }
            }
        }
    }

    private func saveCurrentToPhotos() {
        guard let item = currentItem else { return }
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                showToast("Photos access denied")
                return
            }
            let data = await Task.detached(priority: .userInitiated) {
                item.loadData()
            }.value
            guard let data else {
                showToast("Unable to load image")
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let req = PHAssetCreationRequest.forAsset()
                    req.addResource(with: .photo, data: data, options: nil)
                }
                showToast("Saved to Photos")
            } catch {
                showToast("Could not save image")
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

// MARK: - Bottom Thumbnail Filmstrip Scrubber

private struct PhotoFilmstripScrubber: View {
    let items: [AssetItem]
    @Binding var currentIndex: Int

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 2) {
                    ForEach(items.indices, id: \.self) { idx in
                        let item = items[idx]
                        let isSelected = idx == currentIndex
                        FilmstripThumbCell(item: item, isSelected: isSelected)
                            .id(idx)
                            .padding(.horizontal, isSelected ? 6 : 0)
                            .onTapGesture {
                                currentIndex = idx
                            }
                    }
                }
                .padding(.horizontal, 16)
            }
            .frame(height: 44)
            .onAppear {
                proxy.scrollTo(currentIndex, anchor: .center)
            }
            .onChange(of: currentIndex) { _, newIdx in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(newIdx, anchor: .center)
                }
            }
        }
    }
}

private struct FilmstripThumbCell: View {
    let item: AssetItem
    let isSelected: Bool

    @State private var thumb: UIImage?

    var body: some View {
        Color(.secondarySystemFill)
            .frame(width: isSelected ? 42 : 28, height: 42)
            .overlay {
                if let thumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            .clipShape(.rect(cornerRadius: 4))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(.white, lineWidth: 1.5)
                }
            }
            .animation(.easeOut(duration: 0.16), value: isSelected)
            .task(id: item.id) {
                if let cached = ThumbnailCache.shared.image(forKey: item.id) {
                    thumb = cached
                    return
                }
                let src = item
                let loaded = await Task.detached(priority: .utility) { () -> CachedThumbnail? in
                    guard let data = src.loadData() else { return nil }
                    return ThumbnailCache.downsampleThumbnail(data: data, maxPixelSize: 160)
                }.value
                guard !Task.isCancelled else { return }
                if let loaded {
                    ThumbnailCache.shared.setEntry(loaded, forKey: src.id)
                    thumb = loaded.image
                }
            }
    }
}

// MARK: - Info Sheet & Share Sheet

private struct AssetInfoSheet: View {
    let item: AssetItem
    let meta: DecodedImageMeta?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Asset") {
                    LabeledContent("Filename", value: item.displayName)
                    LabeledContent("Path", value: item.relativePath)
                    LabeledContent("Folder", value: item.folderCategory)
                    LabeledContent("Source", value: item.source.sourceLabel)
                    LabeledContent("Category", value: item.assetClass == .artwork ? "Artwork" : "UI / Icon")
                }

                if let meta {
                    Section(item.kind == .video ? "Video Details" : "Image Details") {
                        if let duration = meta.durationSeconds, duration > 0 {
                            LabeledContent("Duration", value: formatMediaDuration(duration))
                        }
                        if meta.pixelWidth > 0 && meta.pixelHeight > 0 {
                            LabeledContent("Resolution", value: "\(meta.pixelWidth) × \(meta.pixelHeight) px")
                            LabeledContent("Aspect Ratio", value: meta.aspectRatioLabel)
                        }
                        LabeledContent(
                            "File Size",
                            value: ByteCountFormatter.string(fromByteCount: Int64(meta.byteCount), countStyle: .file)
                        )
                    }
                }
            }
            .navigationTitle("Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Native UIPageViewController Pager + ZoomablePhotoScrollView

private struct PhotosPageViewController: UIViewControllerRepresentable {
    let items: [AssetItem]
    @Binding var currentIndex: Int
    let showCheckerboard: Bool
    let onSingleTap: () -> Void
    let onImageDecoded: (String, DecodedImageMeta) -> Void
    let onDismissDragChanged: (CGSize, CGFloat) -> Void
    let onDismissDragEnded: (Bool, CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 20]
        )
        pager.view.backgroundColor = .clear
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        context.coordinator.pageViewController = pager

        let dismissPan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDismissPan(_:))
        )
        dismissPan.delegate = context.coordinator
        dismissPan.maximumNumberOfTouches = 1
        pager.view.addGestureRecognizer(dismissPan)
        context.coordinator.dismissPan = dismissPan

        if let pagerScrollView = pager.view.subviews.compactMap({ $0 as? UIScrollView }).first {
            pagerScrollView.panGestureRecognizer.require(toFail: dismissPan)
        }

        let initial = context.coordinator.makePage(at: currentIndex)
        pager.setViewControllers([initial], direction: .forward, animated: false)
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        context.coordinator.parent = self

        if let currentVC = pager.viewControllers?.first as? PhotoPageViewController {
            currentVC.setCheckerboardVisible(showCheckerboard)
            if !context.coordinator.isTransitioning &&
                currentVC.pageIndex != currentIndex &&
                currentIndex >= 0 &&
                currentIndex < items.count {
                let direction: UIPageViewController.NavigationDirection = currentIndex > currentVC.pageIndex ? .forward : .reverse
                let animated = abs(currentIndex - currentVC.pageIndex) == 1
                let targetVC = context.coordinator.makePage(at: currentIndex)
                pager.setViewControllers([targetVC], direction: direction, animated: animated)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
        var parent: PhotosPageViewController
        weak var pageViewController: UIPageViewController?
        fileprivate var dismissPan: UIPanGestureRecognizer?
        var isTransitioning = false

        init(parent: PhotosPageViewController) {
            self.parent = parent
        }

        func makePage(at index: Int) -> PhotoPageViewController {
            let clamped = min(max(0, index), parent.items.count - 1)
            let item = parent.items[clamped]
            return PhotoPageViewController(
                pageIndex: clamped,
                item: item,
                showCheckerboard: parent.showCheckerboard,
                onSingleTap: { [weak self] in
                    self?.parent.onSingleTap()
                },
                onImageDecoded: { [weak self] id, meta in
                    self?.parent.onImageDecoded(id, meta)
                }
            )
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let vc = viewController as? PhotoPageViewController, vc.pageIndex > 0 else {
                return nil
            }
            return makePage(at: vc.pageIndex - 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let vc = viewController as? PhotoPageViewController, vc.pageIndex + 1 < parent.items.count else {
                return nil
            }
            return makePage(at: vc.pageIndex + 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            willTransitionTo pendingViewControllers: [UIViewController]
        ) {
            isTransitioning = true
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            isTransitioning = false
            guard completed,
                  let currentVC = pageViewController.viewControllers?.first as? PhotoPageViewController else {
                return
            }
            if parent.currentIndex != currentVC.pageIndex {
                parent.currentIndex = currentVC.pageIndex
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === dismissPan,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer else {
                return true
            }
            if isTransitioning {
                return false
            }
            let isAtMinZoom = (pageViewController?.viewControllers?.first as? PhotoPageViewController)?.isAtMinimumZoom ?? true
            guard isAtMinZoom else {
                return false
            }
            let vel = pan.velocity(in: pan.view?.window)
            return abs(vel.y) > abs(vel.x) * 1.15
        }

        @objc func handleDismissPan(_ gesture: UIPanGestureRecognizer) {
            let coordSpace = gesture.view?.window
            let translation = gesture.translation(in: coordSpace)
            let velocity = gesture.velocity(in: coordSpace)

            switch gesture.state {
            case .changed:
                let progress = min(1.0, abs(translation.y) / 240.0)
                parent.onDismissDragChanged(CGSize(width: translation.x * 0.35, height: translation.y), progress)
            case .ended:
                let sameDirectionFlick = (velocity.y * translation.y >= 0) && abs(velocity.y) > 550
                let fastFlickFromStart = abs(translation.y) < 30 && abs(velocity.y) > 650
                let farEnoughWithoutReverseFlick = abs(translation.y) > 90 && !(velocity.y * translation.y < 0 && abs(velocity.y) > 350)
                let shouldDismiss = sameDirectionFlick || fastFlickFromStart || farEnoughWithoutReverseFlick
                let direction: CGFloat = translation.y != 0 ? (translation.y > 0 ? 1 : -1) : (velocity.y >= 0 ? 1 : -1)
                parent.onDismissDragEnded(shouldDismiss, direction)
            case .cancelled, .failed:
                parent.onDismissDragEnded(false, 1)
            default:
                break
            }
        }
    }
}

@MainActor
private final class PhotoPageViewController: UIViewController {
    let pageIndex: Int
    private let item: AssetItem
    private let scrollView = ZoomablePhotoScrollView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let errorLabel = UILabel()
    private var loadTask: Task<Void, Never>?

    private let onImageDecoded: (String, DecodedImageMeta) -> Void

    var isAtMinimumZoom: Bool {
        scrollView.isAtMinimumZoom
    }

    init(
        pageIndex: Int,
        item: AssetItem,
        showCheckerboard: Bool,
        onSingleTap: @escaping () -> Void,
        onImageDecoded: @escaping (String, DecodedImageMeta) -> Void
    ) {
        self.pageIndex = pageIndex
        self.item = item
        self.onImageDecoded = onImageDecoded
        super.init(nibName: nil, bundle: nil)

        scrollView.setCheckerboardVisible(showCheckerboard)
        scrollView.onSingleTap = onSingleTap
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        loadTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        errorLabel.text = "Unable to Load Image"
        errorLabel.textColor = UIColor.white.withAlphaComponent(0.75)
        errorLabel.font = .preferredFont(forTextStyle: .subheadline)
        errorLabel.isHidden = true
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorLabel)
        NSLayoutConstraint.activate([
            errorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        // Show cached thumbnail immediately so there is no blank flash while full-res decodes.
        if let cached = ThumbnailCache.shared.image(forKey: item.id) {
            scrollView.setImage(cached, preserveZoom: false)
        } else {
            spinner.startAnimating()
        }

        let targetItem = item
        loadTask = Task { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) { () -> (UIImage, DecodedImageMeta)? in
                guard let data = targetItem.loadData(), let image = UIImage(data: data) else {
                    return nil
                }
                let meta = DecodedImageMeta(
                    pixelWidth: Int((image.size.width * image.scale).rounded()),
                    pixelHeight: Int((image.size.height * image.scale).rounded()),
                    byteCount: data.count
                )
                return (image, meta)
            }.value

            guard !Task.isCancelled, let self else { return }
            self.spinner.stopAnimating()
            if let (image, meta) = decoded {
                self.errorLabel.isHidden = true
                self.scrollView.setImage(image, preserveZoom: true)
                self.onImageDecoded(targetItem.id, meta)
            } else if self.scrollView.currentImage == nil {
                self.errorLabel.isHidden = false
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        scrollView.resetZoom()
    }

    func setCheckerboardVisible(_ visible: Bool) {
        scrollView.setCheckerboardVisible(visible)
    }
}

@MainActor
private final class ZoomablePhotoScrollView: UIScrollView, UIScrollViewDelegate {
    var onSingleTap: (() -> Void)?

    private let imageView = UIImageView()
    private var lastLaidOutBounds: CGSize = .zero
    private var checkerboardVisible = false

    var isAtMinimumZoom: Bool {
        zoomScale <= minimumZoomScale + 0.02
    }

    private static let checkerboardColor: UIColor = {
        let tileSize: CGFloat = 16
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: tileSize * 2, height: tileSize * 2))
        let tile = renderer.image { ctx in
            UIColor(white: 0.22, alpha: 1.0).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: tileSize * 2, height: tileSize * 2))
            UIColor(white: 0.32, alpha: 1.0).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: tileSize, height: tileSize))
            ctx.fill(CGRect(x: tileSize, y: tileSize, width: tileSize, height: tileSize))
        }
        return UIColor(patternImage: tile)
    }()

    var currentImage: UIImage? {
        imageView.image
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        backgroundColor = .clear
        delegate = self
        minimumZoomScale = 1.0
        maximumZoomScale = 5.0
        bouncesZoom = true
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast

        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)
    }

    func setImage(_ image: UIImage, preserveZoom: Bool) {
        let wasZoomed = preserveZoom && zoomScale > minimumZoomScale + 0.01
        imageView.image = image
        if !wasZoomed {
            lastLaidOutBounds = .zero
            setNeedsLayout()
            layoutIfNeeded()
        }
    }

    func setCheckerboardVisible(_ visible: Bool) {
        checkerboardVisible = visible
        imageView.backgroundColor = visible ? Self.checkerboardColor : .clear
    }

    func resetZoom() {
        if zoomScale != minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: false)
        }
        centerImageView()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if lastLaidOutBounds != bounds.size {
            configureLayoutForCurrentBounds()
        } else {
            centerImageView()
        }
    }

    private func configureLayoutForCurrentBounds() {
        guard let img = imageView.image, img.size.width > 0, img.size.height > 0 else { return }
        let viewSize = bounds.size
        guard viewSize.width > 0, viewSize.height > 0 else { return }

        lastLaidOutBounds = viewSize
        zoomScale = 1.0

        let fitScale = min(viewSize.width / img.size.width, viewSize.height / img.size.height)
        let fittedW = min(viewSize.width, max(1, floor(img.size.width * fitScale)))
        let fittedH = min(viewSize.height, max(1, floor(img.size.height * fitScale)))

        let nativeW = img.size.width * img.scale
        let nativeH = img.size.height * img.scale
        let nativeBoost = max(nativeW / fittedW, nativeH / fittedH)
        minimumZoomScale = 1.0
        maximumZoomScale = min(12.0, max(4.0, nativeBoost * 2.0))

        imageView.transform = .identity
        imageView.frame = CGRect(x: 0, y: 0, width: fittedW, height: fittedH)
        contentSize = CGSize(width: fittedW, height: fittedH)
        centerImageView()
    }

    private func centerImageView() {
        let boundsSize = bounds.size
        let contentW = contentSize.width
        let contentH = contentSize.height
        let offsetX = max(0, (boundsSize.width - contentW) * 0.5)
        let offsetY = max(0, (boundsSize.height - contentH) * 0.5)
        imageView.center = CGPoint(x: contentW * 0.5 + offsetX, y: contentH * 0.5 + offsetY)
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImageView()
    }

    // MARK: - Gestures

    @objc private func handleSingleTap() {
        onSingleTap?()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale + 0.05 {
            setZoomScale(minimumZoomScale, animated: true)
            return
        }

        // Apple Photos double-tap behavior: zoom to fill screen or 2.5x on the tapped point.
        let fillScale: CGFloat
        if imageView.bounds.width > 0, imageView.bounds.height > 0 {
            fillScale = max(bounds.width / imageView.bounds.width, bounds.height / imageView.bounds.height)
        } else {
            fillScale = 2.5
        }
        let targetScale = min(maximumZoomScale, max(2.5, fillScale))
        let point = gesture.location(in: imageView)
        let w = bounds.width / targetScale
        let h = bounds.height / targetScale
        let zoomRect = CGRect(x: point.x - w * 0.5, y: point.y - h * 0.5, width: w, height: h)
        zoom(to: zoomRect, animated: true)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer {
            guard !isAtMinimumZoom else { return false }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}
#endif
