// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum GalleryMediaKind: String, Codable, Sendable {
    case image
    case video
    case audio
}

public enum GalleryRecordSource: String, Codable, Sendable {
    case screenshot
    case loose
    case rpa
    case smb
}

extension GalleryAssetClass: Codable {}

public struct GalleryIndexRecord: Codable, Sendable, Equatable {
    public let relativePath: String
    public let kind: GalleryMediaKind
    public let source: GalleryRecordSource
    public let archiveName: String?
    public let byteCount: UInt64?
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var assetClass: GalleryAssetClass

    public init(
        relativePath: String,
        kind: GalleryMediaKind,
        source: GalleryRecordSource,
        archiveName: String? = nil,
        byteCount: UInt64? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        assetClass: GalleryAssetClass
    ) {
        self.relativePath = relativePath
        self.kind = kind
        self.source = source
        self.archiveName = archiveName
        self.byteCount = byteCount
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.assetClass = assetClass
    }
}

public struct GallerySourceFingerprint: Codable, Sendable, Equatable {
    public let manifestMtime: Int64?
    public let manifestSize: UInt64?
    public let rpaSignatures: [String]
    public let gameDirMtime: Int64?
    public let imagesDirMtime: Int64?
    public let topItemCount: Int
    public let screenshotsSignature: String

    public init(
        manifestMtime: Int64?,
        manifestSize: UInt64?,
        rpaSignatures: [String],
        gameDirMtime: Int64?,
        imagesDirMtime: Int64?,
        topItemCount: Int,
        screenshotsSignature: String
    ) {
        self.manifestMtime = manifestMtime
        self.manifestSize = manifestSize
        self.rpaSignatures = rpaSignatures
        self.gameDirMtime = gameDirMtime
        self.imagesDirMtime = imagesDirMtime
        self.topItemCount = topItemCount
        self.screenshotsSignature = screenshotsSignature
    }
}

public struct GalleryAssetIndex: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public let version: Int
    public let fingerprint: GallerySourceFingerprint
    public var records: [GalleryIndexRecord]
    public var updatedAt: Date

    public init(
        version: Int = Self.currentVersion,
        fingerprint: GallerySourceFingerprint,
        records: [GalleryIndexRecord],
        updatedAt: Date = Date()
    ) {
        self.version = version
        self.fingerprint = fingerprint
        self.records = records
        self.updatedAt = updatedAt
    }
}

/// Persistent per-game gallery asset index cached next to the game folder.
/// Uses fast metadata-only fingerprinting so opening or searching 10,000+ assets
/// avoids repeating full disk walks and RPA index parsing when nothing changed.
public enum GalleryIndexCache {
    public static let indexFileName = ".renplay_gallery_index.json"

    public static func indexURL(for gameDir: URL) -> URL {
        gameDir.appendingPathComponent(indexFileName)
    }

    public static func computeFingerprint(gameDir: URL, screenshotsDir: URL?) -> GallerySourceFingerprint {
        let fm = FileManager.default

        func mtimeSeconds(_ url: URL) -> Int64? {
            let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            return vals?.contentModificationDate.map { Int64($0.timeIntervalSince1970) }
        }

        func fileSize(_ url: URL) -> UInt64? {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey])
            return vals?.fileSize.map { UInt64(max(0, $0)) }
        }

        let manifestURL = gameDir.appendingPathComponent(SMBIndexManifest.manifestFileName)
        let manifestMtime = fm.fileExists(atPath: manifestURL.path) ? mtimeSeconds(manifestURL) : nil
        let manifestSize = fm.fileExists(atPath: manifestURL.path) ? fileSize(manifestURL) : nil

        let scanRoot = gameDir.appendingPathComponent("game")
        let targetDir = fm.fileExists(atPath: scanRoot.path) ? scanRoot : gameDir
        let gameDirMtime = mtimeSeconds(targetDir)
        let imagesURL = targetDir.appendingPathComponent("images")
        let imagesDirMtime = fm.fileExists(atPath: imagesURL.path) ? mtimeSeconds(imagesURL) : nil

        let topItems = (try? fm.contentsOfDirectory(
            at: targetDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var rpaSignatures: [String] = []
        for item in topItems where item.pathExtension.lowercased() == "rpa" {
            let vals = try? item.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = vals?.fileSize ?? 0
            let mtime = vals?.contentModificationDate.map { Int64($0.timeIntervalSince1970) } ?? 0
            rpaSignatures.append("\(item.lastPathComponent)|\(size)|\(mtime)")
        }
        rpaSignatures.sort()

        let shotsSig: String
        if let screenshotsDir,
           let shotItems = try? fm.contentsOfDirectory(
               at: screenshotsDir,
               includingPropertiesForKeys: [.contentModificationDateKey],
               options: [.skipsHiddenFiles]
           ) {
            var maxMtime: Int64 = 0
            for shot in shotItems {
                let m = (try? shot.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate.map { Int64($0.timeIntervalSince1970) } ?? 0
                if m > maxMtime { maxMtime = m }
            }
            shotsSig = "\(shotItems.count)|\(maxMtime)"
        } else {
            shotsSig = "0|0"
        }

        return GallerySourceFingerprint(
            manifestMtime: manifestMtime,
            manifestSize: manifestSize,
            rpaSignatures: rpaSignatures,
            gameDirMtime: gameDirMtime,
            imagesDirMtime: imagesDirMtime,
            topItemCount: topItems.count,
            screenshotsSignature: shotsSig
        )
    }

    public static func load(for gameDir: URL) -> GalleryAssetIndex? {
        let url = indexURL(for: gameDir)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let index = try? decoder.decode(GalleryAssetIndex.self, from: data),
              index.version == GalleryAssetIndex.currentVersion else {
            return nil
        }
        return index
    }

    public static func save(_ index: GalleryAssetIndex, for gameDir: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(index) else { return }
        try? data.write(to: indexURL(for: gameDir), options: .atomic)
    }

    public static func updateDimensions(
        _ dimensions: [String: (width: Int, height: Int)],
        for gameDir: URL
    ) {
        guard !dimensions.isEmpty, var index = load(for: gameDir) else { return }
        var changed = false
        for i in index.records.indices where index.records[i].kind == .image {
            let key = index.records[i].relativePath.lowercased()
            guard let dims = dimensions[key] ?? dimensions[index.records[i].relativePath] else { continue }
            if index.records[i].pixelWidth != dims.width || index.records[i].pixelHeight != dims.height {
                index.records[i].pixelWidth = dims.width
                index.records[i].pixelHeight = dims.height
                index.records[i].assetClass = GalleryAssetClassifier.classify(
                    relativePath: index.records[i].relativePath,
                    pixelWidth: dims.width,
                    pixelHeight: dims.height
                )
                changed = true
            }
        }
        if changed {
            index.updatedAt = Date()
            save(index, for: gameDir)
        }
    }

    public static func invalidate(for gameDir: URL) {
        try? FileManager.default.removeItem(at: indexURL(for: gameDir))
    }
}
