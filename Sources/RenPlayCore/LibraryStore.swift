// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum SaveRetentionError: Error, LocalizedError, Sendable {
    case invalidIdentifier(String)
    case attachedToGame(String)
    case folderAlreadyExists(String)
    case folderNotFound(String)
    case gameNotFound

    public var errorDescription: String? {
        switch self {
        case .invalidIdentifier(let id):
            return "Invalid folder name: \(id)"
        case .attachedToGame(let id):
            return "Save folder \(id) belongs to a game that is still in the library."
        case .folderAlreadyExists(let name):
            return "A folder named \(name) already exists."
        case .folderNotFound(let name):
            return "Save folder \(name) could not be found."
        case .gameNotFound:
            return "The selected game is no longer in the library."
        }
    }
}

public enum DemoInstallError: Error, LocalizedError, Sendable {
    case alreadyInstalled(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyInstalled(let name):
            return "Demo game '\(name)' is already in your library."
        }
    }
}

public enum GameImportError: Error, LocalizedError, Equatable, Sendable {
    case notARenPyGame(String)

    public var errorDescription: String? {
        switch self {
        case .notARenPyGame(let name):
            return "'\(name)' does not appear to be a Ren'Py game (no .rpy, .rpyc, or .rpa game files found)."
        }
    }
}

public struct ArtworkRefreshSummary: Sendable, Equatable {
    public let totalGames: Int
    public let updatedCount: Int
    public let smbOfflineCount: Int

    public init(totalGames: Int, updatedCount: Int, smbOfflineCount: Int) {
        self.totalGames = totalGames
        self.updatedCount = updatedCount
        self.smbOfflineCount = smbOfflineCount
    }
}

public struct MetadataRefreshSummary: Sendable, Equatable {
    public let totalGames: Int
    public let titlesUpdated: Int
    public let versionsUpdated: Int
    public let enginesUpdated: Int

    public init(totalGames: Int, titlesUpdated: Int, versionsUpdated: Int, enginesUpdated: Int) {
        self.totalGames = totalGames
        self.titlesUpdated = titlesUpdated
        self.versionsUpdated = versionsUpdated
        self.enginesUpdated = enginesUpdated
    }
}

public enum CustomArtworkKind: Sendable {
    case cover
    case hero

    var fileName: String {
        switch self {
        case .cover: return ".renplay_custom_cover.png"
        case .hero: return ".renplay_custom_hero.png"
        }
    }
}

public final class LibraryStore: @unchecked Sendable {
    public let rootDir: URL
    public let gamesDir: URL
    public let savesDir: URL
    public let backupsDir: URL
    public let logsDir: URL
    public let importDropzoneDir: URL
    public let exportsDir: URL
    public var multipersistentDir: URL { savesDir.appendingPathComponent("_multipersistent", isDirectory: true) }
    private let libraryFileURL: URL
    private let settingsFileURL: URL
    private let smbServersFileURL: URL
    public let credentialStore: SMBCredentialStore

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init(rootDir: URL) {
        self.rootDir = rootDir
        self.gamesDir = rootDir.appendingPathComponent("Games", isDirectory: true)
        self.savesDir = rootDir.appendingPathComponent("Saves", isDirectory: true)
        self.backupsDir = rootDir.appendingPathComponent("Backups", isDirectory: true)
        self.logsDir = rootDir.appendingPathComponent("Logs", isDirectory: true)
        self.importDropzoneDir = rootDir.appendingPathComponent("Import", isDirectory: true)
        self.exportsDir = rootDir.appendingPathComponent("Exports", isDirectory: true)
        self.libraryFileURL = rootDir.appendingPathComponent("library.json")
        self.settingsFileURL = rootDir.appendingPathComponent("settings.json")
        self.smbServersFileURL = rootDir.appendingPathComponent("smb_servers.json")
        let credDir: URL
        #if os(iOS)
        credDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("RenPlay", isDirectory: true) ?? rootDir
        #else
        credDir = rootDir
        #endif
        self.credentialStore = SMBCredentialStore(storageDir: credDir)
        ensureDirectories()
    }

    public func ensureDirectories() {
        let fm = FileManager.default
        for dir in [rootDir, gamesDir, savesDir, multipersistentDir, backupsDir, logsDir, importDropzoneDir, exportsDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    // Create a visible folder and readme under Documents so iOS Files exposes RenPlay immediately.
    public func seedVisibleDocumentsFolderIfNeeded(documentsDir: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: documentsDir.appendingPathComponent("Import", isDirectory: true), withIntermediateDirectories: true)
        try? fm.createDirectory(at: documentsDir.appendingPathComponent("Screenshots", isDirectory: true), withIntermediateDirectories: true)
        let readmeURL = documentsDir.appendingPathComponent("HOW_TO_IMPORT.txt")
        if !fm.fileExists(atPath: readmeURL.path) {
            let instructions = """
            RenPlay Import & File Access
            ----------------------------
            Drop .zip, .7z, .rar, .apk, .ipa, .tar.gz, .tar.xz, .tar.zst, .tar.bz2 archives or unpacked Ren'Py game folders into:
            - Documents/Import/
            - Documents/ (this folder)
            - Documents/RenPlay/Import/

            Then return to RenPlay or tap Import > Scan Import Folder.
            Screenshots saved to Documents are stored in Documents/Screenshots/.
            Exported save archives are saved under Documents/RenPlay/Exports/.
            """
            try? instructions.write(to: readmeURL, atomically: true, encoding: .utf8)
        }
    }

    public func screenshotDirectory(for game: GameEntry, documentsDir: URL) -> URL {
        documentsDir
            .appendingPathComponent("Screenshots", isDirectory: true)
            .appendingPathComponent(game.folderName, isDirectory: true)
    }

    public func clearScreenshots(in documentsDir: URL) throws {
        let screenshotsRoot = documentsDir.appendingPathComponent("Screenshots", isDirectory: true)
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: screenshotsRoot, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            try? fm.removeItem(at: item)
        }
    }

    public func gameDirectory(for game: GameEntry) -> URL {
        gamesDir.appendingPathComponent(game.folderName, isDirectory: true)
    }

    public func saveDirectory(for game: GameEntry) -> URL {
        saveDirectory(forIdentifier: game.saveIdentifier ?? game.id.uuidString)
    }

    public func backupDirectory(for game: GameEntry) -> URL {
        backupDirectory(forIdentifier: game.saveIdentifier ?? game.id.uuidString)
    }

    public func saveDirectory(forIdentifier identifier: String) -> URL {
        savesDir.appendingPathComponent(identifier, isDirectory: true)
    }

    public func backupDirectory(forIdentifier identifier: String) -> URL {
        backupsDir.appendingPathComponent(identifier, isDirectory: true)
    }

    public func logDirectory(for game: GameEntry) -> URL {
        logsDir.appendingPathComponent(game.id.uuidString, isDirectory: true)
    }

    public func loadSettings() -> AppSettings {
        guard let data = try? Data(contentsOf: settingsFileURL) else {
            return AppSettings()
        }
        do {
            return try decoder.decode(AppSettings.self, from: data)
        } catch {
            preserveCorruptFileIfNeeded(at: settingsFileURL, data: data)
            return AppSettings()
        }
    }

    public func saveSettings(_ settings: AppSettings) throws {
        ensureDirectories()
        let data = try encoder.encode(settings)
        try data.write(to: settingsFileURL, options: .atomic)
    }

    public func loadGames() -> [GameEntry] {
        guard let data = try? Data(contentsOf: libraryFileURL) else {
            return []
        }
        do {
            return try decoder.decode([GameEntry].self, from: data)
        } catch {
            preserveCorruptFileIfNeeded(at: libraryFileURL, data: data)
            return []
        }
    }

    public func saveGames(_ games: [GameEntry]) throws {
        ensureDirectories()
        let data = try encoder.encode(games)
        try data.write(to: libraryFileURL, options: .atomic)
    }

    public func loadSMBServers() -> [SMBServerProfile] {
        guard let data = try? Data(contentsOf: smbServersFileURL) else {
            return []
        }
        do {
            return try decoder.decode([SMBServerProfile].self, from: data)
        } catch {
            preserveCorruptFileIfNeeded(at: smbServersFileURL, data: data)
            return []
        }
    }

    private func preserveCorruptFileIfNeeded(at url: URL, data: Data) {
        guard !data.isEmpty else { return }
        let backupURL = url.appendingPathExtension("corrupt")
        if !FileManager.default.fileExists(atPath: backupURL.path) {
            try? data.write(to: backupURL, options: .atomic)
        }
    }

    public func saveSMBServers(_ servers: [SMBServerProfile]) throws {
        ensureDirectories()
        let data = try encoder.encode(servers)
        try data.write(to: smbServersFileURL, options: .atomic)
    }

    @discardableResult
    public func upsertSMBServer(_ server: SMBServerProfile, password: String) throws -> [SMBServerProfile] {
        var servers = loadSMBServers()
        let isEditingExisting: Bool
        if let idx = servers.firstIndex(where: { $0.id == server.id }) {
            servers[idx] = server
            isEditingExisting = true
        } else {
            servers.append(server)
            isEditingExisting = false
        }
        try saveSMBServers(servers)
        credentialStore.setPassword(password, forServerID: server.id)

        if isEditingExisting {
            var games = loadGames()
            var changed = false
            for idx in games.indices {
                guard var src = games[idx].remoteSource,
                      src.serverID == server.id,
                      !src.hasCustomAddress else {
                    continue
                }
                src.host = server.host
                src.port = server.port
                if src.credentialID == nil {
                    src.username = server.username
                    src.domain = server.domain
                    src.isGuest = server.isGuest
                }
                games[idx].remoteSource = src
                changed = true
            }
            if changed {
                try saveGames(games)
            }
        }
        return servers
    }

    public func deleteSMBServer(_ server: SMBServerProfile) throws -> [SMBServerProfile] {
        var servers = loadSMBServers()
        servers.removeAll { $0.id == server.id }
        try saveSMBServers(servers)
        credentialStore.deletePassword(forServerID: server.id)
        return servers
    }

    public func smbPassword(for serverID: UUID) -> String {
        credentialStore.password(forServerID: serverID)
    }

    public func smbPassword(for source: SMBGameSource) -> String {
        credentialStore.password(forServerID: source.credentialID ?? source.serverID)
    }

    @discardableResult
    public func updateGameSMBSource(
        _ gameID: UUID,
        source: SMBGameSource,
        customPassword: String? = nil
    ) throws -> [GameEntry] {
        var games = loadGames()
        guard let idx = games.firstIndex(where: { $0.id == gameID }) else {
            throw SMBError.invalidConfiguration("Selected game could not be found in the library.")
        }
        let previousCredID = games[idx].remoteSource?.credentialID
        var updatedSource = source
        updatedSource.remotePath = SMBClient.normalizeRelativePath(source.remotePath)
        updatedSource.host = source.host.trimmingCharacters(in: .whitespacesAndNewlines)
        updatedSource.share = source.share.trimmingCharacters(in: .whitespacesAndNewlines)
        updatedSource.port = (1...65535).contains(source.port) ? source.port : 445

        if let customPassword {
            let credID = updatedSource.credentialID ?? UUID()
            updatedSource.credentialID = credID
            credentialStore.setPassword(customPassword, forServerID: credID)
        } else if updatedSource.credentialID == nil,
                  let oldCredID = previousCredID {
            let stillReferenced = games.contains { $0.id != gameID && $0.remoteSource?.credentialID == oldCredID }
            if !stillReferenced {
                credentialStore.deletePassword(forServerID: oldCredID)
            }
        }

        games[idx].remoteSource = updatedSource
        try saveGames(games)
        return games
    }

    public func importRemoteSMBGame(
        server: SMBServerProfile,
        password: String,
        share: String,
        remotePath: String,
        preferredName: String? = nil,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) throws -> GameEntry {
        ensureDirectories()
        let cleanRemote = SMBClient.normalizeRelativePath(remotePath)
        let fallbackName = cleanRemote.split(separator: "/").last.map(String.init) ?? share
        let rawTitle = preferredName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? preferredName!.trimmingCharacters(in: .whitespacesAndNewlines)
            : fallbackName
        let folderName = uniqueFolderName(base: sanitizeFolderName(rawTitle))
        let localDir = gamesDir.appendingPathComponent(folderName, isDirectory: true)

        do {
            let normalizedRoot = try SMBClient.prepareStreamedGame(
                server: server,
                password: password,
                share: share,
                remoteGamePath: cleanRemote,
                localGameDir: localDir,
                progress: progress
            )
            let detected = RenPyVersionDetector.detectVersion(in: localDir)
            let gameVer = RenPyVersionDetector.parseGameVersion(
                in: localDir,
                fallbackName: URL(fileURLWithPath: normalizedRoot).lastPathComponent
            )
            let cover = extractCoverIfNeeded(in: localDir)
            let totalSize = computeGameSizeBytes(in: localDir, isRemote: true)
            let source = SMBGameSource(
                serverID: server.id,
                host: server.host,
                port: server.port,
                share: share,
                remotePath: normalizedRoot,
                username: server.username,
                domain: server.domain,
                isGuest: server.isGuest,
                lastSyncedAt: Date()
            )
            let displayTitle = RenPyVersionDetector.parseGameName(in: localDir) ?? rawTitle
            var entry = GameEntry(
                displayName: displayTitle,
                folderName: folderName,
                detectedEngineVersion: detected?.libraryLabel,
                coverRelativePath: cover,
                remoteSource: source,
                gameVersion: gameVer,
                sizeBytes: totalSize
            )
            var games = loadGames()
            adoptKeptSaves(for: &entry, gameRoot: localDir, existing: games)
            games.append(entry)
            try saveGames(games)
            return entry
        } catch {
            try? FileManager.default.removeItem(at: localDir)
            throw error
        }
    }

    public func refreshRemoteSMBGame(
        _ game: GameEntry,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) throws -> GameEntry {
        guard let source = game.remoteSource else {
            throw SMBError.invalidConfiguration("Selected game is not configured for SMB streaming.")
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
        let password = smbPassword(for: source)
        let localDir = gameDirectory(for: game)
        let normalizedRoot = try SMBClient.prepareStreamedGame(
            server: server,
            password: password,
            share: source.share,
            remoteGamePath: source.remotePath,
            localGameDir: localDir,
            progress: progress
        )
        let detected = RenPyVersionDetector.detectVersion(in: localDir)
        let cover = extractCoverIfNeeded(in: localDir)

        var updated = game
        updated.detectedEngineVersion = detected?.libraryLabel
        if updated.gameVersion == nil {
            updated.gameVersion = RenPyVersionDetector.parseGameVersion(
                in: localDir,
                fallbackName: URL(fileURLWithPath: normalizedRoot).lastPathComponent
            )
        }
        updated.sizeBytes = computeGameSizeBytes(in: localDir, isRemote: true)
        updated.coverRelativePath = cover
        updated.remoteSource = SMBGameSource(
            serverID: source.serverID,
            host: source.host,
            port: source.port,
            share: source.share,
            remotePath: normalizedRoot,
            username: source.username,
            domain: source.domain,
            isGuest: source.isGuest,
            lastSyncedAt: Date(),
            hasCustomAddress: source.hasCustomAddress,
            credentialID: source.credentialID
        )
        var games = loadGames()
        if let idx = games.firstIndex(where: { $0.id == game.id }) {
            games[idx] = updated
            try saveGames(games)
        }
        return updated
    }

    // Reconcile library.json against Games/ so folders dropped via Files app are auto-discovered.
    public func syncWithDisk() throws -> [GameEntry] {
        ensureDirectories()
        let fm = FileManager.default
        var games = loadGames()

        let existingFolders = Set(games.map(\.folderName))
        let diskDirs = (try? fm.contentsOfDirectory(at: gamesDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []

        var presentFolderNames = Set<String>()
        for dir in diskDirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let folder = dir.lastPathComponent
            presentFolderNames.insert(folder)

            if !existingFolders.contains(folder) {
                guard Self.isValidRenPyGame(at: dir) else { continue }
                let detected = RenPyVersionDetector.detectVersion(in: dir)
                let gameVer = RenPyVersionDetector.parseGameVersion(in: dir, fallbackName: dir.lastPathComponent)
                let cover = extractCoverIfNeeded(in: dir)
                let size = computeGameSizeBytes(in: dir, isRemote: false)
                let displayTitle = RenPyVersionDetector.parseGameName(in: dir) ?? folder
                var entry = GameEntry(
                    displayName: displayTitle,
                    folderName: folder,
                    detectedEngineVersion: detected?.libraryLabel,
                    coverRelativePath: cover,
                    gameVersion: gameVer,
                    sizeBytes: size
                )
                adoptKeptSaves(for: &entry, gameRoot: dir, existing: games)
                games.append(entry)
            }
        }

        for idx in games.indices where presentFolderNames.contains(games[idx].folderName) {
            let gDir = gameDirectory(for: games[idx])
            if games[idx].detectedEngineVersion == nil {
                games[idx].detectedEngineVersion = RenPyVersionDetector.detectVersion(in: gDir)?.libraryLabel
            }
            if games[idx].gameVersion == nil {
                games[idx].gameVersion = RenPyVersionDetector.parseGameVersion(in: gDir, fallbackName: gDir.lastPathComponent)
            }
            if games[idx].sizeBytes == nil {
                games[idx].sizeBytes = computeGameSizeBytes(in: gDir, isRemote: games[idx].remoteSource != nil)
            }
            let coverNeedsRefresh: Bool
            if let rel = games[idx].coverRelativePath {
                let coverURL = gDir.appendingPathComponent(rel)
                coverNeedsRefresh = !fm.fileExists(atPath: coverURL.path)
            } else {
                coverNeedsRefresh = true
            }
            if coverNeedsRefresh {
                games[idx].coverRelativePath = extractCoverIfNeeded(in: gDir)
            }
            reconcileSessionStats(for: &games[idx])
        }

        for game in games where game.remoteSource == nil && !presentFolderNames.contains(game.folderName) {
            let saveDir = saveDirectory(for: game)
            if fm.fileExists(atPath: saveDir.path),
               !fm.fileExists(atPath: saveDir.appendingPathComponent(Self.saveMetaFileName).path) {
                writeSaveMeta(for: game, saveKey: titleSaveKey(game.displayName))
            }
        }

        // Preserve SMB game entries even if their local script cache folder is missing.
        games.removeAll { $0.remoteSource == nil && !presentFolderNames.contains($0.folderName) }
        try saveGames(games)
        return games
    }

    public func importGameArchive(
        from archiveURL: URL,
        preferredName: String? = nil,
        password: String? = nil,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) throws -> GameEntry {
        ensureDirectories()
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("renplay-import-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }

        try ArchiveExtractor.extractArchive(at: archiveURL, to: staging, password: password, progress: progress)
        let gameRoot = ArchiveExtractor.locateGameRoot(inside: staging)
        guard Self.isValidRenPyGame(at: gameRoot) else {
            throw GameImportError.notARenPyGame(archiveURL.lastPathComponent)
        }

        let rawTitle = preferredName
            ?? RenPyVersionDetector.parseGameName(in: gameRoot)
            ?? ArchiveExtractor.stripArchiveExtension(from: archiveURL.lastPathComponent)
        let folderName = uniqueFolderName(base: sanitizeFolderName(rawTitle))
        let finalDir = gamesDir.appendingPathComponent(folderName, isDirectory: true)
        try fm.moveItem(at: gameRoot, to: finalDir)

        let detected = RenPyVersionDetector.detectVersion(in: finalDir)
        let gameVer = RenPyVersionDetector.parseGameVersion(
            in: finalDir,
            fallbackName: ArchiveExtractor.stripArchiveExtension(from: archiveURL.lastPathComponent)
        )
        let cover = extractCoverIfNeeded(in: finalDir)
        let size = computeGameSizeBytes(in: finalDir, isRemote: false)
        var entry = GameEntry(
            displayName: rawTitle,
            folderName: folderName,
            detectedEngineVersion: detected?.libraryLabel,
            coverRelativePath: cover,
            gameVersion: gameVer,
            sizeBytes: size
        )

        var games = loadGames()
        adoptKeptSaves(for: &entry, gameRoot: finalDir, existing: games)
        games.append(entry)
        try saveGames(games)
        return entry
    }

    public func importGameFolder(from sourceFolder: URL) throws -> GameEntry {
        ensureDirectories()
        let gameRoot = ArchiveExtractor.locateGameRoot(inside: sourceFolder)
        guard Self.isValidRenPyGame(at: gameRoot) else {
            throw GameImportError.notARenPyGame(sourceFolder.lastPathComponent)
        }
        let rawTitle = RenPyVersionDetector.parseGameName(in: gameRoot) ?? sourceFolder.lastPathComponent
        let folderName = uniqueFolderName(base: sanitizeFolderName(rawTitle))
        let finalDir = gamesDir.appendingPathComponent(folderName, isDirectory: true)

        try copyDirectoryResilient(from: gameRoot, to: finalDir)

        let detected = RenPyVersionDetector.detectVersion(in: finalDir)
        let gameVer = RenPyVersionDetector.parseGameVersion(in: finalDir, fallbackName: sourceFolder.lastPathComponent)
        let cover = extractCoverIfNeeded(in: finalDir)
        let size = computeGameSizeBytes(in: finalDir, isRemote: false)
        var entry = GameEntry(
            displayName: rawTitle,
            folderName: folderName,
            detectedEngineVersion: detected?.libraryLabel,
            coverRelativePath: cover,
            gameVersion: gameVer,
            sizeBytes: size
        )

        var games = loadGames()
        adoptKeptSaves(for: &entry, gameRoot: finalDir, existing: games)
        games.append(entry)
        try saveGames(games)
        return entry
    }

    // Fallback to byte-by-byte file copies when FileManager.copyItem fails across FileProvider/container boundaries.
    private func copyDirectoryResilient(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        do {
            try fm.copyItem(at: src, to: dst)
            return
        } catch {
            try? fm.removeItem(at: dst)
            try fm.createDirectory(at: dst, withIntermediateDirectories: true)
            guard let enumerator = fm.enumerator(
                at: src,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else {
                throw error
            }
            let basePath = src.standardizedFileURL.path
            while let item = enumerator.nextObject() as? URL {
                let itemPath = item.standardizedFileURL.path
                guard itemPath.hasPrefix(basePath) else { continue }
                let rel = String(itemPath.dropFirst(basePath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !rel.isEmpty else { continue }
                let target = dst.appendingPathComponent(rel)
                let vals = try item.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                if vals.isDirectory == true {
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                } else {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let data = try Data(contentsOf: item, options: .mappedIfSafe)
                    try data.write(to: target, options: .atomic)
                }
            }
        }
    }

    public func scanAndImportDropzones(
        additionalDirs: [URL] = [],
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) throws -> Int {
        ensureDirectories()
        let fm = FileManager.default
        let reservedDirNames: Set<String> = ["renplay", "import", "exports", "inbox", "screenshots"]
        var importedCount = 0

        var seenPaths = Set<String>()
        var searchDirs: [URL] = []
        for dir in [importDropzoneDir] + additionalDirs {
            let std = dir.standardizedFileURL.path
            if !seenPaths.contains(std) && fm.fileExists(atPath: std) {
                seenPaths.insert(std)
                searchDirs.append(dir)
            }
        }

        for dir in searchDirs {
            let items = (try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for item in items {
                let name = item.lastPathComponent
                if name == "HOW_TO_IMPORT.txt" { continue }
                let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                if isDir {
                    if reservedDirNames.contains(name.lowercased()) {
                        continue
                    }
                    if Self.isValidRenPyGame(at: ArchiveExtractor.locateGameRoot(inside: item)) {
                        _ = try importGameFolder(from: item)
                        try? fm.removeItem(at: item)
                        importedCount += 1
                    }
                } else if ArchiveExtractor.isSupportedArchive(item) {
                    do {
                        _ = try importGameArchive(from: item, progress: progress)
                        try? fm.removeItem(at: item)
                        importedCount += 1
                    } catch GameImportError.notARenPyGame, ArchiveError.encryptedArchive {
                        continue
                    }
                }
            }
        }

        let gameTopItems = (try? fm.contentsOfDirectory(
            at: gamesDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        for item in gameTopItems {
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if !isDir && ArchiveExtractor.isSupportedArchive(item) {
                do {
                    _ = try importGameArchive(from: item, progress: progress)
                    try? fm.removeItem(at: item)
                    importedCount += 1
                } catch GameImportError.notARenPyGame, ArchiveError.encryptedArchive {
                    continue
                }
            }
        }

        _ = try syncWithDisk()
        return importedCount
    }

    public static func isValidRenPyGame(at root: URL) -> Bool {
        let fm = FileManager.default
        let gameSubdir = root.appendingPathComponent("game", isDirectory: true)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: gameSubdir.path, isDirectory: &isDir), isDir.boolValue {
            return directoryContainsRenPyFile(gameSubdir, maxDepth: 4, maxEntries: 500)
        }
        return directoryContainsRenPyFile(root, maxDepth: 2, maxEntries: 300)
    }

    private static func directoryContainsRenPyFile(_ dir: URL, maxDepth: Int, maxEntries: Int) -> Bool {
        let fm = FileManager.default
        let renpyExts: Set<String> = ["rpy", "rpyc", "rpa", "rpym", "rpymc", "rpyb", "rpe"]
        let skipDirs: Set<String> = ["renpy", "lib", "cache", "saves", "save", ".git", "__pycache__"]
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        let baseDepth = dir.standardizedFileURL.pathComponents.count
        var checked = 0
        while let url = enumerator.nextObject() as? URL {
            checked += 1
            if checked > maxEntries {
                break
            }
            let relDepth = url.standardizedFileURL.pathComponents.count - baseDepth
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if vals?.isDirectory == true {
                if relDepth >= maxDepth || skipDirs.contains(url.lastPathComponent.lowercased()) {
                    enumerator.skipDescendants()
                }
                continue
            }
            if vals?.isRegularFile == true && renpyExts.contains(url.pathExtension.lowercased()) {
                return true
            }
        }
        return false
    }

    public func deleteGame(_ game: GameEntry, deleteSaves: Bool) throws {
        let fm = FileManager.default
        let saveDir = saveDirectory(for: game)
        if deleteSaves {
            try? fm.removeItem(at: saveDir)
            try? fm.removeItem(at: backupDirectory(for: game))
        } else if fm.fileExists(atPath: saveDir.path) || fm.fileExists(atPath: backupDirectory(for: game).path) {
            // The key must be read from the game folder before it is removed below.
            let keys = saveIdentityKeys(forGameRoot: gameDirectory(for: game), displayName: game.displayName, remoteSource: game.remoteSource)
            writeSaveMeta(for: game, saveKey: keys[0], alternateKeys: Array(keys.dropFirst()))
        }
        try? fm.removeItem(at: gameDirectory(for: game))
        var games = loadGames()
        games.removeAll { $0.id == game.id }
        try saveGames(games)
        if let credID = game.remoteSource?.credentialID,
           !games.contains(where: { $0.remoteSource?.credentialID == credID }) {
            credentialStore.deletePassword(forServerID: credID)
        }
    }

    public func listOrphanedSaveGroups() -> [OrphanedSaveGroup] {
        let fm = FileManager.default
        let attached = attachedSaveIdentifiers(loadGames())
        let dirs = (try? fm.contentsOfDirectory(at: savesDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        var groups: [OrphanedSaveGroup] = []
        for dir in dirs {
            let id = dir.lastPathComponent
            guard !id.hasPrefix("_"),
                  !attached.contains(id),
                  (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }

            let saveFiles = saveFilesInDirectory(dir)
            let backupZips = backupFilesInDirectory(backupDirectory(forIdentifier: id))
            guard !saveFiles.isEmpty || !backupZips.isEmpty else { continue }

            let newest = (saveFiles + backupZips)
                .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
                .max() ?? Date.distantPast
            let name = readSaveMeta(in: dir)?.displayName ?? (UUID(uuidString: id) == nil ? id : "Removed game (\(id.prefix(8)))")
            groups.append(OrphanedSaveGroup(id: id, displayName: name, slotCount: saveFiles.count, modifiedAt: newest))
        }
        return groups.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    public func deleteOrphanedSaveGroup(id: String) throws {
        try validateSaveIdentifier(id)
        guard !attachedSaveIdentifiers(loadGames()).contains(id) else {
            throw SaveRetentionError.attachedToGame(id)
        }
        let fm = FileManager.default
        try? fm.removeItem(at: backupDirectory(forIdentifier: id))
        try fm.removeItem(at: saveDirectory(forIdentifier: id))
    }

    public func listAllSaveFolders() -> [SaveFolderSummary] {
        ensureDirectories()
        let fm = FileManager.default
        let games = loadGames()
        var byIdentifier: [String: GameEntry] = [:]
        for g in games {
            let key = g.saveIdentifier ?? g.id.uuidString
            if byIdentifier[key] == nil {
                byIdentifier[key] = g
            }
        }

        let dirs = (try? fm.contentsOfDirectory(at: savesDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        var summaries: [SaveFolderSummary] = []
        var seen = Set<String>()

        for dir in dirs {
            let id = dir.lastPathComponent
            guard !id.hasPrefix("_"),
                  (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            seen.insert(id)
            let linked = byIdentifier[id]
            let files = saveFilesInDirectory(dir)
            let backups = backupFilesInDirectory(backupDirectory(forIdentifier: id))
            // Unlinked empty folders with no backups are stale artifacts unless explicitly created with meta.
            if linked == nil && files.isEmpty && backups.isEmpty && readSaveMeta(in: dir) == nil {
                continue
            }
            let bytes = directoryFileBytes(dir)
            let newest = (files + backups)
                .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
                .max() ?? Date.distantPast
            let display = linked?.displayName ?? readSaveMeta(in: dir)?.displayName ?? (UUID(uuidString: id) == nil ? id : "Saved Data (\(id.prefix(6)))")
            summaries.append(SaveFolderSummary(
                id: id,
                displayName: display,
                slotCount: files.count,
                backupCount: backups.count,
                sizeBytes: bytes,
                modifiedAt: newest,
                linkedGameID: linked?.id,
                linkedGameTitle: linked?.displayName
            ))
        }

        // Surface linked games whose save folder has not been created yet so users can still inspect/relink them.
        for g in games {
            let id = g.saveIdentifier ?? g.id.uuidString
            if !seen.contains(id) {
                let backups = backupFilesInDirectory(backupDirectory(forIdentifier: id))
                summaries.append(SaveFolderSummary(
                    id: id,
                    displayName: g.displayName,
                    slotCount: 0,
                    backupCount: backups.count,
                    sizeBytes: 0,
                    modifiedAt: g.lastPlayedAt ?? g.importedAt,
                    linkedGameID: g.id,
                    linkedGameTitle: g.displayName
                ))
            }
        }

        return summaries.sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
    }

    public func createSaveFolder(named rawName: String) throws -> String {
        ensureDirectories()
        let cleaned = sanitizeFolderName(rawName)
        guard !cleaned.isEmpty, !cleaned.hasPrefix("_"), !cleaned.hasPrefix(".") else {
            throw SaveRetentionError.invalidIdentifier(rawName)
        }
        let target = saveDirectory(forIdentifier: cleaned)
        if FileManager.default.fileExists(atPath: target.path) {
            throw SaveRetentionError.folderAlreadyExists(cleaned)
        }
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let meta = SaveMeta(displayName: cleaned, saveKey: "manual:\(cleaned)", updatedAt: Date())
        if let data = try? encoder.encode(meta) {
            try? data.write(to: target.appendingPathComponent(Self.saveMetaFileName), options: .atomic)
        }
        return cleaned
    }

    public func renameSaveFolder(from oldID: String, to rawNewName: String) throws -> String {
        try validateSaveIdentifier(oldID)
        let newID = sanitizeFolderName(rawNewName)
        guard !newID.isEmpty, !newID.hasPrefix("_"), !newID.hasPrefix(".") else {
            throw SaveRetentionError.invalidIdentifier(rawNewName)
        }
        if newID == oldID { return oldID }

        let fm = FileManager.default
        let oldSave = saveDirectory(forIdentifier: oldID)
        let newSave = saveDirectory(forIdentifier: newID)
        guard fm.fileExists(atPath: oldSave.path) else {
            throw SaveRetentionError.folderNotFound(oldID)
        }
        guard !fm.fileExists(atPath: newSave.path) else {
            throw SaveRetentionError.folderAlreadyExists(newID)
        }

        try fm.moveItem(at: oldSave, to: newSave)
        let oldBackup = backupDirectory(forIdentifier: oldID)
        let newBackup = backupDirectory(forIdentifier: newID)
        if fm.fileExists(atPath: oldBackup.path), !fm.fileExists(atPath: newBackup.path) {
            try? fm.moveItem(at: oldBackup, to: newBackup)
        }

        var games = loadGames()
        var touched = false
        for idx in games.indices where (games[idx].saveIdentifier ?? games[idx].id.uuidString) == oldID {
            games[idx].saveIdentifier = newID
            touched = true
        }
        if touched {
            try saveGames(games)
        }
        return newID
    }

    @discardableResult
    public func linkGame(_ gameID: UUID, toSaveFolder folderID: String) throws -> GameEntry {
        try validateSaveIdentifier(folderID)
        let fm = FileManager.default
        let dir = saveDirectory(forIdentifier: folderID)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var games = loadGames()
        guard let idx = games.firstIndex(where: { $0.id == gameID }) else {
            throw SaveRetentionError.gameNotFound
        }
        games[idx].saveIdentifier = folderID
        let updated = games[idx]
        try saveGames(games)
        let key = saveKey(forGameRoot: gameDirectory(for: updated), displayName: updated.displayName, remoteSource: updated.remoteSource)
        writeSaveMeta(for: updated, saveKey: key)
        return updated
    }

    public func listSharedPersistentItems() -> [SharedPersistentItem] {
        ensureDirectories()
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(
            at: multipersistentDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return items.compactMap { url -> SharedPersistentItem? in
            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard vals?.isRegularFile == true else { return nil }
            return SharedPersistentItem(
                filename: url.lastPathComponent,
                sizeBytes: Int64(vals?.fileSize ?? 0),
                modifiedAt: vals?.contentModificationDate ?? Date.distantPast
            )
        }.sorted { $0.filename.localizedCaseInsensitiveCompare($1.filename) == .orderedAscending }
    }

    public func importSharedPersistentFile(from sourceURL: URL) throws {
        ensureDirectories()
        let name = sanitizeFolderName(sourceURL.lastPathComponent)
        let dst = multipersistentDir.appendingPathComponent(name)
        let fm = FileManager.default
        if fm.fileExists(atPath: dst.path) {
            try fm.removeItem(at: dst)
        }
        try fm.copyItem(at: sourceURL, to: dst)
    }

    public func deleteSharedPersistentItem(named filename: String) throws {
        try validateSaveIdentifier(filename)
        try FileManager.default.removeItem(at: multipersistentDir.appendingPathComponent(filename))
    }

    @discardableResult
    public func backupAllSavesZip(to destinationZipURL: URL) throws -> Int {
        ensureDirectories()
        let fm = FileManager.default
        var payload: [(String, Data)] = []

        let dirs = (try? fm.contentsOfDirectory(at: savesDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        for dir in dirs {
            let folder = dir.lastPathComponent
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            if folder == "_multipersistent" {
                let mpFiles = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? []
                for file in mpFiles {
                    if let data = try? Data(contentsOf: file) {
                        payload.append(("_multipersistent/\(file.lastPathComponent)", data))
                    }
                }
            } else {
                for file in saveFilesInDirectory(dir) {
                    if let data = try? Data(contentsOf: file) {
                        payload.append(("\(folder)/\(file.lastPathComponent)", data))
                    }
                }
            }
        }
        try ArchiveExtractor.createZip(fromFiles: payload, to: destinationZipURL)
        return payload.count
    }

    public func renameGameDirectory(_ game: GameEntry, to rawNewFolder: String) throws -> GameEntry {
        let newFolder = sanitizeFolderName(rawNewFolder)
        if newFolder == game.folderName { return game }
        let fm = FileManager.default
        let oldURL = gameDirectory(for: game)
        let newURL = gamesDir.appendingPathComponent(newFolder, isDirectory: true)
        guard !fm.fileExists(atPath: newURL.path) else {
            throw SaveRetentionError.folderAlreadyExists(newFolder)
        }
        try fm.moveItem(at: oldURL, to: newURL)
        var games = loadGames()
        guard let idx = games.firstIndex(where: { $0.id == game.id }) else {
            throw SaveRetentionError.gameNotFound
        }
        games[idx].folderName = newFolder
        let updated = games[idx]
        try saveGames(games)
        return updated
    }

    public func setCustomArtwork(data: Data, kind: CustomArtworkKind, for game: GameEntry) throws -> GameEntry {
        guard ArtworkInspector.inspectImageData(data) != nil else {
            throw ArtworkError.invalidImage
        }
        let dir = gameDirectory(for: game)
        let dest = dir.appendingPathComponent(kind.fileName)
        try data.write(to: dest, options: .atomic)
        var games = loadGames()
        guard let idx = games.firstIndex(where: { $0.id == game.id }) else {
            throw SaveRetentionError.gameNotFound
        }
        switch kind {
        case .cover: games[idx].customCoverPath = kind.fileName
        case .hero: games[idx].customHeroPath = kind.fileName
        }
        let updated = games[idx]
        try saveGames(games)
        return updated
    }

    public func clearCustomArtwork(kind: CustomArtworkKind, for game: GameEntry) throws -> GameEntry {
        let dir = gameDirectory(for: game)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(kind.fileName))
        var games = loadGames()
        guard let idx = games.firstIndex(where: { $0.id == game.id }) else {
            throw SaveRetentionError.gameNotFound
        }
        switch kind {
        case .cover: games[idx].customCoverPath = nil
        case .hero: games[idx].customHeroPath = nil
        }
        let updated = games[idx]
        try saveGames(games)
        return updated
    }

    public func computeStorageBreakdown(
        engineCacheBytes: Int64,
        thumbnailCacheBytes: Int64 = 0,
        documentsDir: URL? = nil
    ) -> StorageBreakdown {
        let games = loadGames()
        var usages: [StorageBreakdown.GameUsage] = []
        var gamesTotal: Int64 = 0
        for g in games {
            let localBytes = directoryFileBytes(gameDirectory(for: g))
            gamesTotal += localBytes
            usages.append(StorageBreakdown.GameUsage(
                title: g.displayName,
                isRemote: g.remoteSource != nil,
                bytes: localBytes,
                game: g
            ))
        }
        usages.sort { $0.bytes > $1.bytes }
        let screenshotsRoot = (documentsDir ?? rootDir.deletingLastPathComponent())
            .appendingPathComponent("Screenshots", isDirectory: true)
        return StorageBreakdown(
            games: usages,
            totalGamesBytes: gamesTotal,
            savesBytes: directoryFileBytes(savesDir),
            backupsBytes: directoryFileBytes(backupsDir),
            exportsBytes: directoryFileBytes(exportsDir),
            engineCacheBytes: engineCacheBytes,
            screenshotsBytes: directoryFileBytes(screenshotsRoot),
            thumbnailCacheBytes: thumbnailCacheBytes
        )
    }

    public func clearExports() throws {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: exportsDir, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            try? fm.removeItem(at: item)
        }
    }

    public func clearAllBackups() throws {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            try fm.removeItem(at: item)
        }
    }

    public func reconcileSessionStats(for game: inout GameEntry) {
        let saveDir = saveDirectory(for: game)
        let statsURL = saveDir.appendingPathComponent(Self.statsFileName)
        guard let data = try? Data(contentsOf: statsURL),
              let stats = try? decoder.decode(SessionStatsPayload.self, from: data) else {
            return
        }
        if stats.totalBlocks > 0 {
            game.dialogueSeenCount = stats.seenBlocks
            game.dialogueTotalCount = stats.totalBlocks
        }
        let appliedURL = saveDir.appendingPathComponent(Self.statsAppliedFileName)
        var applied = (try? Data(contentsOf: appliedURL)).flatMap {
            try? decoder.decode(AppliedSessionStats.self, from: $0)
        }
        let delta: TimeInterval
        if let prev = applied, prev.sessionId == stats.sessionId {
            delta = max(0, stats.elapsedSeconds - prev.appliedSeconds)
        } else {
            delta = max(0, stats.elapsedSeconds)
        }
        if delta > 0 {
            game.playTimeSeconds += delta
        }
        applied = AppliedSessionStats(sessionId: stats.sessionId, appliedSeconds: max(0, stats.elapsedSeconds))
        if let out = try? encoder.encode(applied) {
            try? out.write(to: appliedURL, options: .atomic)
        }
    }

    private func validateSaveIdentifier(_ id: String) throws {
        guard !id.isEmpty, !id.contains("/"), id != ".", id != "..", !id.hasPrefix("_") else {
            throw SaveRetentionError.invalidIdentifier(id)
        }
    }

    private func saveFilesInDirectory(_ dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? [])
            .filter {
                let lower = $0.lastPathComponent.lowercased()
                return (lower.hasSuffix(".save") && !lower.hasPrefix("_reload-")) || lower == "persistent"
            }
    }

    private func backupFilesInDirectory(_ dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.pathExtension.lowercased() == "zip" }
    }

    private func directoryFileBytes(_ dir: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return 0
        }
        var total: Int64 = 0
        while let url = enumerator.nextObject() as? URL {
            if let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               vals.isRegularFile == true {
                total += Int64(vals.fileSize ?? 0)
            }
        }
        return total
    }

    private func computeGameSizeBytes(in gameRoot: URL, isRemote: Bool) -> Int64 {
        let localBytes = directoryFileBytes(gameRoot)
        if !isRemote { return localBytes }
        let manifestURL = gameRoot.appendingPathComponent(SMBIndexManifest.manifestFileName)
        guard let text = try? String(contentsOf: manifestURL, encoding: .utf8) else { return localBytes }
        let remoteBytes = SMBIndexManifest.parse(text).entries.reduce(Int64(0)) { $0 + Int64($1.totalSize) }
        return localBytes + remoteBytes
    }

    // Ordered identity keys for matching kept saves across remove/re-import, timestamp changes, and SMB<->Local switches.
    func saveIdentityKeys(forGameRoot root: URL, displayName: String, remoteSource: SMBGameSource?) -> [String] {
        var keys: [String] = []
        var seen = Set<String>()
        func add(_ key: String) {
            if seen.insert(key).inserted {
                keys.append(key)
            }
        }

        if let rawSaveDir = RenPyVersionDetector.parseConfiguredSaveDirName(in: root) {
            add("savedir:\(rawSaveDir)")
            let stripped = rawSaveDir.replacingOccurrences(of: #"-\d{8,}$"#, with: "", options: .regularExpression)
            let foldedBase = stripped
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !foldedBase.isEmpty {
                add("savedir-base:\(foldedBase)")
            }
        }
        if let remote = remoteSource {
            add("smb:\(remote.host.lowercased())/\(remote.share.lowercased())/\(remote.remotePath.lowercased())")
        }
        add(titleSaveKey(displayName))
        if let baseTitle = normalizedBaseTitle(displayName) {
            add("title-base:\(baseTitle)")
        }
        return keys
    }

    func saveKey(forGameRoot root: URL, displayName: String, remoteSource: SMBGameSource?) -> String {
        saveIdentityKeys(forGameRoot: root, displayName: displayName, remoteSource: remoteSource).first
            ?? titleSaveKey(displayName)
    }

    private func normalizedBaseTitle(_ displayName: String) -> String? {
        var s = displayName
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixPattern = #"(?i)[\s._\-(\[]*(?:pc|mac|osx|linux|win(?:dows)?|android|ios|v\d+(?:\.\d+)*|ver\.?\s*\d+(?:\.\d+)*|season[\s._\-]*\d+|s\d+[\s._\-]*e\d+(?:\.\d+)*|episode[\s._\-]*\d+(?:\.\d+)*|ep\.?[\s._\-]*\d+(?:\.\d+)*|chapter[\s._\-]*\d+(?:\.\d+)*|ch\.?[\s._\-]*\d+(?:\.\d+)*|vol(?:ume)?[\s._\-]*\d+(?:\.\d+)*|part[\s._\-]*\d+(?:\.\d+)*|act[\s._\-]*\d+|book[\s._\-]*\d+|issue[\s._\-]*\d+|arc[\s._\-]*\d+|update[\s._\-]*\d+|release[\s._\-]*\d+|rev\.?[\s._\-]*\d+|demo|public|patreon|beta|alpha|final|complete|build[\s._\-]*\d+)[\s._\-)\]]*$"#
        for _ in 0..<4 {
            let next = s.replacingOccurrences(of: suffixPattern, with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-_.()[]")))
            if next == s { break }
            s = next
        }
        return s.count >= 3 ? s : nil
    }

    private func titleSaveKey(_ displayName: String) -> String {
        "title:\(displayName.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil))"
    }

    private static let saveMetaFileName = ".renplay_save_meta.json"
    private static let statsFileName = ".renplay_stats.json"
    private static let statsAppliedFileName = ".renplay_stats_applied.json"

    private struct SessionStatsPayload: Codable {
        var sessionId: String
        var elapsedSeconds: Double
        var seenBlocks: Int
        var totalBlocks: Int
    }

    private struct AppliedSessionStats: Codable {
        var sessionId: String
        var appliedSeconds: Double
    }

    private struct SaveMeta: Codable {
        var displayName: String
        var saveKey: String
        var alternateKeys: [String]?
        var updatedAt: Date
    }

    private func attachedSaveIdentifiers(_ games: [GameEntry]) -> Set<String> {
        Set(games.map { $0.saveIdentifier ?? $0.id.uuidString })
    }

    private func readSaveMeta(in saveDir: URL) -> SaveMeta? {
        guard let data = try? Data(contentsOf: saveDir.appendingPathComponent(Self.saveMetaFileName)) else { return nil }
        return try? decoder.decode(SaveMeta.self, from: data)
    }

    // Best-effort: merges prior keys so re-linking survives renames and SMB<->Local switches.
    private func writeSaveMeta(for game: GameEntry, saveKey: String, alternateKeys: [String] = []) {
        let saveDir = saveDirectory(for: game)
        try? FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        var mergedAlternates: [String] = []
        var seen: Set<String> = [saveKey]
        func appendAlt(_ key: String) {
            if !key.isEmpty && seen.insert(key).inserted {
                mergedAlternates.append(key)
            }
        }
        for key in alternateKeys { appendAlt(key) }
        if let existing = readSaveMeta(in: saveDir) {
            appendAlt(existing.saveKey)
            for key in existing.alternateKeys ?? [] { appendAlt(key) }
        }
        let meta = SaveMeta(
            displayName: game.displayName,
            saveKey: saveKey,
            alternateKeys: mergedAlternates.isEmpty ? nil : mergedAlternates,
            updatedAt: Date()
        )
        guard let data = try? encoder.encode(meta) else { return }
        try? data.write(to: saveDir.appendingPathComponent(Self.saveMetaFileName), options: .atomic)
    }

    private func adoptKeptSaves(for entry: inout GameEntry, gameRoot: URL, existing: [GameEntry]) {
        let keys = saveIdentityKeys(forGameRoot: gameRoot, displayName: entry.displayName, remoteSource: entry.remoteSource)
        let expectedBase = readableSaveFolderBase(gameRoot: gameRoot, displayName: entry.displayName).lowercased()
        let attached = attachedSaveIdentifiers(existing)
        let dirs = (try? FileManager.default.contentsOfDirectory(at: savesDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []

        var bestMatch: (id: String, tier: Int, hasData: Bool, newest: Date)?
        for dir in dirs {
            let folderID = dir.lastPathComponent
            guard !attached.contains(folderID), !folderID.hasPrefix("_") else { continue }
            let saves = saveFilesInDirectory(dir)
            let backups = backupFilesInDirectory(backupDirectory(forIdentifier: folderID))
            let hasData = !saves.isEmpty || !backups.isEmpty
            let newest = (saves + backups)
                .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
                .max() ?? Date.distantPast

            var matchedTier: Int?
            if let meta = readSaveMeta(in: dir) {
                let storedKeys = Set([meta.saveKey] + (meta.alternateKeys ?? []))
                for (tierIdx, candidateKey) in keys.enumerated() where storedKeys.contains(candidateKey) {
                    matchedTier = tierIdx
                    break
                }
            }
            if matchedTier == nil && hasData && folderID.lowercased() == expectedBase {
                matchedTier = keys.count
            }

            guard let tier = matchedTier else { continue }
            if let cur = bestMatch {
                let isBetter: Bool
                if tier != cur.tier {
                    isBetter = tier < cur.tier
                } else if hasData != cur.hasData {
                    isBetter = hasData
                } else {
                    isBetter = newest > cur.newest
                }
                if isBetter {
                    bestMatch = (folderID, tier, hasData, newest)
                }
            } else {
                bestMatch = (folderID, tier, hasData, newest)
            }
        }

        if let bestMatch {
            entry.saveIdentifier = bestMatch.id
        } else if entry.saveIdentifier == nil {
            let base = readableSaveFolderBase(gameRoot: gameRoot, displayName: entry.displayName)
            var candidate = base
            var suffix = 2
            while attached.contains(candidate) || FileManager.default.fileExists(atPath: saveDirectory(forIdentifier: candidate).path) {
                candidate = "\(base)-\(suffix)"
                suffix += 1
            }
            entry.saveIdentifier = candidate
        }
        writeSaveMeta(for: entry, saveKey: keys[0], alternateKeys: Array(keys.dropFirst()))
    }

    private func readableSaveFolderBase(gameRoot: URL, displayName: String) -> String {
        if let raw = RenPyVersionDetector.parseConfiguredSaveDirName(in: gameRoot) {
            // Strip Ren'Py's trailing Unix timestamp suffix (e.g. "MyGame-1700000000") for clean folder names.
            let stripped = raw.replacingOccurrences(of: #"-\d{8,}$"#, with: "", options: .regularExpression)
            let cleaned = sanitizeFolderName(stripped.isEmpty ? raw : stripped)
            if !cleaned.isEmpty && !cleaned.hasPrefix("_") {
                return cleaned
            }
        }
        let fromTitle = sanitizeFolderName(displayName)
        return fromTitle.hasPrefix("_") ? "Game_\(fromTitle)" : fromTitle
    }

    public static let demoMarkerFileName = ".renplay_demo"

    public func existingDemoGame(in games: [GameEntry]? = nil) -> GameEntry? {
        let list = games ?? loadGames()
        let fm = FileManager.default
        return list.first { entry in
            if fm.fileExists(atPath: gameDirectory(for: entry).appendingPathComponent(Self.demoMarkerFileName).path) {
                return true
            }
            let lower = entry.displayName.lowercased()
            return lower == "the question" || lower == "renplay demo"
        }
    }

    @discardableResult
    public func installDemoGame(fromArchiveURL archiveURL: URL? = nil) throws -> GameEntry {
        ensureDirectories()
        let existingGames = loadGames()
        if let existing = existingDemoGame(in: existingGames) {
            throw DemoInstallError.alreadyInstalled(existing.displayName)
        }

        let fm = FileManager.default
        let folderName = uniqueFolderName(base: "The Question")
        let gameRoot = gamesDir.appendingPathComponent(folderName, isDirectory: true)

        if let archiveURL, fm.fileExists(atPath: archiveURL.path) {
            let staging = fm.temporaryDirectory.appendingPathComponent("renplay-demo-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: staging) }
            try ArchiveExtractor.extractArchive(at: archiveURL, to: staging)
            let locatedRoot = ArchiveExtractor.locateGameRoot(inside: staging)
            try fm.moveItem(at: locatedRoot, to: gameRoot)
        } else {
            let scriptDir = gameRoot.appendingPathComponent("game", isDirectory: true)
            try fm.createDirectory(at: scriptDir, withIntermediateDirectories: true)
            let optionsRpy = """
            define config.name = _("The Question")
            define gui.show_name = True
            define config.version = "7.0"
            define config.save_directory = "the_question"
            """
            let scriptRpy = """
            define s = Character(_("Sylvie"), color="#c8ffc8")

            label start:
                scene black
                s "Welcome to The Question on RenPlay."
                return
            """
            try optionsRpy.write(to: scriptDir.appendingPathComponent("options.rpy"), atomically: true, encoding: .utf8)
            try scriptRpy.write(to: scriptDir.appendingPathComponent("script.rpy"), atomically: true, encoding: .utf8)
            try "8.5.3\n".write(to: gameRoot.appendingPathComponent("script_version.txt"), atomically: true, encoding: .utf8)
        }

        try? Data("demo\n".utf8).write(to: gameRoot.appendingPathComponent(Self.demoMarkerFileName), options: .atomic)

        let detected = RenPyVersionDetector.detectVersion(in: gameRoot)?.libraryLabel ?? "8.5.3"
        let gameVer = RenPyVersionDetector.parseGameVersion(in: gameRoot) ?? "7.0"
        let cover = extractCoverIfNeeded(in: gameRoot)
        var entry = GameEntry(
            displayName: "The Question",
            folderName: folderName,
            detectedEngineVersion: detected,
            coverRelativePath: cover,
            gameVersion: gameVer,
            sizeBytes: computeGameSizeBytes(in: gameRoot, isRemote: false)
        )
        var games = loadGames()
        adoptKeptSaves(for: &entry, gameRoot: gameRoot, existing: games)
        games.append(entry)
        try saveGames(games)
        return entry
    }

    @discardableResult
    public func installSmokeTestGame() throws -> GameEntry {
        try installDemoGame(fromArchiveURL: nil)
    }

    public func extractCoverIfNeeded(in gameRoot: URL, forceRefresh: Bool = false) -> String? {
        let fm = FileManager.default
        let cachedCover = ".renplay_cover.png"
        let cachedURL = gameRoot.appendingPathComponent(cachedCover)
        if !forceRefresh && fm.fileExists(atPath: cachedURL.path) {
            if let cachedData = try? Data(contentsOf: cachedURL),
               ArtworkInspector.isUsableArtwork(cachedData, allowIconSize: true) {
                return cachedCover
            }
            try? fm.removeItem(at: cachedURL)
        }

        let gameSubdir = gameRoot.appendingPathComponent("game")
        let validExts: Set<String> = ["png", "jpg", "jpeg", "webp"]
        let skipDirs: Set<String> = ["cache", "saves", "save"]
        let maxCoverBytes = 16 * 1024 * 1024

        // Open .rpa archives descending so patch archives shadow base archives.
        var archives: [RPAArchive] = []
        var rpaLookup: [String: (archive: RPAArchive, key: String)] = [:]
        var rpaImagePaths: [String] = []
        if let items = try? fm.contentsOfDirectory(at: gameSubdir, includingPropertiesForKeys: nil) {
            let rpaItems = items
                .filter { $0.pathExtension.lowercased() == "rpa" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
            archives = rpaItems.compactMap { try? RPAArchive(fileURL: $0) }
            for archive in archives {
                for entry in archive.listEntries() {
                    let norm = entry.replacingOccurrences(of: "\\", with: "/")
                    let lower = norm.lowercased()
                    guard rpaLookup[lower] == nil else { continue }
                    rpaLookup[lower] = (archive, entry)
                    let ext = URL(fileURLWithPath: lower).pathExtension
                    if validExts.contains(ext) {
                        rpaImagePaths.append(norm)
                    }
                }
            }
        }

        // Index loose still images under game/ for case-insensitive resolution (capped at 4000 files).
        var looseLookup: [String: String] = [:]
        var looseImagePaths: [String] = []
        if fm.fileExists(atPath: gameSubdir.path),
           let enumerator = fm.enumerator(
               at: gameSubdir,
               includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey],
               options: [.skipsHiddenFiles]
           ) {
            let gamePrefix = gameSubdir.standardizedFileURL.path.hasSuffix("/")
                ? gameSubdir.standardizedFileURL.path
                : gameSubdir.standardizedFileURL.path + "/"
            while let url = enumerator.nextObject() as? URL, looseImagePaths.count < 4000 {
                let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey])
                if vals?.isDirectory == true {
                    if skipDirs.contains(url.lastPathComponent.lowercased()) {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                guard vals?.isRegularFile == true,
                      let size = vals?.fileSize,
                      size > 0,
                      size <= maxCoverBytes else { continue }
                let ext = url.pathExtension.lowercased()
                guard validExts.contains(ext) else { continue }
                let stdPath = url.standardizedFileURL.path
                let rel = stdPath.hasPrefix(gamePrefix) ? String(stdPath.dropFirst(gamePrefix.count)) : url.lastPathComponent
                let norm = rel.replacingOccurrences(of: "\\", with: "/")
                let lower = norm.lowercased()
                if looseLookup[lower] == nil {
                    looseLookup[lower] = norm
                    looseImagePaths.append(norm)
                }
            }
        }

        var availableImagePaths = looseImagePaths
        var seenAvail = Set(looseImagePaths.map { $0.lowercased() })
        for path in rpaImagePaths where seenAvail.insert(path.lowercased()).inserted {
            availableImagePaths.append(path)
        }

        func tryCandidate(_ gameRelPath: String, allowIconSize: Bool) -> String? {
            let lower = gameRelPath.replacingOccurrences(of: "\\", with: "/").lowercased()
            if let actualRel = looseLookup[lower] {
                let url = gameSubdir.appendingPathComponent(actualRel)
                if let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                   ArtworkInspector.isUsableArtwork(data, allowIconSize: allowIconSize) {
                    if forceRefresh {
                        try? fm.removeItem(at: cachedURL)
                    }
                    return "game/\(actualRel)"
                }
            }
            if let hit = rpaLookup[lower],
               let data = try? hit.archive.readEntry(hit.key),
               data.count <= maxCoverBytes,
               ArtworkInspector.isUsableArtwork(data, allowIconSize: allowIconSize),
               (try? data.write(to: cachedURL, options: .atomic)) != nil {
                return cachedCover
            }
            return nil
        }

        // 0. Script-detected main menu background & splashscreen artwork (highest priority).
        let scriptCovers = ArtworkInspector.discoverScriptCoverCandidates(
            inGameDir: gameSubdir,
            archives: archives
        )
        let autoMatches = ArtworkInspector.autoImageMatches(
            forTags: scriptCovers.imageTags,
            availablePaths: availableImagePaths
        )
        for path in scriptCovers.primaryPaths + autoMatches {
            if let picked = tryCandidate(path, allowIconSize: false) {
                return picked
            }
        }

        // 1. Standard Ren'Py cover/splash filenames (loose game-relative & root-relative, then .rpa).
        for group in ArtworkInspector.primaryCoverCandidateGroups {
            if group.isGameRootRelative {
                for rel in group.paths {
                    let url = gameRoot.appendingPathComponent(rel)
                    guard fm.fileExists(atPath: url.path),
                          let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                          ArtworkInspector.isUsableArtwork(data, allowIconSize: group.allowIconSize) else {
                        continue
                    }
                    return rel
                }
            } else {
                for rel in group.paths {
                    if let picked = tryCandidate(rel, allowIconSize: group.allowIconSize) {
                        return picked
                    }
                }
            }
        }

        // 2. High-signal keyword-matched artwork in loose game/ or .rpa archives (top 24).
        let scored = availableImagePaths.compactMap { path -> (path: String, score: Int)? in
            guard let score = ArtworkInspector.coverFallbackScore(for: path) else { return nil }
            return (path, score)
        }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
        for candidate in scored.prefix(24) {
            if let picked = tryCandidate(candidate.path, allowIconSize: false) {
                return picked
            }
        }

        // 3. Configured (`config.window_icon`) and standard window/app icons (`allowIconSize: true`).
        for path in scriptCovers.iconPaths + ArtworkInspector.iconCoverCandidatePaths {
            if let picked = tryCandidate(path, allowIconSize: true) {
                return picked
            }
        }

        // 4. General artwork fallback under images/ across loose files then .rpa archives (capped to 40 checks).
        var checked = 0
        for path in looseImagePaths where path.lowercased().hasPrefix("images/") {
            guard checked < 40 else { break }
            guard !GalleryAssetClassifier.isLikelyUIPath(path) else { continue }
            checked += 1
            if let picked = tryCandidate(path, allowIconSize: false) {
                return picked
            }
        }
        for path in rpaImagePaths where path.lowercased().hasPrefix("images/") {
            guard checked < 40 else { break }
            guard !GalleryAssetClassifier.isLikelyUIPath(path) else { continue }
            checked += 1
            if let picked = tryCandidate(path, allowIconSize: false) {
                return picked
            }
        }

        return nil
    }

    /// Re-runs cover/splash/main-menu detection for every local and SMB game without
    /// modifying custom user-selected cover/hero images or removing offline SMB entries.
    public func refreshAllArtwork(
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) -> ArtworkRefreshSummary {
        var games = loadGames()
        let total = games.count
        var updatedCount = 0
        var smbOfflineCount = 0

        for idx in games.indices {
            let g = games[idx]
            progress?(Double(idx) / Double(max(1, total)), g.displayName)
            let gDir = gameDirectory(for: g)
            if let remote = g.remoteSource {
                let result = SMBClient.refreshCover(
                    source: remote,
                    password: smbPassword(for: remote),
                    localGameDir: gDir
                )
                switch result {
                case .updated(let rel):
                    games[idx].coverRelativePath = rel
                    updatedCount += 1
                case .offline:
                    smbOfflineCount += 1
                case .notFound:
                    if let localRel = extractCoverIfNeeded(in: gDir, forceRefresh: false) {
                        games[idx].coverRelativePath = localRel
                        updatedCount += 1
                    }
                }
            } else {
                let picked = extractCoverIfNeeded(in: gDir, forceRefresh: true)
                games[idx].coverRelativePath = picked
                if picked != nil {
                    updatedCount += 1
                }
            }
        }

        try? saveGames(games)
        progress?(1.0, "Done")
        return ArtworkRefreshSummary(totalGames: total, updatedCount: updatedCount, smbOfflineCount: smbOfflineCount)
    }

    /// Re-detects engine versions, game versions, sizes, save correlation keys, and
    /// optionally display titles from `.rpy` / `.rpyc` scripts across all games.
    public func refreshAllMetadata(
        updateTitles: Bool,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) -> MetadataRefreshSummary {
        var games = loadGames()
        let total = games.count
        var titlesUpdated = 0
        var versionsUpdated = 0
        var enginesUpdated = 0

        for idx in games.indices {
            let g = games[idx]
            progress?(Double(idx) / Double(max(1, total)), g.displayName)
            let gDir = gameDirectory(for: g)
            guard FileManager.default.fileExists(atPath: gDir.path) else { continue }

            if let newEngine = RenPyVersionDetector.detectVersion(in: gDir)?.libraryLabel,
               newEngine != games[idx].detectedEngineVersion {
                games[idx].detectedEngineVersion = newEngine
                enginesUpdated += 1
            }

            let versionFallback = g.remoteSource.map { URL(fileURLWithPath: $0.remotePath).lastPathComponent } ?? g.folderName
            if let newVersion = RenPyVersionDetector.parseGameVersion(in: gDir, fallbackName: versionFallback),
               newVersion != games[idx].gameVersion {
                games[idx].gameVersion = newVersion
                versionsUpdated += 1
            }

            games[idx].sizeBytes = computeGameSizeBytes(in: gDir, isRemote: g.remoteSource != nil)

            if updateTitles,
               let detectedTitle = RenPyVersionDetector.parseGameName(in: gDir),
               detectedTitle != games[idx].displayName {
                games[idx].displayName = detectedTitle
                titlesUpdated += 1
            }

            let saveDir = saveDirectory(for: games[idx])
            if FileManager.default.fileExists(atPath: saveDir.path) {
                let keys = saveIdentityKeys(forGameRoot: gDir, displayName: games[idx].displayName, remoteSource: games[idx].remoteSource)
                writeSaveMeta(for: games[idx], saveKey: keys[0], alternateKeys: Array(keys.dropFirst()))
            }
        }

        try? saveGames(games)
        progress?(1.0, "Done")
        return MetadataRefreshSummary(
            totalGames: total,
            titlesUpdated: titlesUpdated,
            versionsUpdated: versionsUpdated,
            enginesUpdated: enginesUpdated
        )
    }

    private func sanitizeFolderName(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = name.components(separatedBy: invalid).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "RenPyGame" : cleaned
    }

    private func uniqueFolderName(base: String) -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: gamesDir.appendingPathComponent(base).path) {
            return base
        }
        var idx = 2
        while fm.fileExists(atPath: gamesDir.appendingPathComponent("\(base) (\(idx))").path) {
            idx += 1
        }
        return "\(base) (\(idx))"
    }
}
