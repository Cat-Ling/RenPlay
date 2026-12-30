// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import CSMB2
import Foundation
#if canImport(Security)
import Security
#endif

public enum SMBRecoveryKind: Sendable, Equatable {
    case none
    case retryOrEditSource
    case syncScripts
}

public enum SMBError: Error, LocalizedError, Sendable {
    case invalidConfiguration(String)
    case connectionFailed(String)
    case operationFailed(String)
    case remoteNotRenPyGame
    case pathTraversal(String)
    case remotePathMissing(host: String, share: String, path: String)
    case remotePathUnavailableOrEmpty(host: String, share: String, path: String)
    case missingLocalIndex
    case remoteAssetsOutOfSync(missingPath: String)

    public var suggestedRecovery: SMBRecoveryKind {
        switch self {
        case .missingLocalIndex, .remoteAssetsOutOfSync:
            return .syncScripts
        case .connectionFailed, .remotePathMissing, .remotePathUnavailableOrEmpty, .operationFailed:
            return .retryOrEditSource
        case .invalidConfiguration, .remoteNotRenPyGame, .pathTraversal:
            return .none
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let msg):
            return "Invalid SMB configuration: \(msg)"
        case .connectionFailed(let msg):
            return "SMB connection failed: \(msg)"
        case .operationFailed(let msg):
            return msg
        case .remoteNotRenPyGame:
            return "The selected remote folder does not appear to contain a Ren'Py game."
        case .pathTraversal(let path):
            return "Blocked unsafe SMB path: \(path)"
        case .remotePathMissing(let host, let share, let path):
            let loc = path.isEmpty ? "smb://\(host)/\(share)" : "smb://\(host)/\(share)/\(path)"
            return "Game folder not found at \(loc). The shared drive may be disconnected or the folder may have moved. Your game listing has been kept."
        case .remotePathUnavailableOrEmpty(let host, let share, let path):
            let loc = path.isEmpty ? "smb://\(host)/\(share)" : "smb://\(host)/\(share)/\(path)"
            return "Game folder at \(loc) is empty or no longer contains Ren'Py files. If this is an external drive, reconnect it and try again. Your game listing has been kept."
        case .missingLocalIndex:
            return "Local SMB script index (.renplay_smb_index.tsv) is missing. Tap Sync Scripts to rebuild it. Your game listing has been kept."
        case .remoteAssetsOutOfSync(let missingPath):
            return "Remote game file '\(missingPath)' could not be found on the SMB share. The game may have been updated or moved. Tap Sync Scripts to refresh the index, or Edit SMB Source if the path changed."
        }
    }
}

public struct SMBShareInfo: Identifiable, Sendable, Hashable {
    public var id: String { name }
    public let name: String
    public let remark: String
    public let isHidden: Bool

    public init(name: String, remark: String, isHidden: Bool) {
        self.name = name
        self.remark = remark
        self.isHidden = isHidden
    }
}

public struct SMBRemoteItem: Identifiable, Sendable, Hashable {
    public var id: String { relativePath }
    public let name: String
    public let relativePath: String
    public let isDirectory: Bool
    public let size: UInt64
    public let modifiedAt: Date?

    public init(
        name: String,
        relativePath: String,
        isDirectory: Bool,
        size: UInt64,
        modifiedAt: Date? = nil
    ) {
        self.name = name
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

public enum SMBBrowserSortOption: String, CaseIterable, Sendable, Identifiable {
    case name
    case date
    case size
    case kind

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .name: return "Name"
        case .date: return "Date"
        case .size: return "Size"
        case .kind: return "Kind"
        }
    }

    public var defaultAscending: Bool {
        switch self {
        case .name, .kind: return true
        case .date, .size: return false
        }
    }

    public static func sort(
        _ items: [SMBRemoteItem],
        by option: SMBBrowserSortOption,
        ascending: Bool,
        foldersOnTop: Bool
    ) -> [SMBRemoteItem] {
        items.sorted { lhs, rhs in
            if foldersOnTop && lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory
            }
            switch option {
            case .name:
                let cmp = lhs.name.localizedStandardCompare(rhs.name)
                return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
            case .date:
                switch (lhs.modifiedAt, rhs.modifiedAt) {
                case (let l?, let r?) where l != r:
                    return ascending ? l < r : l > r
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
            case .size:
                if lhs.size != rhs.size {
                    return ascending ? lhs.size < rhs.size : lhs.size > rhs.size
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .kind:
                let lGroup = kindGroup(for: lhs)
                let rGroup = kindGroup(for: rhs)
                if lGroup != rGroup {
                    return ascending ? lGroup < rGroup : lGroup > rGroup
                }
                let lExt = lhs.isDirectory ? "" : URL(fileURLWithPath: lhs.name).pathExtension.lowercased()
                let rExt = rhs.isDirectory ? "" : URL(fileURLWithPath: rhs.name).pathExtension.lowercased()
                if lExt != rExt {
                    return ascending ? lExt < rExt : lExt > rExt
                }
                let cmp = lhs.name.localizedStandardCompare(rhs.name)
                return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
            }
        }
    }

    private static func kindGroup(for item: SMBRemoteItem) -> Int {
        if item.isDirectory { return 0 }
        if ArchiveExtractor.isSupportedArchive(URL(fileURLWithPath: item.name)) { return 1 }
        return 2
    }
}

public struct SMBIndexEntry: Sendable, Equatable, Hashable {
    public enum Backing: Sendable, Equatable, Hashable {
        case loose(smbRelPath: String, size: UInt64)
        case rpa(rpaRelPath: String, segments: [RPAIndexEntry])
    }

    public let logicalPath: String
    public let backing: Backing

    public init(logicalPath: String, backing: Backing) {
        self.logicalPath = logicalPath
        self.backing = backing
    }

    public var totalSize: UInt64 {
        switch backing {
        case .loose(_, let size):
            return size
        case .rpa(_, let segments):
            return segments.reduce(0) { $0 + $1.length }
        }
    }
}

public struct SMBIndexManifest: Sendable, Equatable {
    public static let manifestFileName = ".renplay_smb_index.tsv"
    private static let headerLine = "# RENPLAY_SMB_INDEX_V1"

    public var entries: [SMBIndexEntry]

    public init(entries: [SMBIndexEntry] = []) {
        self.entries = entries
    }

    public func serialize() -> String {
        var lines: [String] = [Self.headerLine]
        lines.reserveCapacity(entries.count + 1)
        for entry in entries {
            let logical = sanitizeField(entry.logicalPath)
            switch entry.backing {
            case .loose(let smbRelPath, let size):
                lines.append("L\t\(logical)\t\(sanitizeField(smbRelPath))\t\(size)")
            case .rpa(let rpaRelPath, let segments):
                let segSpec = segments.map { seg -> String in
                    let bodyLen = seg.length > UInt64(seg.prefix.count) ? seg.length - UInt64(seg.prefix.count) : 0
                    let hexPrefix = seg.prefix.map { String(format: "%02x", $0) }.joined()
                    return "\(seg.offset):\(bodyLen):\(hexPrefix)"
                }.joined(separator: ";")
                lines.append("R\t\(logical)\t\(sanitizeField(rpaRelPath))\t\(segSpec)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func parse(_ content: String) -> SMBIndexManifest {
        var parsed: [SMBIndexEntry] = []
        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : String(rawLine)
            if line.hasPrefix("#") { continue }
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard cols.count >= 4 else { continue }
            let kind = cols[0]
            let logical = cols[1]
            let smbPath = cols[2]
            if kind == "L", let size = UInt64(cols[3]) {
                parsed.append(SMBIndexEntry(logicalPath: logical, backing: .loose(smbRelPath: smbPath, size: size)))
            } else if kind == "R" {
                var segments: [RPAIndexEntry] = []
                for part in cols[3].split(separator: ";", omittingEmptySubsequences: true) {
                    let fields = part.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                    guard fields.count >= 2,
                          let offset = UInt64(fields[0]),
                          let bodyLen = UInt64(fields[1]) else {
                        continue
                    }
                    let prefixData = fields.count >= 3 ? decodeHex(fields[2]) : Data()
                    let totalLen = UInt64(prefixData.count) + bodyLen
                    segments.append(RPAIndexEntry(offset: offset, length: totalLen, prefix: prefixData))
                }
                if !segments.isEmpty {
                    parsed.append(SMBIndexEntry(logicalPath: logical, backing: .rpa(rpaRelPath: smbPath, segments: segments)))
                }
            }
        }
        return SMBIndexManifest(entries: parsed)
    }

    private func sanitizeField(_ s: String) -> String {
        s.replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
    }

    private static func decodeHex(_ hex: String) -> Data {
        guard hex.count % 2 == 0, !hex.isEmpty else { return Data() }
        var data = Data(capacity: hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            if let byte = UInt8(hex[idx..<next], radix: 16) {
                data.append(byte)
            }
            idx = next
        }
        return data
    }
}

// Stores SMB server passwords in iOS Keychain when available and falls back to a protected local file
// so sideloaded installs without keychain-access-groups retain credentials reliably.
public final class SMBCredentialStore: @unchecked Sendable {
    private let fallbackFileURL: URL
    private let lock = NSLock()
    private static let serviceName = "com.renplay.app.smb"

    public init(storageDir: URL) {
        self.fallbackFileURL = storageDir.appendingPathComponent("smb_credentials.json")
    }

    public func setPassword(_ password: String, forServerID id: UUID) {
        lock.lock()
        defer { lock.unlock() }

        #if canImport(Security)
        let account = id.uuidString
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.serviceName,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(deleteQuery as CFDictionary)
        if !password.isEmpty {
            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Self.serviceName,
                kSecAttrAccount as String: account,
                kSecValueData as String: Data(password.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            SecItemAdd(addQuery as CFDictionary, nil)
        }
        #endif

        var map = loadFallbackMap()
        if password.isEmpty {
            map.removeValue(forKey: id.uuidString)
        } else {
            map[id.uuidString] = password
        }
        saveFallbackMap(map)
    }

    public func password(forServerID id: UUID) -> String {
        lock.lock()
        defer { lock.unlock() }

        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.serviceName,
            kSecAttrAccount as String: id.uuidString,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        #endif

        let map = loadFallbackMap()
        return map[id.uuidString] ?? ""
    }

    public func deletePassword(forServerID id: UUID) {
        setPassword("", forServerID: id)
    }

    private func loadFallbackMap() -> [String: String] {
        guard let data = try? Data(contentsOf: fallbackFileURL),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return map
    }

    private func saveFallbackMap(_ map: [String: String]) {
        let dir = fallbackFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? data.write(to: fallbackFileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fallbackFileURL.path)
        var url = fallbackFileURL
        var vals = URLResourceValues()
        vals.isExcludedFromBackup = true
        try? url.setResourceValues(vals)
    }
}

public enum SMBCoverRefreshResult: Sendable, Equatable {
    case updated(String)
    case notFound
    case offline
}

public enum SMBClient {
    private static let scriptExtensions: Set<String> = [
        "rpy", "rpyc", "rpym", "rpymc", "rpyb", "py", "rpe",
    ]
    private static let coverPriorityByPath: [String: (rank: Int, allowIconSize: Bool)] = {
        var map: [String: (Int, Bool)] = [:]
        var rank = 0
        for group in ArtworkInspector.coverCandidateGroups where !group.isGameRootRelative {
            for path in group.paths {
                let key = path.lowercased()
                if map[key] == nil {
                    map[key] = (rank, group.allowIconSize)
                    rank += 1
                }
            }
        }
        return map
    }()
    private static let iconRankThreshold: Int = {
        var threshold = Int.max
        for (path, info) in coverPriorityByPath where info.allowIconSize {
            if info.rank < threshold { threshold = info.rank }
        }
        return threshold
    }()
    private static let rootSplashNames: Set<String> = {
        var set = Set<String>()
        for group in ArtworkInspector.coverCandidateGroups where group.isGameRootRelative {
            for path in group.paths {
                set.insert(path.lowercased())
            }
        }
        return set
    }()
    private static let maxSyncedScriptBytes = 32 * 1024 * 1024
    private static let maxExtractedRPAScriptBytes = 16 * 1024 * 1024
    private static let maxCoverBytes = 16 * 1024 * 1024

    public static func listShares(server: SMBServerProfile, password: String) throws -> [SMBShareInfo] {
        guard !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SMBError.invalidConfiguration("Host cannot be empty.")
        }

        var list = csmb_share_list_t()
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = withCredentials(server, password: password) { creds in
            csmb_list_shares(creds, &list, &errBuf, errBuf.count)
        }
        defer { csmb_free_share_list(&list) }

        if rc < 0 {
            throw SMBError.connectionFailed(decodeError(errBuf, fallback: "Unable to enumerate shares (error \(rc))."))
        }

        var shares: [SMBShareInfo] = []
        shares.reserveCapacity(list.count)
        if let base = list.items {
            for idx in 0..<list.count {
                let item = base[idx]
                let name = item.name.map { String(cString: $0) } ?? ""
                let remark = item.remark.map { String(cString: $0) } ?? ""
                if !name.isEmpty {
                    shares.append(SMBShareInfo(name: name, remark: remark, isHidden: item.is_hidden != 0))
                }
            }
        }
        return shares.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public static func listDirectory(
        server: SMBServerProfile,
        password: String,
        share: String,
        path: String
    ) throws -> [SMBRemoteItem] {
        let conn = try openConnection(server: server, password: password, share: share)
        defer { csmb_disconnect(conn) }
        return try listDirectory(on: conn, path: path)
    }

    public static func looksLikeRenPyGame(items: [SMBRemoteItem]) -> Bool {
        for item in items {
            let lower = item.name.lowercased()
            if item.isDirectory && (lower == "game" || lower == "renpy") {
                return true
            }
            if !item.isDirectory {
                if lower == "script_version.txt" || lower.hasSuffix(".rpa") || lower.hasSuffix(".rpy") || lower.hasSuffix(".rpyc") {
                    return true
                }
            }
        }
        return false
    }

    public static func prepareStreamedGame(
        server: SMBServerProfile,
        password: String,
        share: String,
        remoteGamePath: String,
        localGameDir: URL,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) throws -> String {
        let cleanRoot = normalizeRelativePath(remoteGamePath)
        progress?(0.05, "Connecting to \(server.host)/\(share)...")
        let conn = try openConnection(server: server, password: password, share: share)
        defer { csmb_disconnect(conn) }

        let rootItems = try listDirectory(on: conn, path: cleanRoot)
        let hasGameSubdir = rootItems.contains { $0.isDirectory && $0.name.lowercased() == "game" }
        guard looksLikeRenPyGame(items: rootItems) else {
            throw SMBError.remoteNotRenPyGame
        }

        let fm = FileManager.default
        let localScriptGameDir = localGameDir.appendingPathComponent("game", isDirectory: true)
        try fm.createDirectory(at: localScriptGameDir, withIntermediateDirectories: true)

        var manifestEntries: [SMBIndexEntry] = []
        var seenLogicalLower = Set<String>()
        var rpaFiles: [(rpaRelFromGameRoot: String, smbFullRel: String, size: UInt64)] = []
        var coverData: Data?
        var coverRank = Int.max

        func considerCover(_ data: Data?, rank: Int, allowIconSize: Bool) {
            guard let data, rank < coverRank,
                  ArtworkInspector.isUsableArtwork(data, allowIconSize: allowIconSize) else {
                return
            }
            coverData = data
            coverRank = rank
        }

        func joinSMB(_ base: String, _ rel: String) -> String {
            let a = normalizeRelativePath(base)
            let b = normalizeRelativePath(rel)
            if a.isEmpty { return b }
            if b.isEmpty { return a }
            return "\(a)/\(b)"
        }

        // Sync small top-level metadata files used by RenPyVersionDetector.
        if rootItems.contains(where: { !$0.isDirectory && $0.name.lowercased() == "script_version.txt" }) {
            let rel = joinSMB(cleanRoot, "script_version.txt")
            if let data = try? readWholeFile(on: conn, relPath: rel, maxBytes: 4096) {
                try data.write(to: localGameDir.appendingPathComponent("script_version.txt"), options: .atomic)
            }
        }
        if let renpyDirItem = rootItems.first(where: { $0.isDirectory && $0.name.lowercased() == "renpy" }) {
            let renpySub = (try? listDirectory(on: conn, path: renpyDirItem.relativePath)) ?? []
            let versionFiles: [(name: String, maxBytes: Int)] = [
                ("vc_version.py", 16384),
                ("__init__.py", 262_144),
                ("script_version.txt", 4096),
            ]
            for file in versionFiles {
                guard let item = renpySub.first(where: { !$0.isDirectory && $0.name.lowercased() == file.name }),
                      let data = try? readWholeFile(on: conn, relPath: item.relativePath, maxBytes: file.maxBytes) else {
                    continue
                }
                let localRenpyDir = localGameDir.appendingPathComponent("renpy", isDirectory: true)
                try fm.createDirectory(at: localRenpyDir, withIntermediateDirectories: true)
                try data.write(to: localRenpyDir.appendingPathComponent(file.name), options: .atomic)
            }
        }

        // Check root-level splash images (outside game/) as a fallback cover source.
        for item in rootItems where !item.isDirectory && Self.rootSplashNames.contains(item.name.lowercased()) && item.size <= UInt64(Self.maxCoverBytes) {
            let rootRank = 10_000
            if rootRank < coverRank, let data = try? readWholeFile(on: conn, relPath: item.relativePath, maxBytes: Self.maxCoverBytes) {
                considerCover(data, rank: rootRank, allowIconSize: false)
            }
        }

        // Only directory names are read from lib/ and game/cache/; their contents stay on the share.
        var remoteMajor: Int?
        if let libItem = rootItems.first(where: { $0.isDirectory && $0.name.lowercased() == "lib" }),
           let libEntries = try? listDirectory(on: conn, path: libItem.relativePath) {
            remoteMajor = RenPyVersionDetector.majorHint(fromRuntimeEntries: libEntries.map(\.name))
        }

        progress?(0.15, "Scanning remote game directory...")
        let scanSMBRoot: String
        let gameRelPrefix: String
        if hasGameSubdir, let gameDirItem = rootItems.first(where: { $0.isDirectory && $0.name.lowercased() == "game" }) {
            scanSMBRoot = gameDirItem.relativePath
            gameRelPrefix = "\(gameDirItem.name)/"
        } else {
            scanSMBRoot = cleanRoot
            gameRelPrefix = ""
        }

        var collectedLoose: [(logical: String, relFromGameRoot: String, smbFullRel: String, size: UInt64)] = []
        var queue: [(smbPath: String, relSub: String, depth: Int)] = [(scanSMBRoot, "", 0)]
        let skipDirs: Set<String> = ["cache", "saves", "save", ".git", ".hg", "__pycache__"]

        while !queue.isEmpty {
            let current = queue.removeFirst()
            let items = try listDirectory(on: conn, path: current.smbPath)
            for item in items {
                let relInGame = current.relSub.isEmpty ? item.name : "\(current.relSub)/\(item.name)"
                if item.isDirectory {
                    if current.depth == 0 && (item.name.lowercased() == "lib" || item.name.lowercased() == "renpy") {
                        continue
                    }
                    if current.depth == 0 && remoteMajor == nil && item.name.lowercased() == "cache",
                       let cacheEntries = try? listDirectory(on: conn, path: item.relativePath) {
                        remoteMajor = RenPyVersionDetector.majorHint(fromCacheFileNames: cacheEntries.map(\.name))
                    }
                    if skipDirs.contains(item.name.lowercased()) {
                        continue
                    }
                    if current.depth < 8 {
                        queue.append((item.relativePath, relInGame, current.depth + 1))
                    }
                } else {
                    let lower = item.name.lowercased()
                    let relFromGameRoot = "\(gameRelPrefix)\(relInGame)"
                    if lower.hasSuffix(".rpa") {
                        rpaFiles.append((relFromGameRoot, item.relativePath, item.size))
                    } else {
                        collectedLoose.append((relInGame, relFromGameRoot, item.relativePath, item.size))
                    }
                }
            }
        }

        let renpyContentExts: Set<String> = ["rpy", "rpyc", "rpym", "rpymc", "rpyb", "rpe"]
        let hasRenPyContent = !rpaFiles.isEmpty || collectedLoose.contains {
            renpyContentExts.contains(URL(fileURLWithPath: $0.logical).pathExtension.lowercased())
        }
        guard hasRenPyContent else {
            throw SMBError.remoteNotRenPyGame
        }

        let hintURL = localGameDir.appendingPathComponent(RenPyVersionDetector.remoteHintFileName)
        try? fm.removeItem(at: hintURL)
        if let remoteMajor {
            try "\(remoteMajor)\n".write(to: hintURL, atomically: true, encoding: .utf8)
        }

        let totalWork = max(1, collectedLoose.count + rpaFiles.count * 4)
        var doneWork = 0

        for file in collectedLoose {
            doneWork += 1
            let ext = URL(fileURLWithPath: file.logical).pathExtension.lowercased()
            let lowerName = file.logical.lowercased()
            let isScript = Self.scriptExtensions.contains(ext) || lowerName.hasSuffix(".rpe.py")
            let isVersionStamp = lowerName == "script_version.txt" && file.size <= 4096

            if (isScript && file.size <= UInt64(Self.maxSyncedScriptBytes)) || isVersionStamp {
                progress?(0.2 + 0.45 * Double(doneWork) / Double(totalWork), "Syncing script: \(file.logical)")
                let data = try readWholeFile(on: conn, relPath: file.smbFullRel, maxBytes: Self.maxSyncedScriptBytes)
                let dest = try safeResolve(baseDir: localScriptGameDir, relativePath: file.logical)
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: dest, options: .atomic)
                seenLogicalLower.insert(lowerName)
            } else {
                if seenLogicalLower.insert(lowerName).inserted {
                    manifestEntries.append(
                        SMBIndexEntry(
                            logicalPath: file.logical,
                            backing: .loose(smbRelPath: file.relFromGameRoot, size: file.size)
                        )
                    )
                }
                if let cand = Self.coverPriorityByPath[lowerName],
                   cand.rank < coverRank,
                   file.size <= UInt64(Self.maxCoverBytes),
                   let data = try? readWholeFile(on: conn, relPath: file.smbFullRel, maxBytes: Self.maxCoverBytes) {
                    considerCover(data, rank: cand.rank, allowIconSize: cand.allowIconSize)
                }
            }
        }

        // Index remote .rpa archives in reverse alphabetical order so patch archives shadow base archives.
        rpaFiles.sort { $0.rpaRelFromGameRoot > $1.rpaRelFromGameRoot }
        var rpaFullRelByRel: [String: String] = [:]
        var rpaSizeByRel: [String: UInt64] = [:]
        for rpa in rpaFiles {
            rpaFullRelByRel[rpa.rpaRelFromGameRoot] = rpa.smbFullRel
            rpaSizeByRel[rpa.rpaRelFromGameRoot] = rpa.size
            doneWork += 4
            progress?(0.65 + 0.3 * min(1.0, Double(doneWork) / Double(totalWork)), "Indexing \(URL(fileURLWithPath: rpa.rpaRelFromGameRoot).lastPathComponent)...")
            let (_, entries) = try RPAArchive.parseIndex(fileSize: rpa.size) { offset, count in
                try preadSlice(on: conn, relPath: rpa.smbFullRel, offset: offset, count: count)
            }

            let sortedNames = entries.keys.sorted()
            for entryName in sortedNames {
                guard let segments = entries[entryName], !segments.isEmpty else { continue }
                let normLogical = normalizeRelativePath(entryName)
                guard !normLogical.isEmpty else { continue }
                let lowerLogical = normLogical.lowercased()
                let ext = URL(fileURLWithPath: normLogical).pathExtension.lowercased()
                let isScript = Self.scriptExtensions.contains(ext) || lowerLogical.hasSuffix(".rpe.py")
                let totalBytes = segments.reduce(UInt64(0)) { acc, seg in let (sum, ovf) = acc.addingReportingOverflow(seg.length); return ovf ? UInt64.max : sum }

                if isScript && totalBytes <= UInt64(Self.maxExtractedRPAScriptBytes) {
                    let localDest = try safeResolve(baseDir: localScriptGameDir, relativePath: normLogical)
                    if !fm.fileExists(atPath: localDest.path),
                       let scriptData = try? RPAArchive.assembleEntry(segments: segments, fileSize: rpa.size, readSlice: { off, cnt in
                           try preadSlice(on: conn, relPath: rpa.smbFullRel, offset: off, count: cnt)
                       }) {
                        try fm.createDirectory(at: localDest.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try scriptData.write(to: localDest, options: .atomic)
                        seenLogicalLower.insert(lowerLogical)
                    }
                    continue
                }

                if seenLogicalLower.insert(lowerLogical).inserted {
                    manifestEntries.append(
                        SMBIndexEntry(
                            logicalPath: normLogical,
                            backing: .rpa(rpaRelPath: rpa.rpaRelFromGameRoot, segments: segments)
                        )
                    )
                }

                if let cand = Self.coverPriorityByPath[lowerLogical],
                   cand.rank < coverRank,
                   totalBytes <= UInt64(Self.maxCoverBytes),
                   let data = try? RPAArchive.assembleEntry(segments: segments, fileSize: rpa.size, readSlice: { off, cnt in
                       try preadSlice(on: conn, relPath: rpa.smbFullRel, offset: off, count: cnt)
                   }) {
                    considerCover(data, rank: cand.rank, allowIconSize: cand.allowIconSize)
                }
            }
        }

        // Script-driven cover detection & RPA/manifest fallbacks using synced .rpy scripts.
        let scriptCovers = ArtworkInspector.discoverScriptCoverCandidates(inGameDir: localScriptGameDir)
        let manifestByLower = Dictionary(
            manifestEntries.map { (normalizeRelativePath($0.logicalPath).lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let manifestPaths = manifestEntries.map(\.logicalPath)

        func readManifestBytes(_ entry: SMBIndexEntry) -> Data? {
            guard entry.totalSize <= UInt64(Self.maxCoverBytes) else { return nil }
            switch entry.backing {
            case .loose(let smbRelPath, let size):
                guard size <= UInt64(Self.maxCoverBytes) else { return nil }
                return try? readWholeFile(on: conn, relPath: joinSMB(cleanRoot, smbRelPath), maxBytes: Self.maxCoverBytes)
            case .rpa(let rpaRelPath, let segments):
                guard let fullRel = rpaFullRelByRel[rpaRelPath],
                      let archiveSize = rpaSizeByRel[rpaRelPath] else {
                    return nil
                }
                return try? RPAArchive.assembleEntry(segments: segments, fileSize: archiveSize) { off, cnt in
                    try preadSlice(on: conn, relPath: fullRel, offset: off, count: cnt)
                }
            }
        }

        // Priority 0: Script-referenced main menu / splashscreen artwork overrides standard candidates.
        let autoMatches = ArtworkInspector.autoImageMatches(
            forTags: scriptCovers.imageTags,
            availablePaths: manifestPaths
        )
        for candidate in scriptCovers.primaryPaths + autoMatches {
            let key = normalizeRelativePath(candidate).lowercased()
            if let entry = manifestByLower[key],
               let data = readManifestBytes(entry),
               ArtworkInspector.isUsableArtwork(data, allowIconSize: false) {
                considerCover(data, rank: -1, allowIconSize: false)
                break
            }
        }

        // Priority 2: High-signal keyword-matched artwork if no non-icon cover was found.
        if coverData == nil || coverRank >= Self.iconRankThreshold {
            let scored = manifestEntries.compactMap { entry -> (entry: SMBIndexEntry, score: Int)? in
                guard let score = ArtworkInspector.coverFallbackScore(for: entry.logicalPath) else { return nil }
                return (entry, score)
            }.sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.entry.logicalPath.localizedStandardCompare(rhs.entry.logicalPath) == .orderedAscending
            }
            for item in scored.prefix(12) {
                if let data = readManifestBytes(item.entry),
                   ArtworkInspector.isUsableArtwork(data, allowIconSize: false) {
                    considerCover(data, rank: min(coverRank, Self.iconRankThreshold) - 1, allowIconSize: false)
                    break
                }
            }
        }

        // Priority 3: Script config.window_icon if still no cover.
        if coverData == nil {
            for iconPath in scriptCovers.iconPaths {
                let key = normalizeRelativePath(iconPath).lowercased()
                if let entry = manifestByLower[key],
                   let data = readManifestBytes(entry),
                   ArtworkInspector.isUsableArtwork(data, allowIconSize: true) {
                    considerCover(data, rank: Self.iconRankThreshold, allowIconSize: true)
                    break
                }
            }
        }

        // Priority 4: General non-UI images/ fallback if still no cover.
        if coverData == nil {
            var checked = 0
            for entry in manifestEntries where checked < 12 {
                let lower = entry.logicalPath.lowercased()
                guard lower.hasPrefix("images/") else { continue }
                let ext = URL(fileURLWithPath: lower).pathExtension
                guard ["png", "jpg", "jpeg", "webp"].contains(ext) else { continue }
                guard !GalleryAssetClassifier.isLikelyUIPath(entry.logicalPath) else { continue }
                checked += 1
                if let data = readManifestBytes(entry),
                   ArtworkInspector.isUsableArtwork(data, allowIconSize: false) {
                    considerCover(data, rank: Int.max - 1, allowIconSize: false)
                    break
                }
            }
        }

        if let coverData {
            try? coverData.write(to: localGameDir.appendingPathComponent(".renplay_cover.png"), options: .atomic)
        }

        let manifestText = SMBIndexManifest(entries: manifestEntries).serialize()
        let manifestURL = localGameDir.appendingPathComponent(SMBIndexManifest.manifestFileName)
        try manifestText.write(to: manifestURL, atomically: true, encoding: .utf8)
        GalleryIndexCache.invalidate(for: localGameDir)

        progress?(1.0, "Ready to stream")
        return hasGameSubdir ? cleanRoot : (cleanRoot.isEmpty ? "" : cleanRoot)
    }

    /// Picks up to `limit` unique share-relative backing paths (relative to the
    /// game root), preferring `.rpa` archive paths first for fast pre-launch checks.
    public static func sampleBackingPaths(from manifest: SMBIndexManifest, limit: Int = 3) -> [String] {
        guard limit > 0 else { return [] }
        var rpaPaths: [String] = []
        var loosePaths: [String] = []
        var seen = Set<String>()

        for entry in manifest.entries {
            let rel: String
            let isRPA: Bool
            switch entry.backing {
            case .rpa(let rpaRelPath, _):
                rel = normalizeRelativePath(rpaRelPath)
                isRPA = true
            case .loose(let smbRelPath, _):
                rel = normalizeRelativePath(smbRelPath)
                isRPA = false
            }
            guard !rel.isEmpty else { continue }
            let key = rel.lowercased()
            guard seen.insert(key).inserted else { continue }
            if isRPA {
                rpaPaths.append(rel)
                if rpaPaths.count >= limit {
                    return rpaPaths
                }
            } else {
                loosePaths.append(rel)
            }
        }

        var selected = rpaPaths
        for path in loosePaths where selected.count < limit {
            selected.append(path)
        }
        return selected
    }

    public static func verifyRemoteGameAccessible(
        source: SMBGameSource,
        password: String,
        localGameDir: URL
    ) throws {
        let host = source.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let share = source.share.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !share.isEmpty else {
            throw SMBError.invalidConfiguration("SMB host or share name is empty.")
        }

        let manifestURL = localGameDir.appendingPathComponent(SMBIndexManifest.manifestFileName)
        guard let manifestText = try? String(contentsOf: manifestURL, encoding: .utf8) else {
            throw SMBError.missingLocalIndex
        }

        let server = SMBServerProfile(
            id: source.serverID,
            displayName: host,
            host: host,
            port: source.port,
            username: source.username,
            domain: source.domain,
            isGuest: source.isGuest
        )
        let conn = try openConnection(server: server, password: password, share: share)
        defer { csmb_disconnect(conn) }

        let base = normalizeRelativePath(source.remotePath)
        let items: [SMBRemoteItem]
        do {
            items = try listDirectory(on: conn, path: base)
        } catch {
            let msg = error.localizedDescription.lowercased()
            if msg.contains("not found") || msg.contains("no such file") || msg.contains("unmounted") || msg.contains("device") || msg.contains("path") {
                throw SMBError.remotePathMissing(host: host, share: share, path: base)
            }
            throw error
        }

        guard !items.isEmpty, looksLikeRenPyGame(items: items) else {
            throw SMBError.remotePathUnavailableOrEmpty(host: host, share: share, path: base)
        }

        let manifest = SMBIndexManifest.parse(manifestText)
        let samples = sampleBackingPaths(from: manifest, limit: 3)
        for rel in samples {
            if csmb_conn_is_broken(conn) != 0 {
                throw SMBError.connectionFailed("Connection to SMB server was lost.")
            }
            let fullRel = base.isEmpty ? rel : "\(base)/\(rel)"
            var fileSize: UInt64 = 0
            var isDir: Int32 = 0
            var errBuf = [CChar](repeating: 0, count: 512)
            let rc = fullRel.withCString { cPath in
                csmb_conn_stat(conn, cPath, &fileSize, &isDir, &errBuf, errBuf.count)
            }
            if rc < 0 {
                if csmb_conn_is_broken(conn) != 0 {
                    throw SMBError.connectionFailed(decodeError(errBuf, fallback: "Connection to SMB server was lost."))
                }
                throw SMBError.remoteAssetsOutOfSync(missingPath: rel)
            }
            if isDir != 0 || (rel.lowercased().hasSuffix(".rpa") && fileSize == 0) {
                throw SMBError.remoteAssetsOutOfSync(missingPath: rel)
            }
        }
    }

    public static func readManifestEntry(
        _ entry: SMBIndexEntry,
        source: SMBGameSource,
        password: String
    ) throws -> Data {
        let server = SMBServerProfile(
            id: source.serverID,
            displayName: source.host,
            host: source.host,
            port: source.port,
            username: source.username,
            domain: source.domain,
            isGuest: source.isGuest
        )
        let conn = try openConnection(server: server, password: password, share: source.share)
        defer { csmb_disconnect(conn) }

        let base = normalizeRelativePath(source.remotePath)
        func fullSMBPath(_ gameRel: String) -> String {
            base.isEmpty ? normalizeRelativePath(gameRel) : "\(base)/\(normalizeRelativePath(gameRel))"
        }

        switch entry.backing {
        case .loose(let smbRelPath, let size):
            return try readWholeFile(on: conn, relPath: fullSMBPath(smbRelPath), maxBytes: Int(min(size, 64 * 1024 * 1024)))
        case .rpa(let rpaRelPath, let segments):
            let fullRPA = fullSMBPath(rpaRelPath)
            var fileSize: UInt64 = 0
            var isDir: Int32 = 0
            var errBuf = [CChar](repeating: 0, count: 512)
            let rc = fullRPA.withCString { cPath in
                csmb_conn_stat(conn, cPath, &fileSize, &isDir, &errBuf, errBuf.count)
            }
            if rc < 0 {
                throw SMBError.operationFailed(decodeError(errBuf, fallback: "Failed to stat remote RPA archive."))
            }
            return try RPAArchive.assembleEntry(segments: segments, fileSize: fileSize) { off, count in
                try preadSlice(on: conn, relPath: fullRPA, offset: off, count: count)
            }
        }
    }

    public static func downloadFile(
        server: SMBServerProfile,
        password: String,
        share: String,
        remotePath: String,
        to destinationURL: URL,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) throws {
        let conn = try openConnection(server: server, password: password, share: share)
        defer { csmb_disconnect(conn) }

        let clean = normalizeRelativePath(remotePath)
        var fileSize: UInt64 = 0
        var isDir: Int32 = 0
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = clean.withCString { cPath in
            csmb_conn_stat(conn, cPath, &fileSize, &isDir, &errBuf, errBuf.count)
        }
        if rc < 0 {
            throw SMBError.operationFailed(decodeError(errBuf, fallback: "Remote file could not be accessed."))
        }
        guard isDir == 0 else {
            throw SMBError.invalidConfiguration("Selected SMB path is a folder, not a file.")
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = fm.createFile(atPath: destinationURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outHandle.close() }

        let fileName = URL(fileURLWithPath: clean).lastPathComponent
        let chunkSize: UInt64 = 512 * 1024
        var offset: UInt64 = 0
        while offset < fileSize {
            let want = Int(min(chunkSize, fileSize - offset))
            let chunk = try preadSlice(on: conn, relPath: clean, offset: offset, count: want)
            guard !chunk.isEmpty else {
                throw SMBError.operationFailed("Unexpected EOF while downloading \(fileName).")
            }
            try outHandle.write(contentsOf: chunk)
            offset += UInt64(chunk.count)
            progress?(Double(offset) / Double(max(1, fileSize)), "Downloading \(fileName)...")
        }
        progress?(1.0, "Downloaded \(fileName)")
    }

    public static func downloadManifestEntryToFile(
        _ entry: SMBIndexEntry,
        source: SMBGameSource,
        password: String,
        to destinationURL: URL,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) throws {
        let server = SMBServerProfile(
            id: source.serverID,
            displayName: source.host,
            host: source.host,
            port: source.port,
            username: source.username,
            domain: source.domain,
            isGuest: source.isGuest
        )
        let conn = try openConnection(server: server, password: password, share: source.share)
        defer { csmb_disconnect(conn) }

        let base = normalizeRelativePath(source.remotePath)
        func fullSMBPath(_ gameRel: String) -> String {
            base.isEmpty ? normalizeRelativePath(gameRel) : "\(base)/\(normalizeRelativePath(gameRel))"
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = fm.createFile(atPath: destinationURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outHandle.close() }

        let chunkSize: UInt64 = 512 * 1024
        let displayName = URL(fileURLWithPath: entry.logicalPath).lastPathComponent

        switch entry.backing {
        case .loose(let smbRelPath, let expectedSize):
            let remoteRel = fullSMBPath(smbRelPath)
            let total = max(1, expectedSize)
            var offset: UInt64 = 0
            while offset < expectedSize {
                let want = Int(min(chunkSize, expectedSize - offset))
                let chunk = try preadSlice(on: conn, relPath: remoteRel, offset: offset, count: want)
                guard !chunk.isEmpty else {
                    throw SMBError.operationFailed("Unexpected EOF while streaming \(displayName).")
                }
                try outHandle.write(contentsOf: chunk)
                offset += UInt64(chunk.count)
                progress?(Double(offset) / Double(total), "Streaming \(displayName)...")
            }
        case .rpa(let rpaRelPath, let segments):
            let fullRPA = fullSMBPath(rpaRelPath)
            let totalBytes = max(1, entry.totalSize)
            var written: UInt64 = 0
            for seg in segments {
                if !seg.prefix.isEmpty {
                    try outHandle.write(contentsOf: seg.prefix)
                    written += UInt64(seg.prefix.count)
                }
                guard UInt64(seg.prefix.count) <= seg.length else {
                    throw RPAError.corruptIndex
                }
                let bodyLen = seg.length - UInt64(seg.prefix.count)
                var relOffset: UInt64 = 0
                while relOffset < bodyLen {
                    let want = Int(min(chunkSize, bodyLen - relOffset))
                    let chunk = try preadSlice(on: conn, relPath: fullRPA, offset: seg.offset + relOffset, count: want)
                    guard !chunk.isEmpty else {
                        throw SMBError.operationFailed("Unexpected EOF while streaming \(displayName).")
                    }
                    try outHandle.write(contentsOf: chunk)
                    relOffset += UInt64(chunk.count)
                    written += UInt64(chunk.count)
                    progress?(min(1.0, Double(written) / Double(totalBytes)), "Streaming \(displayName)...")
                }
            }
        }
        progress?(1.0, "Ready")
    }

    public static func refreshCover(
        source: SMBGameSource,
        password: String,
        localGameDir: URL
    ) -> SMBCoverRefreshResult {
        let manifestURL = localGameDir.appendingPathComponent(SMBIndexManifest.manifestFileName)
        guard let manifestText = try? String(contentsOf: manifestURL, encoding: .utf8) else {
            return .notFound
        }

        let server = SMBServerProfile(
            id: source.serverID,
            displayName: source.host,
            host: source.host,
            port: source.port,
            username: source.username,
            domain: source.domain,
            isGuest: source.isGuest
        )
        guard let conn = try? openConnection(server: server, password: password, share: source.share) else {
            return .offline
        }
        defer { csmb_disconnect(conn) }

        let base = normalizeRelativePath(source.remotePath)
        func fullSMBPath(_ rel: String) -> String {
            let clean = normalizeRelativePath(rel)
            if base.isEmpty { return clean }
            if clean.isEmpty { return base }
            return "\(base)/\(clean)"
        }

        let manifest = SMBIndexManifest.parse(manifestText)
        let manifestByLower = Dictionary(
            manifest.entries.map { (normalizeRelativePath($0.logicalPath).lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let manifestPaths = manifest.entries.map(\.logicalPath)

        var rpaSizeCache: [String: UInt64] = [:]
        func readEntry(_ entry: SMBIndexEntry) -> Data? {
            guard csmb_conn_is_broken(conn) == 0 else { return nil }
            guard entry.totalSize <= UInt64(Self.maxCoverBytes) else { return nil }
            switch entry.backing {
            case .loose(let smbRelPath, let size):
                guard size <= UInt64(Self.maxCoverBytes) else { return nil }
                return try? readWholeFile(on: conn, relPath: fullSMBPath(smbRelPath), maxBytes: Self.maxCoverBytes)
            case .rpa(let rpaRelPath, let segments):
                let fullRPA = fullSMBPath(rpaRelPath)
                let archiveSize: UInt64
                if let cached = rpaSizeCache[fullRPA] {
                    archiveSize = cached
                } else {
                    var sz: UInt64 = 0
                    var isDir: Int32 = 0
                    var errBuf = [CChar](repeating: 0, count: 512)
                    let rc = fullRPA.withCString { cPath in
                        csmb_conn_stat(conn, cPath, &sz, &isDir, &errBuf, errBuf.count)
                    }
                    guard rc >= 0, isDir == 0, sz > 0 else { return nil }
                    rpaSizeCache[fullRPA] = sz
                    archiveSize = sz
                }
                return try? RPAArchive.assembleEntry(segments: segments, fileSize: archiveSize) { off, count in
                    try preadSlice(on: conn, relPath: fullRPA, offset: off, count: count)
                }
            }
        }

        func commitCover(_ data: Data) -> SMBCoverRefreshResult {
            let dest = localGameDir.appendingPathComponent(".renplay_cover.png")
            if (try? data.write(to: dest, options: .atomic)) != nil {
                return .updated(".renplay_cover.png")
            }
            return .notFound
        }

        // Priority 0: Script-referenced main menu / splashscreen artwork.
        let localScriptGameDir = localGameDir.appendingPathComponent("game", isDirectory: true)
        let scriptCovers = ArtworkInspector.discoverScriptCoverCandidates(inGameDir: localScriptGameDir)
        let autoMatches = ArtworkInspector.autoImageMatches(
            forTags: scriptCovers.imageTags,
            availablePaths: manifestPaths
        )
        for candidate in scriptCovers.primaryPaths + autoMatches {
            let key = normalizeRelativePath(candidate).lowercased()
            if let entry = manifestByLower[key],
               let data = readEntry(entry),
               ArtworkInspector.isUsableArtwork(data, allowIconSize: false) {
                return commitCover(data)
            }
        }

        // Priority 1: Standard Ren'Py cover/splash filenames (game-relative and root-level presplash.*).
        for group in ArtworkInspector.primaryCoverCandidateGroups {
            if csmb_conn_is_broken(conn) != 0 { return .offline }
            if group.isGameRootRelative {
                for rel in group.paths {
                    if let data = try? readWholeFile(on: conn, relPath: fullSMBPath(rel), maxBytes: Self.maxCoverBytes),
                       ArtworkInspector.isUsableArtwork(data, allowIconSize: group.allowIconSize) {
                        return commitCover(data)
                    }
                }
            } else {
                for rel in group.paths {
                    let key = normalizeRelativePath(rel).lowercased()
                    if let entry = manifestByLower[key],
                       let data = readEntry(entry),
                       ArtworkInspector.isUsableArtwork(data, allowIconSize: group.allowIconSize) {
                        return commitCover(data)
                    }
                }
            }
        }

        // Priority 2: Top 12 keyword-matched artwork candidates.
        if csmb_conn_is_broken(conn) != 0 { return .offline }
        let scored = manifest.entries.compactMap { entry -> (entry: SMBIndexEntry, score: Int)? in
            guard let score = ArtworkInspector.coverFallbackScore(for: entry.logicalPath) else { return nil }
            return (entry, score)
        }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.entry.logicalPath.localizedStandardCompare(rhs.entry.logicalPath) == .orderedAscending
        }
        for item in scored.prefix(12) {
            if let data = readEntry(item.entry),
               ArtworkInspector.isUsableArtwork(data, allowIconSize: false) {
                return commitCover(data)
            }
        }

        // Priority 3: Script config.window_icon and standard icon fallbacks.
        for iconPath in scriptCovers.iconPaths + ArtworkInspector.iconCoverCandidatePaths {
            let key = normalizeRelativePath(iconPath).lowercased()
            if let entry = manifestByLower[key],
               let data = readEntry(entry),
               ArtworkInspector.isUsableArtwork(data, allowIconSize: true) {
                return commitCover(data)
            }
        }

        // Priority 4: General non-UI images/ fallback (up to 12 checks).
        var checked = 0
        for entry in manifest.entries where checked < 12 {
            if csmb_conn_is_broken(conn) != 0 { return .offline }
            let lower = entry.logicalPath.lowercased()
            guard lower.hasPrefix("images/") else { continue }
            let ext = URL(fileURLWithPath: lower).pathExtension
            guard ["png", "jpg", "jpeg", "webp"].contains(ext) else { continue }
            guard !GalleryAssetClassifier.isLikelyUIPath(entry.logicalPath) else { continue }
            checked += 1
            if let data = readEntry(entry),
               ArtworkInspector.isUsableArtwork(data, allowIconSize: false) {
                return commitCover(data)
            }
        }

        return .notFound
    }

    fileprivate static func openConnection(
        server: SMBServerProfile,
        password: String,
        share: String
    ) throws -> OpaquePointer {
        var errBuf = [CChar](repeating: 0, count: 512)
        let connOpt = withCredentials(server, password: password) { creds in
            share.withCString { cShare in
                csmb_connect(creds, cShare, &errBuf, errBuf.count)
            }
        }
        guard let conn = connOpt else {
            throw SMBError.connectionFailed(decodeError(errBuf, fallback: "Unable to open SMB share \(share)."))
        }
        return conn
    }

    private static func listDirectory(on conn: OpaquePointer, path: String) throws -> [SMBRemoteItem] {
        let clean = normalizeRelativePath(path)
        var list = csmb_dir_list_t()
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = clean.withCString { cPath in
            csmb_conn_list_dir(conn, cPath, &list, &errBuf, errBuf.count)
        }
        defer { csmb_free_dir_list(&list) }
        if rc < 0 {
            throw SMBError.operationFailed(decodeError(errBuf, fallback: "Failed to read remote directory."))
        }

        var result: [SMBRemoteItem] = []
        result.reserveCapacity(list.count)
        if let base = list.items {
            for idx in 0..<list.count {
                let raw = base[idx]
                guard let cName = raw.name else { continue }
                let name = String(cString: cName)
                if name.isEmpty || name == "." || name == ".." { continue }
                let rel = clean.isEmpty ? name : "\(clean)/\(name)"
                let mtime: Date? = raw.mtime > 0 ? Date(timeIntervalSince1970: TimeInterval(raw.mtime)) : nil
                result.append(
                    SMBRemoteItem(
                        name: name,
                        relativePath: rel,
                        isDirectory: raw.is_dir != 0,
                        size: raw.size,
                        modifiedAt: mtime
                    )
                )
            }
        }
        return result.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    fileprivate static func readWholeFile(on conn: OpaquePointer, relPath: String, maxBytes: Int) throws -> Data {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen = 0
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = relPath.withCString { cPath in
            csmb_conn_read_file(conn, cPath, maxBytes, &outPtr, &outLen, &errBuf, errBuf.count)
        }
        defer { csmb_free_buffer(outPtr) }
        if rc < 0 {
            throw SMBError.operationFailed(decodeError(errBuf, fallback: "Failed reading remote file \(relPath)."))
        }
        guard let outPtr, outLen > 0 else {
            return Data()
        }
        return Data(bytes: outPtr, count: outLen)
    }

    fileprivate static func preadSlice(
        on conn: OpaquePointer,
        relPath: String,
        offset: UInt64,
        count: Int
    ) throws -> Data {
        if count <= 0 { return Data() }
        var buf = Data(count: count)
        var errBuf = [CChar](repeating: 0, count: 512)
        let got: Int = buf.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return -1 }
            return relPath.withCString { cPath in
                csmb_conn_pread(conn, cPath, offset, base, count, &errBuf, errBuf.count)
            }
        }
        if got < 0 {
            throw SMBError.operationFailed(decodeError(errBuf, fallback: "Failed reading remote slice from \(relPath)."))
        }
        if got < count {
            buf.removeSubrange(got..<count)
        }
        return buf
    }

    private static func safeResolve(baseDir: URL, relativePath: String) throws -> URL {
        let components = normalizeRelativePath(relativePath)
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        if components.contains(".") || components.contains("..") || components.isEmpty {
            throw SMBError.pathTraversal(relativePath)
        }
        var target = baseDir
        for comp in components {
            target = target.appendingPathComponent(comp, isDirectory: false)
        }
        return target
    }

    public static func normalizeRelativePath(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .joined(separator: "/")
    }

    private static func withCredentials<T>(
        _ server: SMBServerProfile,
        password: String,
        body: (UnsafePointer<csmb_credentials_t>) throws -> T
    ) rethrows -> T {
        let port = Int32(server.port > 0 && server.port <= 65535 ? server.port : 445)
        let guestFlag: Int32 = server.isGuest ? 1 : 0
        return try server.host.withCString { cHost in
            try server.username.withCString { cUser in
                try password.withCString { cPass in
                    try server.domain.withCString { cDomain in
                        var creds = csmb_credentials_t(
                            host: cHost,
                            port: port,
                            username: cUser,
                            password: cPass,
                            domain: cDomain,
                            is_guest: guestFlag
                        )
                        return try body(&creds)
                    }
                }
            }
        }
    }

    fileprivate static func decodeError(_ buf: [CChar], fallback: String) -> String {
        let bytes = buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        let s = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? fallback : s
    }
}

/// Reusable, thread-safe single-connection SMB reader with an offline circuit breaker.
/// Prevents gallery thumbnail storms from opening dozens of parallel TCP connections
/// or hanging repeatedly when the server is down or a shared drive is unmounted.
public final class SMBPooledReader: @unchecked Sendable {
    private struct BlockKey: Hashable {
        let relPath: String
        let blockOffset: UInt64
    }

    private struct BlockEntry {
        let data: Data
        var lastUsed: UInt64
    }

    private static let readAheadBlockSize: UInt64 = 512 * 1024
    private static let maxCachedBlocks = 4

    public let source: SMBGameSource
    private let password: String
    private let offlineCooldown: TimeInterval
    private let lock = NSLock()
    private var conn: OpaquePointer?
    private var offlineUntil: Date?
    private var lastOfflineReason: String?
    private var blockCache: [BlockKey: BlockEntry] = [:]
    private var blockTick: UInt64 = 0

    public init(
        source: SMBGameSource,
        password: String,
        offlineCooldown: TimeInterval = 6
    ) {
        self.source = source
        self.password = password
        self.offlineCooldown = offlineCooldown
    }

    deinit {
        close()
    }

    public var currentOfflineMessage: String? {
        lock.lock()
        defer { lock.unlock() }
        guard let until = offlineUntil, until > Date() else {
            return nil
        }
        return lastOfflineReason ?? "SMB share is currently unavailable."
    }

    public func resetOfflineState() {
        lock.lock()
        defer { lock.unlock() }
        offlineUntil = nil
        lastOfflineReason = nil
    }

    public func close() {
        lock.lock()
        let active = conn
        conn = nil
        blockCache.removeAll()
        lock.unlock()
        if let active {
            csmb_disconnect(active)
        }
    }

    public func tripOffline(reason: String) {
        lock.lock()
        let active = conn
        conn = nil
        blockCache.removeAll()
        offlineUntil = Date().addingTimeInterval(offlineCooldown)
        lastOfflineReason = reason
        lock.unlock()
        if let active {
            csmb_disconnect(active)
        }
    }

    public func readManifestEntry(_ entry: SMBIndexEntry) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        let base = SMBClient.normalizeRelativePath(source.remotePath)
        func fullSMBPath(_ gameRel: String) -> String {
            let clean = SMBClient.normalizeRelativePath(gameRel)
            return base.isEmpty ? clean : "\(base)/\(clean)"
        }

        for attempt in 0..<2 {
            let activeConn = try acquireConnectionLocked()
            do {
                switch entry.backing {
                case .loose(let smbRelPath, let size):
                    return try SMBClient.readWholeFile(
                        on: activeConn,
                        relPath: fullSMBPath(smbRelPath),
                        maxBytes: Int(min(size, 64 * 1024 * 1024))
                    )
                case .rpa(let rpaRelPath, let segments):
                    let fullRPA = fullSMBPath(rpaRelPath)
                    var fileSize: UInt64 = 0
                    var isDir: Int32 = 0
                    var errBuf = [CChar](repeating: 0, count: 512)
                    let rc = fullRPA.withCString { cPath in
                        csmb_conn_stat(activeConn, cPath, &fileSize, &isDir, &errBuf, errBuf.count)
                    }
                    if rc < 0 {
                        throw SMBError.operationFailed(SMBClient.decodeError(errBuf, fallback: "Failed to stat remote RPA archive."))
                    }
                    return try RPAArchive.assembleEntry(segments: segments, fileSize: fileSize) { off, count in
                        try readCachedSliceLocked(conn: activeConn, relPath: fullRPA, offset: off, count: count)
                    }
                }
            } catch {
                if attempt == 0 && isTransientError(error, conn: activeConn) {
                    resetStaleConnectionLocked(activeConn)
                    continue
                }
                handleErrorLocked(error, conn: activeConn)
                throw error
            }
        }
        throw SMBError.connectionFailed(lastOfflineReason ?? "SMB share is currently unavailable.")
    }

    public func readManifestEntryRange(_ entry: SMBIndexEntry, offset: UInt64, count: Int) throws -> Data {
        guard count > 0, offset < entry.totalSize else {
            return Data()
        }
        lock.lock()
        defer { lock.unlock() }

        let base = SMBClient.normalizeRelativePath(source.remotePath)
        func fullSMBPath(_ gameRel: String) -> String {
            let clean = SMBClient.normalizeRelativePath(gameRel)
            return base.isEmpty ? clean : "\(base)/\(clean)"
        }

        for attempt in 0..<2 {
            let activeConn = try acquireConnectionLocked()
            do {
                switch entry.backing {
                case .loose(let smbRelPath, let expectedSize):
                    let remain = expectedSize > offset ? expectedSize - offset : 0
                    let want = Int(min(UInt64(count), remain))
                    guard want > 0 else { return Data() }
                    return try readCachedSliceLocked(
                        conn: activeConn,
                        relPath: fullSMBPath(smbRelPath),
                        offset: offset,
                        count: want
                    )
                case .rpa(let rpaRelPath, let segments):
                    let fullRPA = fullSMBPath(rpaRelPath)
                    return try RPAArchive.readRange(segments: segments, offset: offset, count: count) { off, len in
                        try readCachedSliceLocked(conn: activeConn, relPath: fullRPA, offset: off, count: len)
                    }
                }
            } catch {
                if attempt == 0 && isTransientError(error, conn: activeConn) {
                    resetStaleConnectionLocked(activeConn)
                    continue
                }
                handleErrorLocked(error, conn: activeConn)
                throw error
            }
        }
        throw SMBError.connectionFailed(lastOfflineReason ?? "SMB share is currently unavailable.")
    }

    private func readCachedSliceLocked(
        conn activeConn: OpaquePointer,
        relPath: String,
        offset: UInt64,
        count: Int
    ) throws -> Data {
        guard count > 0 else { return Data() }
        let blockSize = Self.readAheadBlockSize
        if UInt64(count) >= blockSize {
            return try SMBClient.preadSlice(on: activeConn, relPath: relPath, offset: offset, count: count)
        }

        var output = Data()
        output.reserveCapacity(count)
        var curOffset = offset
        var remaining = count

        while remaining > 0 {
            let blockOffset = (curOffset / blockSize) * blockSize
            let key = BlockKey(relPath: relPath, blockOffset: blockOffset)
            let blockData: Data
            if var cached = blockCache[key] {
                blockTick &+= 1
                cached.lastUsed = blockTick
                blockCache[key] = cached
                blockData = cached.data
            } else {
                let fetched = try SMBClient.preadSlice(
                    on: activeConn,
                    relPath: relPath,
                    offset: blockOffset,
                    count: Int(blockSize)
                )
                if blockCache.count >= Self.maxCachedBlocks,
                   let victim = blockCache.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
                    blockCache.removeValue(forKey: victim)
                }
                blockTick &+= 1
                blockCache[key] = BlockEntry(data: fetched, lastUsed: blockTick)
                blockData = fetched
            }

            let inBlock = Int(curOffset - blockOffset)
            guard inBlock < blockData.count else { break }
            let avail = blockData.count - inBlock
            let take = min(remaining, avail)
            output.append(blockData.subdata(in: inBlock..<(inBlock + take)))
            curOffset += UInt64(take)
            remaining -= take
            if UInt64(blockData.count) < blockSize {
                break
            }
        }

        return output
    }

    private func isTransientError(_ error: Error, conn activeConn: OpaquePointer) -> Bool {
        let msg = error.localizedDescription.lowercased()
        let isDefinitive = msg.contains("not found") || msg.contains("no such file")
            || msg.contains("unmounted") || msg.contains("authentication")
            || msg.contains("access denied") || msg.contains("permission")
            || msg.contains("not a directory") || msg.contains("invalid")
        if isDefinitive {
            return false
        }
        if csmb_conn_is_broken(activeConn) != 0 {
            return true
        }
        return msg.contains("timed out") || msg.contains("reset") || msg.contains("lost")
            || msg.contains("broken") || msg.contains("pipe") || msg.contains("unreachable")
    }

    private func resetStaleConnectionLocked(_ activeConn: OpaquePointer) {
        if conn == activeConn {
            conn = nil
        }
        blockCache.removeAll()
        csmb_disconnect(activeConn)
    }

    public func downloadManifestEntry(
        _ entry: SMBIndexEntry,
        to destinationURL: URL,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) throws {
        lock.lock()
        defer { lock.unlock() }

        let activeConn = try acquireConnectionLocked()
        let base = SMBClient.normalizeRelativePath(source.remotePath)
        func fullSMBPath(_ gameRel: String) -> String {
            let clean = SMBClient.normalizeRelativePath(gameRel)
            return base.isEmpty ? clean : "\(base)/\(clean)"
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = fm.createFile(atPath: destinationURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outHandle.close() }

        let chunkSize: UInt64 = 512 * 1024
        let displayName = URL(fileURLWithPath: entry.logicalPath).lastPathComponent

        do {
            switch entry.backing {
            case .loose(let smbRelPath, let expectedSize):
                let remoteRel = fullSMBPath(smbRelPath)
                let total = max(1, expectedSize)
                var offset: UInt64 = 0
                while offset < expectedSize {
                    let want = Int(min(chunkSize, expectedSize - offset))
                    let chunk = try SMBClient.preadSlice(on: activeConn, relPath: remoteRel, offset: offset, count: want)
                    guard !chunk.isEmpty else {
                        throw SMBError.operationFailed("Unexpected EOF while streaming \(displayName).")
                    }
                    try outHandle.write(contentsOf: chunk)
                    offset += UInt64(chunk.count)
                    progress?(Double(offset) / Double(total), "Streaming \(displayName)...")
                }
            case .rpa(let rpaRelPath, let segments):
                let fullRPA = fullSMBPath(rpaRelPath)
                let totalBytes = max(1, entry.totalSize)
                var written: UInt64 = 0
                for seg in segments {
                    if !seg.prefix.isEmpty {
                        try outHandle.write(contentsOf: seg.prefix)
                        written += UInt64(seg.prefix.count)
                    }
                    guard UInt64(seg.prefix.count) <= seg.length else {
                        throw RPAError.corruptIndex
                    }
                    let bodyLen = seg.length - UInt64(seg.prefix.count)
                    var relOffset: UInt64 = 0
                    while relOffset < bodyLen {
                        let want = Int(min(chunkSize, bodyLen - relOffset))
                        let chunk = try SMBClient.preadSlice(on: activeConn, relPath: fullRPA, offset: seg.offset + relOffset, count: want)
                        guard !chunk.isEmpty else {
                            throw SMBError.operationFailed("Unexpected EOF while streaming \(displayName).")
                        }
                        try outHandle.write(contentsOf: chunk)
                        relOffset += UInt64(chunk.count)
                        written += UInt64(chunk.count)
                        progress?(min(1.0, Double(written) / Double(totalBytes)), "Streaming \(displayName)...")
                    }
                }
            }
            progress?(1.0, "Ready")
        } catch {
            handleErrorLocked(error, conn: activeConn)
            throw error
        }
    }

    private func acquireConnectionLocked() throws -> OpaquePointer {
        if let until = offlineUntil, until > Date() {
            throw SMBError.connectionFailed(lastOfflineReason ?? "SMB share is currently unavailable.")
        }
        offlineUntil = nil
        lastOfflineReason = nil

        if let existing = conn, csmb_conn_is_broken(existing) == 0 {
            return existing
        }
        if let stale = conn {
            conn = nil
            blockCache.removeAll()
            csmb_disconnect(stale)
        }

        let host = source.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let share = source.share.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !share.isEmpty else {
            let reason = "SMB host or share name is empty."
            offlineUntil = Date().addingTimeInterval(offlineCooldown)
            lastOfflineReason = reason
            throw SMBError.invalidConfiguration(reason)
        }

        let server = SMBServerProfile(
            id: source.serverID,
            displayName: host,
            host: host,
            port: source.port,
            username: source.username,
            domain: source.domain,
            isGuest: source.isGuest
        )
        do {
            let opened = try SMBClient.openConnection(server: server, password: password, share: share)
            conn = opened
            return opened
        } catch {
            offlineUntil = Date().addingTimeInterval(offlineCooldown)
            lastOfflineReason = error.localizedDescription
            throw error
        }
    }

    private func handleErrorLocked(_ error: Error, conn activeConn: OpaquePointer) {
        let broken = csmb_conn_is_broken(activeConn) != 0
        let msg = error.localizedDescription.lowercased()
        let shareGone = msg.contains("share") && (msg.contains("disconnect") || msg.contains("not found"))
        let driveGone = msg.contains("unmounted") || msg.contains("device") || msg.contains("timed out")
            || msg.contains("unreachable") || msg.contains("lost") || msg.contains("reset")
            || msg.contains("refused")

        if broken || shareGone || driveGone {
            if conn == activeConn {
                conn = nil
            }
            blockCache.removeAll()
            csmb_disconnect(activeConn)
            offlineUntil = Date().addingTimeInterval(offlineCooldown)
            lastOfflineReason = error.localizedDescription
        }
    }
}
