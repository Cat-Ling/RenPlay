// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import Foundation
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

@MainActor
final class ArtworkLoader {
    static let shared = ArtworkLoader()
    private let cache = NSCache<NSString, CachedArtworkEntry>()

    private init() {
        cache.countLimit = 250
    }

    func invalidateAll() {
        cache.removeAllObjects()
    }

    func loadArtwork(candidates: [URL]) -> ResolvedArtwork? {
        for url in candidates {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let key = cacheKey(for: url) as NSString
            if let hit = cache.object(forKey: key) {
                if let art = hit.artwork {
                    return art
                }
                continue
            }
            let inspected = Self.decodeAndClassify(at: url)
            cache.setObject(CachedArtworkEntry(inspected), forKey: key)
            if let inspected {
                return inspected
            }
        }
        return nil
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

    private func cacheKey(for url: URL) -> String {
        let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = vals?.fileSize ?? -1
        let mtime = Int64(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)
        return "\(url.standardizedFileURL.path)|\(size)|\(mtime)"
    }

    private static func decodeAndClassify(at url: URL) -> ResolvedArtwork? {
        guard let img = UIImage(contentsOfFile: url.path),
              let cg = img.cgImage,
              cg.width > 0,
              cg.height > 0 else {
            return nil
        }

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
            return ResolvedArtwork(image: img, style: maxSide <= 256 ? .fitWithBackdrop : .fill)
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
        return ResolvedArtwork(image: img, style: isLogoOrIcon ? .fitWithBackdrop : .fill)
    }
}

struct GameArtworkView: View {
    let title: String
    var accentHexColor: UInt32? = nil
    let candidateURLs: [URL]
    var fitPadding: CGFloat = 6

    var body: some View {
        let accent = Color(hexColor: accentHexColor)
        if let resolved = ArtworkLoader.shared.loadArtwork(candidates: candidateURLs) {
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
