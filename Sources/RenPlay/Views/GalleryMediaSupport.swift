// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import AVFoundation
import CRenPlayBridge
import CryptoKit
import ImageIO
import RenPlayCore
import SwiftUI
import UIKit

enum RenPlayVLCState: Int {
    case stopped = 0
    case opening = 1
    case buffering = 2
    case playing = 3
    case paused = 4
    case ended = 5
    case error = 6
}

@MainActor
final class RenPlayVLCPlayer {
    nonisolated(unsafe) private var handle: UnsafeMutableRawPointer?

    var onStateChanged: ((RenPlayVLCState, String?) -> Void)?
    var onTimeChanged: ((Double, Double) -> Void)?

    nonisolated static func isAvailable() -> Bool {
        renplay_vlc_is_available() != 0
    }

    init?(drawable: UIView?) {
        let rawDrawable = drawable.map { Unmanaged.passUnretained($0).toOpaque() }
        guard let h = renplay_vlc_create(rawDrawable) else {
            return nil
        }
        self.handle = h
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        renplay_vlc_set_callbacks(
            h,
            ctx,
            { context, rawState, errPtr in
                guard let context else { return }
                let me = Unmanaged<RenPlayVLCPlayer>.fromOpaque(context).takeUnretainedValue()
                let state = RenPlayVLCState(rawValue: Int(rawState)) ?? .stopped
                let errMsg = errPtr.map { String(cString: $0) }
                Task { @MainActor [weak me] in
                    me?.onStateChanged?(state, errMsg)
                }
            },
            { context, cur, dur in
                guard let context else { return }
                let me = Unmanaged<RenPlayVLCPlayer>.fromOpaque(context).takeUnretainedValue()
                Task { @MainActor [weak me] in
                    me?.onTimeChanged?(cur, dur)
                }
            }
        )
    }

    deinit {
        if let h = handle {
            renplay_vlc_set_callbacks(h, nil, nil, nil)
            renplay_vlc_destroy(h)
        }
    }

    var isPlaying: Bool {
        guard let h = handle else { return false }
        return renplay_vlc_is_playing(h) != 0
    }

    var currentTimeSeconds: Double {
        guard let h = handle else { return 0 }
        return renplay_vlc_current_time(h)
    }

    var durationSeconds: Double {
        guard let h = handle else { return 0 }
        return renplay_vlc_duration(h)
    }

    var videoSize: CGSize {
        guard let h = handle else { return .zero }
        var w: Int32 = 0
        var hgt: Int32 = 0
        renplay_vlc_video_size(h, &w, &hgt)
        return CGSize(width: Int(w), height: Int(hgt))
    }

    func loadFileURL(_ url: URL) {
        guard let h = handle else { return }
        url.path.withCString { cPath in
            renplay_vlc_load_file(h, cPath)
        }
    }

    func loadURL(_ url: URL) {
        guard let h = handle else { return }
        let str = url.isFileURL ? url.path : url.absoluteString
        str.withCString { cStr in
            if url.isFileURL {
                renplay_vlc_load_file(h, cStr)
            } else {
                renplay_vlc_load_url(h, cStr)
            }
        }
    }

    func setDrawable(_ drawable: UIView?) {
        guard let h = handle else { return }
        let rawDrawable = drawable.map { Unmanaged.passUnretained($0).toOpaque() }
        renplay_vlc_set_drawable(h, rawDrawable)
    }

    func play() {
        if let h = handle { renplay_vlc_play(h) }
    }

    func pause() {
        if let h = handle { renplay_vlc_pause(h) }
    }

    func stop() {
        onStateChanged = nil
        onTimeChanged = nil
        guard let h = handle else { return }
        handle = nil
        renplay_vlc_set_callbacks(h, nil, nil, nil)
        renplay_vlc_stop(h)
        renplay_vlc_destroy(h)
    }

    func seek(toSeconds seconds: Double) {
        if let h = handle { renplay_vlc_seek_seconds(h, seconds) }
    }

    func setPositionFraction(_ fraction: Float) {
        if let h = handle { renplay_vlc_set_position(h, fraction) }
    }

    static func generateThumbnail(
        for url: URL,
        maxPixelSize: Float = 420
    ) async -> CachedVideoThumb? {
        guard isAvailable() else { return nil }
        final class Box: @unchecked Sendable {
            let continuation: CheckedContinuation<CachedVideoThumb?, Never>
            init(_ continuation: CheckedContinuation<CachedVideoThumb?, Never>) {
                self.continuation = continuation
            }
        }
        return await withCheckedContinuation { continuation in
            let box = Box(continuation)
            let raw = Unmanaged.passRetained(box).toOpaque()
            let target = url.isFileURL ? url.path : url.absoluteString
            target.withCString { cPath in
                renplay_vlc_generate_thumbnail(cPath, maxPixelSize, raw) { context, bytes, len, duration, width, height in
                    guard let context else { return }
                    let held = Unmanaged<Box>.fromOpaque(context).takeRetainedValue()
                    var img: UIImage?
                    if let bytes, len > 0 {
                        let data = Data(bytes: bytes, count: len)
                        img = UIImage(data: data)
                    }
                    guard img != nil || duration > 0 else {
                        held.continuation.resume(returning: nil)
                        return
                    }
                    held.continuation.resume(
                        returning: CachedVideoThumb(
                            image: img,
                            durationSeconds: duration,
                            pixelWidth: Int(width),
                            pixelHeight: Int(height)
                        )
                    )
                }
            }
        }
    }
}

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
    static let nativelyPlayableAudioExts: Set<String> = ["mp3", "wav", "m4a", "aac"]

    let id: String
    let relativePath: String
    let displayName: String
    let folderCategory: String
    let kind: Kind
    let source: Source
    let assetClass: GalleryAssetClass
    let estimatedByteCount: UInt64?
    let searchEntry: GallerySearchEntry

    var fileExtensionLower: String {
        URL(fileURLWithPath: relativePath).pathExtension.lowercased()
    }

    var fileExtensionUpper: String {
        let ext = URL(fileURLWithPath: relativePath).pathExtension
        return ext.isEmpty ? "FILE" : ext.uppercased()
    }

    var isNativelyPlayableVideo: Bool {
        guard kind == .video else { return false }
        return Self.nativelyPlayableVideoExts.contains(fileExtensionLower)
    }

    var isNativelyPlayableAudio: Bool {
        guard kind == .audio else { return false }
        return Self.nativelyPlayableAudioExts.contains(fileExtensionLower)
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

    func loadData(smbReader: SMBPooledReader? = nil) -> Data? {
        switch source {
        case .loose(let url):
            return try? Data(contentsOf: url, options: .mappedIfSafe)
        case .rpa(let archiveURL, let entryPath):
            return RPAArchiveCache.shared.archive(for: archiveURL)?.readEntryOrNil(entryPath)
        case .smb(let entry, let remoteSource, let password):
            if let smbReader {
                return try? smbReader.readManifestEntry(entry)
            }
            return try? SMBClient.readManifestEntry(entry, source: remoteSource, password: password)
        }
    }

    func materializeToLocalURL(
        tempDir: URL,
        smbReader: SMBPooledReader? = nil,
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
            if let smbReader {
                try smbReader.downloadManifestEntry(entry, to: dest, progress: progress)
            } else {
                try SMBClient.downloadManifestEntryToFile(
                    entry,
                    source: remoteSource,
                    password: password,
                    to: dest,
                    progress: progress
                )
            }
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
    private var memoryObserver: NSObjectProtocol?

    private init() {
        cache.countLimit = 80
        cache.totalCostLimit = 12 * 1024 * 1024
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.cache.removeAllObjects()
        }
    }

    deinit {
        if let memoryObserver {
            NotificationCenter.default.removeObserver(memoryObserver)
        }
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

    func removeAll() {
        cache.removeAllObjects()
    }

    static func generate(for url: URL, isNative: Bool) async -> CachedVideoThumb? {
        if isNative {
            let native = await generateNative(for: url)
            if native?.image != nil || !RenPlayVLCPlayer.isAvailable() {
                return native
            }
            if let vlc = await RenPlayVLCPlayer.generateThumbnail(for: url, maxPixelSize: 420) {
                if vlc.durationSeconds <= 0, let dur = native?.durationSeconds, dur > 0 {
                    return CachedVideoThumb(
                        image: vlc.image,
                        durationSeconds: dur,
                        pixelWidth: vlc.pixelWidth,
                        pixelHeight: vlc.pixelHeight
                    )
                }
                return vlc
            }
            return native
        }
        return await RenPlayVLCPlayer.generateThumbnail(for: url, maxPixelSize: 420)
    }

    private static func generateNative(for url: URL) async -> CachedVideoThumb? {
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
        generator.maximumSize = CGSize(width: 420, height: 236)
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
    private var memoryObserver: NSObjectProtocol?

    private init() {
        cache.countLimit = 12
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.cache.removeAllObjects()
        }
    }

    deinit {
        if let memoryObserver {
            NotificationCenter.default.removeObserver(memoryObserver)
        }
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

    func removeAll() {
        cache.removeAllObjects()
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

final class PendingDimensionStore: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [String: (width: Int, height: Int)] = [:]

    func record(id: String, width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        lock.lock()
        if pending[id] == nil {
            pending[id] = (width, height)
        }
        lock.unlock()
    }

    func drainByPath(for assets: [AssetItem]) -> [String: (width: Int, height: Int)] {
        lock.lock()
        let copy = pending
        pending.removeAll()
        lock.unlock()
        guard !copy.isEmpty else { return [:] }
        var byPath: [String: (width: Int, height: Int)] = [:]
        for item in assets {
            if let dims = copy[item.id] {
                byPath[item.relativePath.lowercased()] = dims
            }
        }
        return byPath
    }
}

final class ThumbnailCache: @unchecked Sendable {
    static let shared = ThumbnailCache()
    private static let diskMagic: [UInt8] = [0x52, 0x50, 0x54, 0x31] // "RPT1"
    private static let maxDiskBytes: UInt64 = 120 * 1024 * 1024

    private let cache = NSCache<NSString, CachedThumbnail>()
    private let diskQueue = DispatchQueue(label: "com.renplay.thumbnails.diskcache", qos: .utility)
    private let diskDir: URL
    private let legacyDir: URL
    private let writeLock = NSLock()
    private var writeCount = 0
    private var memoryObserver: NSObjectProtocol?

    private init() {
        cache.countLimit = 160
        cache.totalCostLimit = 20 * 1024 * 1024

        let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let root = cachesBase.appendingPathComponent("RenPlay", isDirectory: true)
        var dir = root.appendingPathComponent("Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var vals = URLResourceValues()
        vals.isExcludedFromBackup = true
        try? dir.setResourceValues(vals)
        self.diskDir = dir
        self.legacyDir = root.appendingPathComponent("GalleryThumbs", isDirectory: true)

        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.cache.removeAllObjects()
        }
    }

    deinit {
        if let memoryObserver {
            NotificationCenter.default.removeObserver(memoryObserver)
        }
    }

    func entry(forKey key: String) -> CachedThumbnail? {
        cache.object(forKey: key as NSString)
    }

    func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)?.image
    }

    func setEntry(_ entry: CachedThumbnail, forKey key: String, gameID: UUID? = nil, persistToDisk: Bool = true) {
        let cost: Int
        if let cg = entry.image.cgImage {
            cost = cg.bytesPerRow * cg.height
        } else {
            cost = Int(entry.image.size.width * entry.image.size.height * 4)
        }
        cache.setObject(entry, forKey: key as NSString, cost: max(1, cost))
        if persistToDisk {
            diskQueue.async { [weak self] in
                self?.writeDiskEntry(entry, forKey: key, gameID: gameID)
            }
        }
    }

    func loadFromDisk(forKey key: String, gameID: UUID? = nil) -> CachedThumbnail? {
        let url = diskFileURL(forKey: key, gameID: gameID)
        guard let raw = try? Data(contentsOf: url, options: .mappedIfSafe),
              raw.count > 12,
              raw[0] == Self.diskMagic[0],
              raw[1] == Self.diskMagic[1],
              raw[2] == Self.diskMagic[2],
              raw[3] == Self.diskMagic[3] else {
            return nil
        }
        let w = raw.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let h = raw.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let imgData = raw.subdata(in: 12..<raw.count)
        guard let image = UIImage(data: imgData) else { return nil }

        // Refresh mtime occasionally for LRU eviction without spamming disk metadata writes.
        if let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
           Date().timeIntervalSince(mtime) > 3600 {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }

        let entry = CachedThumbnail(image: image, pixelWidth: Int(w), pixelHeight: Int(h))
        setEntry(entry, forKey: key, gameID: gameID, persistToDisk: false)
        return entry
    }

    func purgeCache(forGameID id: UUID) {
        let gameFolder = diskDir.appendingPathComponent(id.uuidString, isDirectory: true)
        diskQueue.async {
            try? FileManager.default.removeItem(at: gameFolder)
        }
        cache.removeAllObjects()
    }

    func purgeOrphanedCaches(keepingGameIDs validIDs: Set<UUID>) {
        diskQueue.async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            // Remove legacy flat cache folder if present.
            if fm.fileExists(atPath: self.legacyDir.path) {
                try? fm.removeItem(at: self.legacyDir)
            }
            guard let children = try? fm.contentsOfDirectory(
                at: self.diskDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }
            for child in children {
                let name = child.lastPathComponent
                if let uuid = UUID(uuidString: name), !validIDs.contains(uuid) {
                    try? fm.removeItem(at: child)
                }
            }
        }
    }

    func clearAllCaches() {
        cache.removeAllObjects()
        VideoThumbnailCache.shared.removeAll()
        RPAArchiveCache.shared.removeAll()
        let fm = FileManager.default
        try? fm.removeItem(at: diskDir)
        try? fm.removeItem(at: legacyDir)
        var recreated = diskDir
        try? fm.createDirectory(at: recreated, withIntermediateDirectories: true)
        var vals = URLResourceValues()
        vals.isExcludedFromBackup = true
        try? recreated.setResourceValues(vals)
    }

    func diskCacheBytes() -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        guard let enumerator = fm.enumerator(
            at: diskDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        for case let url as URL in enumerator {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true,
                  let sz = vals.fileSize else {
                continue
            }
            total += Int64(max(0, sz))
        }
        return total
    }

    private func diskFileURL(forKey key: String, gameID: UUID?) -> URL {
        let sub = gameID?.uuidString ?? "global"
        let folder = diskDir.appendingPathComponent(sub, isDirectory: true)
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent("\(hex).rthumb")
    }

    private func writeDiskEntry(_ entry: CachedThumbnail, forKey key: String, gameID: UUID?) {
        let encoded: Data?
        if let cg = entry.image.cgImage {
            let hasAlpha: Bool
            switch cg.alphaInfo {
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
                hasAlpha = true
            default:
                hasAlpha = false
            }
            encoded = hasAlpha ? entry.image.pngData() : entry.image.jpegData(compressionQuality: 0.78)
        } else {
            encoded = entry.image.jpegData(compressionQuality: 0.78)
        }
        guard let imgData = encoded, !imgData.isEmpty else { return }

        var payload = Data(capacity: 12 + imgData.count)
        payload.append(contentsOf: Self.diskMagic)
        var w = UInt32(max(0, entry.pixelWidth)).littleEndian
        var h = UInt32(max(0, entry.pixelHeight)).littleEndian
        withUnsafeBytes(of: &w) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &h) { payload.append(contentsOf: $0) }
        payload.append(imgData)

        let url = diskFileURL(forKey: key, gameID: gameID)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? payload.write(to: url, options: .atomic)

        writeLock.lock()
        writeCount += 1
        let shouldPrune = (writeCount % 100 == 0)
        writeLock.unlock()
        if shouldPrune {
            pruneDiskCacheIfNeeded()
        }
    }

    private func pruneDiskCacheIfNeeded() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = fm.enumerator(
            at: diskDir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var totalSize: UInt64 = 0
        var items: [(url: URL, size: UInt64, date: Date)] = []
        for case let url as URL in enumerator where url.pathExtension == "rthumb" {
            guard let vals = try? url.resourceValues(forKeys: Set(keys)),
                  vals.isRegularFile == true else {
                continue
            }
            let sz = UInt64(max(0, vals.fileSize ?? 0))
            let dt = vals.contentModificationDate ?? .distantPast
            totalSize += sz
            items.append((url, sz, dt))
        }
        guard totalSize > Self.maxDiskBytes else { return }
        let target = (Self.maxDiskBytes * 3) / 4
        items.sort { $0.date < $1.date }
        for item in items {
            if totalSize <= target { break }
            try? fm.removeItem(at: item.url)
            totalSize = totalSize > item.size ? (totalSize - item.size) : 0
        }
    }

    static func cacheKey(for item: AssetItem, maxPixelSize: Int) -> String {
        let sz = item.estimatedByteCount ?? 0
        return "\(item.id)|\(maxPixelSize)|\(sz)"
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

    static func downsampleThumbnail(
        from item: AssetItem,
        maxPixelSize: Int = 260,
        smbReader: SMBPooledReader? = nil
    ) throws -> CachedThumbnail? {
        return try autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            let source: CGImageSource?
            switch item.source {
            case .loose(let url):
                source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary)
            case .rpa(let archiveURL, let entryPath):
                guard let data = RPAArchiveCache.shared.archive(for: archiveURL)?.readEntryOrNil(entryPath) else {
                    return nil
                }
                source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary)
            case .smb(let entry, let remoteSource, let password):
                let data: Data
                if let smbReader {
                    data = try smbReader.readManifestEntry(entry)
                } else {
                    data = try SMBClient.readManifestEntry(entry, source: remoteSource, password: password)
                }
                source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary)
            }

            guard let source else { return nil }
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
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                return nil
            }
            return CachedThumbnail(
                image: UIImage(cgImage: cgImage),
                pixelWidth: pixelW > 0 ? pixelW : cgImage.width,
                pixelHeight: pixelH > 0 ? pixelH : cgImage.height
            )
        }
    }

    static func downsampleFullscreen(
        from item: AssetItem,
        maxPixelSize: Int = 2560,
        smbReader: SMBPooledReader? = nil
    ) -> (UIImage, DecodedImageMeta)? {
        return autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            let source: CGImageSource?
            let byteCount: Int
            switch item.source {
            case .loose(let url):
                source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary)
                byteCount = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int(item.estimatedByteCount ?? 0)
            case .rpa(let archiveURL, let entryPath):
                guard let data = RPAArchiveCache.shared.archive(for: archiveURL)?.readEntryOrNil(entryPath) else {
                    return nil
                }
                byteCount = data.count
                source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary)
            case .smb(let entry, let remoteSource, let password):
                let data: Data?
                if let smbReader {
                    data = try? smbReader.readManifestEntry(entry)
                } else {
                    data = try? SMBClient.readManifestEntry(entry, source: remoteSource, password: password)
                }
                guard let data else { return nil }
                byteCount = data.count
                source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary)
            }

            guard let source else { return nil }
            var pixelW = 0
            var pixelH = 0
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions as CFDictionary) as? [CFString: Any] {
                pixelW = props[kCGImagePropertyPixelWidth] as? Int ?? 0
                pixelH = props[kCGImagePropertyPixelHeight] as? Int ?? 0
            }

            let needsDownsample = max(pixelW, pixelH) > maxPixelSize
            let cgImage: CGImage?
            if needsDownsample {
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                ]
                cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
            } else {
                let opts: [CFString: Any] = [
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                cgImage = CGImageSourceCreateImageAtIndex(source, 0, opts as CFDictionary)
            }
            guard let cgImage else { return nil }
            let meta = DecodedImageMeta(
                pixelWidth: pixelW > 0 ? pixelW : cgImage.width,
                pixelHeight: pixelH > 0 ? pixelH : cgImage.height,
                byteCount: byteCount
            )
            return (UIImage(cgImage: cgImage), meta)
        }
    }
}

actor GalleryThumbnailLoader {
    static let shared = GalleryThumbnailLoader()

    private let maxLocalConcurrent = 4
    private let maxSMBConcurrent = 2
    private var activeLocal = 0
    private var activeSMB = 0
    private var localWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var smbWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    private let localQueue = DispatchQueue(label: "com.renplay.gallery.thumb.local", qos: .utility, attributes: .concurrent)
    private let smbQueue = DispatchQueue(label: "com.renplay.gallery.thumb.smb", qos: .utility, attributes: .concurrent)

    func loadThumbnail(
        for item: AssetItem,
        gameID: UUID? = nil,
        maxPixelSize: Int = 260,
        smbReader: SMBPooledReader? = nil
    ) async -> (thumbnail: CachedThumbnail?, smbError: String?) {
        let key = ThumbnailCache.cacheKey(for: item, maxPixelSize: maxPixelSize)
        if let hit = ThumbnailCache.shared.entry(forKey: key) {
            return (hit, nil)
        }
        guard !Task.isCancelled else { return (nil, nil) }

        let isSMB: Bool
        if case .smb = item.source { isSMB = true } else { isSMB = false }

        if isSMB, let offlineMsg = smbReader?.currentOfflineMessage {
            if let diskHit = ThumbnailCache.shared.loadFromDisk(forKey: key, gameID: gameID) {
                return (diskHit, nil)
            }
            return (nil, offlineMsg)
        }

        let acquired = await acquireSlot(isSMB: isSMB)
        guard acquired else { return (nil, nil) }
        defer { releaseSlot(isSMB: isSMB) }

        guard !Task.isCancelled else { return (nil, nil) }

        let queue = isSMB ? smbQueue : localQueue
        return await withCheckedContinuation { continuation in
            queue.async {
                if let diskHit = ThumbnailCache.shared.loadFromDisk(forKey: key, gameID: gameID) {
                    continuation.resume(returning: (diskHit, nil))
                    return
                }
                do {
                    if let decoded = try ThumbnailCache.downsampleThumbnail(
                        from: item,
                        maxPixelSize: maxPixelSize,
                        smbReader: smbReader
                    ) {
                        ThumbnailCache.shared.setEntry(decoded, forKey: key, gameID: gameID)
                        continuation.resume(returning: (decoded, nil))
                    } else {
                        continuation.resume(returning: (nil, nil))
                    }
                } catch {
                    let msg = isSMB ? error.localizedDescription : nil
                    continuation.resume(returning: (nil, msg))
                }
            }
        }
    }

    private func acquireSlot(isSMB: Bool) async -> Bool {
        if Task.isCancelled { return false }
        if isSMB {
            if activeSMB < maxSMBConcurrent {
                activeSMB += 1
                return true
            }
        } else {
            if activeLocal < maxLocalConcurrent {
                activeLocal += 1
                return true
            }
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if isSMB {
                    smbWaiters.append((waiterID, continuation))
                } else {
                    localWaiters.append((waiterID, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID, isSMB: isSMB) }
        }
    }

    private func cancelWaiter(id: UUID, isSMB: Bool) {
        if isSMB {
            if let idx = smbWaiters.firstIndex(where: { $0.id == id }) {
                let waiter = smbWaiters.remove(at: idx)
                waiter.continuation.resume(returning: false)
            }
        } else {
            if let idx = localWaiters.firstIndex(where: { $0.id == id }) {
                let waiter = localWaiters.remove(at: idx)
                waiter.continuation.resume(returning: false)
            }
        }
    }

    private func releaseSlot(isSMB: Bool) {
        if isSMB {
            if !smbWaiters.isEmpty {
                let next = smbWaiters.removeFirst()
                next.continuation.resume(returning: true)
            } else {
                activeSMB = max(0, activeSMB - 1)
            }
        } else {
            if !localWaiters.isEmpty {
                let next = localWaiters.removeFirst()
                next.continuation.resume(returning: true)
            } else {
                activeLocal = max(0, activeLocal - 1)
            }
        }
    }
}

actor VideoThumbnailLoader {
    static let shared = VideoThumbnailLoader()
    private let maxLocalConcurrent = 2
    private let maxSMBConcurrent = 1
    private var activeLocal = 0
    private var activeSMB = 0
    private var localWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var smbWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    func load(for item: AssetItem, gameID: UUID? = nil) async -> CachedVideoThumb? {
        if let hit = VideoThumbnailCache.shared.entry(forKey: item.id) {
            return hit
        }
        let diskKey = "vthumb|\(item.id)"
        if let diskHit = ThumbnailCache.shared.loadFromDisk(forKey: diskKey, gameID: gameID) {
            let wrapped = CachedVideoThumb(
                image: diskHit.image,
                durationSeconds: 0,
                pixelWidth: diskHit.pixelWidth,
                pixelHeight: diskHit.pixelHeight
            )
            VideoThumbnailCache.shared.setEntry(wrapped, forKey: item.id)
            return wrapped
        }
        guard !Task.isCancelled else { return nil }

        let isSMB: Bool
        if case .smb = item.source { isSMB = true } else { isSMB = false }
        let acquired = await acquire(isSMB: isSMB)
        guard acquired else { return nil }
        defer { release(isSMB: isSMB) }
        guard !Task.isCancelled else { return nil }

        let thumbSessionID = UUID()
        guard let stream = LocalMediaStreamServer.shared.streamURL(for: item, sessionID: thumbSessionID) else {
            return nil
        }
        defer {
            if stream.isProxied {
                LocalMediaStreamServer.shared.releaseSession(thumbSessionID)
            }
        }

        let generated = await VideoThumbnailCache.generate(
            for: stream.url,
            isNative: item.isNativelyPlayableVideo
        )
        if let generated {
            VideoThumbnailCache.shared.setEntry(generated, forKey: item.id)
            if let img = generated.image {
                ThumbnailCache.shared.setEntry(
                    CachedThumbnail(
                        image: img,
                        pixelWidth: generated.pixelWidth,
                        pixelHeight: generated.pixelHeight
                    ),
                    forKey: diskKey,
                    gameID: gameID
                )
            }
        }
        return generated
    }

    private func acquire(isSMB: Bool) async -> Bool {
        if isSMB {
            if activeSMB < maxSMBConcurrent {
                activeSMB += 1
                return true
            }
        } else {
            if activeLocal < maxLocalConcurrent {
                activeLocal += 1
                return true
            }
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if isSMB {
                    smbWaiters.append((id, cont))
                } else {
                    localWaiters.append((id, cont))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id, isSMB: isSMB) }
        }
    }

    private func cancelWaiter(id: UUID, isSMB: Bool) {
        if isSMB {
            if let idx = smbWaiters.firstIndex(where: { $0.id == id }) {
                let w = smbWaiters.remove(at: idx)
                w.continuation.resume(returning: false)
            }
        } else {
            if let idx = localWaiters.firstIndex(where: { $0.id == id }) {
                let w = localWaiters.remove(at: idx)
                w.continuation.resume(returning: false)
            }
        }
    }

    private func release(isSMB: Bool) {
        if isSMB {
            if !smbWaiters.isEmpty {
                let next = smbWaiters.removeFirst()
                next.continuation.resume(returning: true)
            } else {
                activeSMB = max(0, activeSMB - 1)
            }
        } else {
            if !localWaiters.isEmpty {
                let next = localWaiters.removeFirst()
                next.continuation.resume(returning: true)
            } else {
                activeLocal = max(0, activeLocal - 1)
            }
        }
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

#endif
