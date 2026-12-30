// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import Foundation
import ImageIO
import RenPlayCore
import SwiftUI
import UIKit

enum ArtworkPresentationStyle: Sendable {
    case fill
    case fitWithBackdrop
}

struct ResolvedArtwork: @unchecked Sendable {
    let image: UIImage
    let style: ArtworkPresentationStyle
}

private final class CachedArtworkEntry: NSObject {
    let artwork: ResolvedArtwork?

    init(_ artwork: ResolvedArtwork?) {
        self.artwork = artwork
    }
}

final class ArtworkLoader: @unchecked Sendable {
    static let shared = ArtworkLoader()
    private let cache = NSCache<NSString, CachedArtworkEntry>()
    private let decodeQueue = DispatchQueue(label: "com.renplay.artwork.decode", qos: .userInitiated, attributes: .concurrent)
    private var memoryObserver: NSObjectProtocol?

    private init() {
        cache.countLimit = 120
        cache.totalCostLimit = 16 * 1024 * 1024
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

    func invalidateAll() {
        cache.removeAllObjects()
    }

    func invalidate(forGameID id: UUID) {
        cache.removeAllObjects()
        ThumbnailCache.shared.purgeCache(forGameID: id)
    }

    static func cacheKey(gameID: UUID?, candidates: [URL], maxPixelSize: Int) -> String {
        let head = candidates.first?.path ?? ""
        return "\(gameID?.uuidString ?? "g")|\(head)|\(candidates.count)|\(maxPixelSize)"
    }

    /// O(1) synchronous RAM-only lookup — never touches the filesystem on the main thread.
    func cachedArtwork(forKey key: String) -> (found: Bool, artwork: ResolvedArtwork?) {
        if let hit = cache.object(forKey: key as NSString) {
            return (true, hit.artwork)
        }
        return (false, nil)
    }

    func loadArtwork(
        gameID: UUID?,
        candidates: [URL],
        maxPixelSize: Int = 380
    ) async -> ResolvedArtwork? {
        let key = Self.cacheKey(gameID: gameID, candidates: candidates, maxPixelSize: maxPixelSize)
        if let hit = cache.object(forKey: key as NSString) {
            return hit.artwork
        }
        guard !candidates.isEmpty, !Task.isCancelled else { return nil }

        return await withCheckedContinuation { continuation in
            decodeQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                let result = autoreleasepool { () -> ResolvedArtwork? in
                    let diskKey = "cover|\(key)"
                    if let diskHit = ThumbnailCache.shared.loadFromDisk(forKey: diskKey, gameID: gameID),
                       let cg = diskHit.image.cgImage {
                        let style = Self.classifyStyle(cgImage: cg)
                        return style.map { ResolvedArtwork(image: diskHit.image, style: $0) }
                    }

                    for url in candidates {
                        guard FileManager.default.fileExists(atPath: url.path) else { continue }
                        if let resolved = Self.downsampleAndClassify(at: url, maxPixelSize: maxPixelSize) {
                            let thumb = CachedThumbnail(
                                image: resolved.image,
                                pixelWidth: resolved.image.cgImage?.width ?? 0,
                                pixelHeight: resolved.image.cgImage?.height ?? 0
                            )
                            ThumbnailCache.shared.setEntry(thumb, forKey: diskKey, gameID: gameID)
                            return resolved
                        }
                    }
                    return nil
                }

                let cost: Int
                if let cg = result?.image.cgImage {
                    cost = cg.bytesPerRow * cg.height
                } else {
                    cost = 64
                }
                self.cache.setObject(CachedArtworkEntry(result), forKey: key as NSString, cost: max(1, cost))
                continuation.resume(returning: result)
            }
        }
    }

    static func decodeValidImage(data: Data) -> UIImage? {
        guard !data.isEmpty,
              let image = UIImage(data: data),
              let cg = image.cgImage,
              cg.width > 0,
              cg.height > 0 else {
            return nil
        }
        return image
    }

    private static func downsampleAndClassify(at url: URL, maxPixelSize: Int) -> ResolvedArtwork? {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary),
              cg.width > 0, cg.height > 0 else {
            return nil
        }
        guard let style = classifyStyle(cgImage: cg) else {
            return nil
        }
        return ResolvedArtwork(image: UIImage(cgImage: cg), style: style)
    }

    private static func classifyStyle(cgImage cg: CGImage) -> ArtworkPresentationStyle? {
        let sampleSize = 16
        let bytesPerRow = sampleSize * 4
        var rgba = [UInt8](repeating: 0, count: sampleSize * bytesPerRow)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &rgba,
                width: sampleSize,
                height: sampleSize,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            let maxSide = max(cg.width, cg.height)
            return maxSide <= 256 ? .fitWithBackdrop : .fill
        }

        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))

        let totalPixels = sampleSize * sampleSize
        var transparentCount = 0
        var opaqueCount = 0
        var minR = 255, maxR = 0
        var minG = 255, maxG = 0
        var minB = 255, maxB = 0

        for i in 0..<totalPixels {
            let off = i * 4
            let a = Int(rgba[off + 3])
            if a < 16 {
                transparentCount += 1
            } else {
                opaqueCount += 1
                let r = Int(rgba[off])
                let g = Int(rgba[off + 1])
                let b = Int(rgba[off + 2])
                if r < minR { minR = r }; if r > maxR { maxR = r }
                if g < minG { minG = g }; if g > maxG { maxG = g }
                if b < minB { minB = b }; if b > maxB { maxB = b }
            }
        }

        let transparentRatio = Double(transparentCount) / Double(totalPixels)
        if transparentRatio > 0.96 {
            return nil
        }
        if opaqueCount > 0 {
            let spread = max(maxR - minR, max(maxG - minG, maxB - minB))
            if spread < 6 {
                return nil
            }
        }

        let maxSide = max(cg.width, cg.height)
        let isLogoOrIcon = transparentRatio > 0.15 || maxSide <= 256
        return isLogoOrIcon ? .fitWithBackdrop : .fill
    }
}

struct GameArtworkView: View {
    let title: String
    var accentHexColor: UInt32? = nil
    let candidateURLs: [URL]
    var fitPadding: CGFloat = 6
    var gameID: UUID? = nil
    var maxPixelSize: Int = 380

    @State private var loadedKey: String?
    @State private var loadedArtwork: ResolvedArtwork?

    private var currentKey: String {
        ArtworkLoader.cacheKey(gameID: gameID, candidates: candidateURLs, maxPixelSize: maxPixelSize)
    }

    var body: some View {
        let key = currentKey
        let ram = ArtworkLoader.shared.cachedArtwork(forKey: key)
        let resolved: ResolvedArtwork? = ram.found ? ram.artwork : (loadedKey == key ? loadedArtwork : nil)
        let accent = Color(hexColor: accentHexColor)

        Group {
            if let resolved {
                switch resolved.style {
                case .fill:
                    Image(uiImage: resolved.image)
                        .resizable()
                        .scaledToFill()
                case .fitWithBackdrop:
                    accent.opacity(0.18)
                        .overlay {
                            Image(uiImage: resolved.image)
                                .resizable()
                                .scaledToFit()
                                .padding(fitPadding)
                        }
                }
            } else {
                GameArtworkFallbackView(title: title, accentHexColor: accentHexColor)
            }
        }
        .task(id: key) {
            if ArtworkLoader.shared.cachedArtwork(forKey: key).found {
                return
            }
            let art = await ArtworkLoader.shared.loadArtwork(
                gameID: gameID,
                candidates: candidateURLs,
                maxPixelSize: maxPixelSize
            )
            guard !Task.isCancelled else { return }
            loadedKey = key
            loadedArtwork = art
        }
    }
}

struct GameArtworkFallbackView: View {
    let title: String
    var accentHexColor: UInt32? = nil

    private var initials: String {
        let words = title
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
        if words.count >= 2 {
            let first = words[0].prefix(1)
            let second = words[1].prefix(1)
            return (first + second).uppercased()
        }
        if let only = words.first, !only.isEmpty {
            return String(only.prefix(2)).uppercased()
        }
        return "RP"
    }

    var body: some View {
        let accent = Color(hexColor: accentHexColor)
        ZStack {
            LinearGradient(
                colors: [accent.opacity(0.32), accent.opacity(0.14)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Text(initials)
                .font(.system(.title3, design: .rounded).weight(.bold))
                .foregroundStyle(accent)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .padding(6)
        }
    }
}
#endif
