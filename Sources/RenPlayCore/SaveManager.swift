// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public final class SaveManager: Sendable {
    public static let defaultMaxBackupBytesPerGame: Int64 = 150 * 1024 * 1024
    private static let lastSignatureFileName = ".renplay_last_backup_sig"

    public init() {}

    private func normalizedSaveFilename(for url: URL) -> String? {
        let name = url.lastPathComponent
        let lower = name.lowercased()
        if lower == "persistent" {
            return "persistent"
        }
        if lower.hasSuffix(".save"), !lower.hasPrefix("_reload-") {
            return name.hasSuffix(".save") ? name : String(name.dropLast(5)) + ".save"
        }
        return nil
    }

    private func stripSaveSuffix(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.hasSuffix("-lt1.save") {
            return String(name.dropLast(9))
        }
        if lower.hasSuffix(".save") {
            return String(name.dropLast(5))
        }
        return name
    }

    public func listSaves(in saveDir: URL) -> [SaveSlot] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: saveDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var slots: [SaveSlot] = []
        for url in urls {
            guard normalizedSaveFilename(for: url) != nil else { continue }
            let name = url.lastPathComponent
            let lower = name.lowercased()

            let attrs = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modDate = attrs?.contentModificationDate ?? Date.distantPast
            let size = Int64(attrs?.fileSize ?? 0)

            let kind: SaveKind
            let label: String
            if lower == "persistent" {
                kind = .persistent
                label = "Persistent Data"
            } else if lower.hasPrefix("auto-") {
                kind = .auto
                label = "Auto " + stripSaveSuffix(String(name.dropFirst(5)))
            } else if lower.hasPrefix("quick-") {
                kind = .quick
                label = "Quick " + stripSaveSuffix(String(name.dropFirst(6)))
            } else {
                kind = .manual
                label = stripSaveSuffix(name)
            }

            var extraInfo: String?
            var screenshot: Data?
            if lower.hasSuffix(".save") {
                if let entries = try? ArchiveExtractor.listZipEntries(at: url) {
                    if entries.contains(where: { $0.name == "screenshot.png" }) {
                        screenshot = try? ArchiveExtractor.readZipEntry(named: "screenshot.png", from: url)
                    }
                    if entries.contains(where: { $0.name == "extra_info" }) {
                        if let raw = try? ArchiveExtractor.readZipEntry(named: "extra_info", from: url) {
                            extraInfo = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    } else if entries.contains(where: { $0.name == "json" }) {
                        if let raw = try? ArchiveExtractor.readZipEntry(named: "json", from: url),
                           let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                           let saveName = obj["_save_name"] as? String, !saveName.isEmpty {
                            extraInfo = saveName
                        }
                    }
                }
            }

            slots.append(
                SaveSlot(
                    filename: name,
                    kind: kind,
                    slotLabel: label,
                    modifiedAt: modDate,
                    fileSize: size,
                    extraInfo: extraInfo,
                    screenshotData: screenshot
                )
            )
        }

        return slots.sorted { lhs, rhs in
            if lhs.kind == .persistent { return false }
            if rhs.kind == .persistent { return true }
            return lhs.modifiedAt > rhs.modifiedAt
        }
    }

    private func saveSetSignature(for payload: [(String, Data)]) -> String {
        payload
            .sorted { $0.0 < $1.0 }
            .map { name, data in "\(name):\(data.count):\(ZlibCodec.crc32(data))" }
            .joined(separator: "\n")
    }

    @discardableResult
    public func createBackup(
        of saveDir: URL,
        to backupDir: URL,
        maxBackups: Int,
        maxTotalBytes: Int64 = SaveManager.defaultMaxBackupBytesPerGame,
        skipIfUnchanged: Bool = false
    ) throws -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: saveDir.path) else { return nil }
        let items = (try? fm.contentsOfDirectory(at: saveDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let saveFiles = items
            .filter { normalizedSaveFilename(for: $0) != nil }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !saveFiles.isEmpty else { return nil }

        var payload: [(String, Data)] = []
        for file in saveFiles {
            if let data = try? Data(contentsOf: file) {
                payload.append((file.lastPathComponent, data))
            }
        }
        guard !payload.isEmpty else { return nil }

        let sig = saveSetSignature(for: payload)
        let sigURL = backupDir.appendingPathComponent(Self.lastSignatureFileName)
        if skipIfUnchanged {
            let existing = listBackups(in: backupDir)
            if !existing.isEmpty,
               let previousSig = try? String(contentsOf: sigURL, encoding: .utf8),
               previousSig == sig {
                pruneBackups(in: backupDir, maxBackups: maxBackups, maxTotalBytes: maxTotalBytes)
                return nil
            }
        }

        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = fmt.string(from: Date())
        var backupURL = backupDir.appendingPathComponent("saves-\(stamp).zip")
        var suffix = 2
        while fm.fileExists(atPath: backupURL.path) {
            backupURL = backupDir.appendingPathComponent("saves-\(stamp)-\(suffix).zip")
            suffix += 1
        }
        try ArchiveExtractor.createZip(fromFiles: payload, to: backupURL)
        try? sig.write(to: sigURL, atomically: true, encoding: .utf8)

        pruneBackups(in: backupDir, maxBackups: maxBackups, maxTotalBytes: maxTotalBytes)
        return backupURL
    }

    public func pruneBackups(
        in backupDir: URL,
        maxBackups: Int,
        maxTotalBytes: Int64 = SaveManager.defaultMaxBackupBytesPerGame
    ) {
        let fm = FileManager.default
        var existing = listBackups(in: backupDir)
        if maxBackups > 0, existing.count > maxBackups {
            for stale in existing.dropFirst(maxBackups) {
                try? fm.removeItem(at: stale.url)
            }
            existing = Array(existing.prefix(maxBackups))
        }
        if maxTotalBytes > 0, existing.count > 1 {
            var total: Int64 = existing.reduce(0) { $0 + max(0, $1.fileSize) }
            while total > maxTotalBytes, existing.count > 1 {
                let oldest = existing.removeLast()
                try? fm.removeItem(at: oldest.url)
                total -= max(0, oldest.fileSize)
            }
        }
    }

    public func listBackups(in backupDir: URL) -> [BackupEntry] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: backupDir,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { $0.pathExtension.lowercased() == "zip" }
            .compactMap { url in
                let vals = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
                let date = vals?.contentModificationDate ?? vals?.creationDate ?? Date.distantPast
                let size = Int64(vals?.fileSize ?? 0)
                return BackupEntry(url: url, createdAt: date, fileSize: size)
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func importSaves(
        from sourceURL: URL,
        into saveDir: URL,
        backupDir: URL?,
        maxBackups: Int = 3
    ) throws -> Int {
        let fm = FileManager.default
        try fm.createDirectory(at: saveDir, withIntermediateDirectories: true)

        let ext = sourceURL.pathExtension.lowercased()
        if let normalizedName = normalizedSaveFilename(for: sourceURL) {
            let dst = saveDir.appendingPathComponent(normalizedName)
            if fm.fileExists(atPath: dst.path) {
                if let backupDir {
                    _ = try? createBackup(
                        of: saveDir,
                        to: backupDir,
                        maxBackups: max(1, maxBackups),
                        skipIfUnchanged: true
                    )
                }
                try fm.removeItem(at: dst)
            }
            try fm.copyItem(at: sourceURL, to: dst)
            return 1
        }

        if ArchiveExtractor.isSupportedArchive(sourceURL) {
            if let backupDir {
                _ = try? createBackup(
                    of: saveDir,
                    to: backupDir,
                    maxBackups: max(1, maxBackups),
                    skipIfUnchanged: true
                )
            }
            let tempDir = fm.temporaryDirectory.appendingPathComponent("renplay-save-import-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tempDir) }
            try ArchiveExtractor.extractArchive(at: sourceURL, to: tempDir)

            var imported = 0
            if let enumerator = fm.enumerator(at: tempDir, includingPropertiesForKeys: [.isRegularFileKey]) {
                while let url = enumerator.nextObject() as? URL {
                    if let normalizedName = normalizedSaveFilename(for: url) {
                        let dst = saveDir.appendingPathComponent(normalizedName)
                        if fm.fileExists(atPath: dst.path) {
                            try fm.removeItem(at: dst)
                        }
                        try fm.copyItem(at: url, to: dst)
                        imported += 1
                    }
                }
            }
            return imported
        }

        throw ArchiveError.unsupportedArchiveFormat(ext)
    }

    public func exportSavesZip(from saveDir: URL, to zipURL: URL) throws {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: saveDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let payload: [(String, Data)] = items.compactMap { url in
            guard normalizedSaveFilename(for: url) != nil,
                  let data = try? Data(contentsOf: url) else { return nil }
            return (url.lastPathComponent, data)
        }
        try ArchiveExtractor.createZip(fromFiles: payload, to: zipURL)
    }
}

public enum DiagnosticScrubber {
    public static func scrub(
        _ text: String,
        containerRoot: String? = nil,
        bundlePath: String? = nil,
        smbSource: SMBGameSource? = nil
    ) -> String {
        var result = text
        for (rawPath, placeholder) in [(bundlePath, "<AppBundle>"), (containerRoot, "<AppContainer>")] {
            guard let path = rawPath, !path.isEmpty else { continue }
            var variants: [String] = []
            if path.hasPrefix("/private/") {
                variants.append(path)
                variants.append(String(path.dropFirst("/private".count)))
            } else {
                variants.append("/private" + path)
                variants.append(path)
            }
            for variant in variants {
                result = result.replacingOccurrences(of: variant, with: placeholder)
            }
        }
        let patternReplacements: [(String, String)] = [
            (#"(?:/private)?/var/mobile/Containers/(?:Data|Bundle)/Application/[0-9A-Fa-f-]{36}"#, "<AppContainer>"),
            (#"/Users/[^/\s"'<>]+"#, "/Users/<User>"),
            (#"/home/[^/\s"'<>]+"#, "/home/<User>"),
            (#"([a-zA-Z][a-zA-Z0-9+.-]*://)[^/@\s]+@"#, "$1<User>@"),
            (#"smb://[^/\s"']+/[^/\s"']+"#, "smb://<SMBHost>/<SMBShare>"),
        ]
        for (pattern, replacement) in patternReplacements {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        if let smbSource {
            result = redactToken(smbSource.host, placeholder: "<SMBHost>", in: result)
            result = redactToken(smbSource.share, placeholder: "<SMBShare>", in: result)
            result = redactToken(smbSource.username, placeholder: "<SMBUser>", in: result)
            result = redactToken(smbSource.domain, placeholder: "<SMBDomain>", in: result)
        }
        return result
    }

    private static func redactToken(_ rawValue: String, placeholder: String, in text: String) -> String {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return text }
        let escaped = NSRegularExpression.escapedPattern(for: value)
        let isUnambiguousHost = placeholder == "<SMBHost>" && (value.contains(".") || value.contains(":"))

        if value.count >= 4 || isUnambiguousHost {
            let pattern = "(?<![A-Za-z0-9_])\(escaped)(?![A-Za-z0-9_])"
            return text.replacingOccurrences(of: pattern, with: placeholder, options: .regularExpression)
        }

        // For short values (e.g. share "d" or user "al"), only redact in explicit SMB/key-value contexts
        // so normal English words in logs (Foundation, Loading, dlopen, Wed) are never corrupted.
        let contextualPattern = "(?i)((?:\\b(?:share|user|username|domain|host)\\s*[:=]\\s*|\\bSMB\\s+share\\s+|//<SMBHost>/|smb://[^/\\s\"']+/)['\"]?)\(escaped)(?=$|[\\s,;/\\'\"\\)\\]])"
        return text.replacingOccurrences(of: contextualPattern, with: "$1\(placeholder)", options: .regularExpression)
    }
}
