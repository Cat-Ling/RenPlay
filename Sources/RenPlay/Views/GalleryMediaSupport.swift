// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import AVFoundation
import ImageIO
import RenPlayCore
import SwiftUI
import UIKit

struct AssetItem: Identifiable, Hashable, Sendable {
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

struct DecodedImageMeta: Sendable {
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

final class CachedVideoThumb: NSObject, @unchecked Sendable {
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

final class VideoThumbnailCache: @unchecked Sendable {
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

func formatMediaDuration(_ seconds: Double) -> String {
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

final class RPAArchiveCache: @unchecked Sendable {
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

extension RPAArchive {
    func readEntryOrNil(_ path: String) -> Data? {
        try? readEntry(path)
    }
}

final class CachedThumbnail: NSObject, @unchecked Sendable {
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

final class ThumbnailCache: @unchecked Sendable {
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

struct AssetInfoSheet: View {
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

struct ActivityShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Native UIPageViewController Pager + ZoomablePhotoScrollView
#endif
