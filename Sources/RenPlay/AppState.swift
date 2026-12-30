// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import Foundation
import Observation
import RenPlayCore

public struct AppAlertContext: Identifiable, Sendable {
    public let id = UUID()
    public let title: String
    public let message: String
    public let retryGameID: UUID?
    public let retrySlot: String?
    public let smbEditGameID: UUID?
    public let smbResyncGameID: UUID?

    public init(
        title: String,
        message: String,
        retryGameID: UUID? = nil,
        retrySlot: String? = nil,
        smbEditGameID: UUID? = nil,
        smbResyncGameID: UUID? = nil
    ) {
        self.title = title
        self.message = message
        self.retryGameID = retryGameID
        self.retrySlot = retrySlot
        self.smbEditGameID = smbEditGameID
        self.smbResyncGameID = smbResyncGameID
    }
}

@MainActor
@Observable
public final class AppState {
    public let documentsDir: URL
    public let libraryStore: LibraryStore
    public let saveManager = SaveManager()
    public let launcher: EngineLauncher
    let wifiServer = LocalWiFiUploadServer()

    public var games: [GameEntry] = []
    public var smbServers: [SMBServerProfile] = []
    public var appSettings: AppSettings
    public var engines: [EngineInfo] = []
    public var isImporting = false
    public var importTitle: String = "Importing"
    public var importProgress: Double = 0
    public var importStatus: String = ""
    public var activeOperationGameID: UUID?
    public var isLaunching = false
    public var launchStatus: String = ""
    public var activeErrorTitle: String = "Error"
    public var activeError: String?
    public var activeAlert: AppAlertContext?
    public var smbEditSheetGameID: UUID?
    public var pendingArchivePassword: PendingArchivePasswordPrompt?
    public var isRefreshingArtwork = false
    public var artworkRefreshProgress: Double = 0
    public var artworkRefreshStatus: String = ""
    public var isRefreshingMetadata = false
    public var metadataRefreshProgress: Double = 0
    public var metadataRefreshStatus: String = ""

    public struct PendingArchivePasswordPrompt: Identifiable {
        public let id = UUID()
        public let item: PickedImportItem
        public let preferredName: String?
        public let errorHint: String?
    }

    public init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let root = docs.appendingPathComponent("RenPlay", isDirectory: true)
        let store = LibraryStore(rootDir: root)
        store.seedVisibleDocumentsFolderIfNeeded(documentsDir: docs)
        AIHelp.install(documentsDir: docs)
        Self.cleanupStaleTemporaryDirectories()
        self.documentsDir = docs
        self.libraryStore = store
        self.appSettings = store.loadSettings()
        self.launcher = EngineLauncher(libraryStore: store, saveManager: SaveManager())
        self.engines = Self.loadBundledManifest().engines
        self.smbServers = store.loadSMBServers()
        refreshLibrary()
    }

    public static func loadBundledManifest() -> EngineManifest {
        if let url = Bundle.main.url(forResource: "engines-manifest", withExtension: "json", subdirectory: "Engines"),
           let data = try? Data(contentsOf: url),
           let manifest = try? JSONDecoder().decode(EngineManifest.self, from: data) {
            return manifest
        }
        return EngineManifest(engines: [])
    }

    private static func cleanupStaleTemporaryDirectories() {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let tmp = fm.temporaryDirectory
            guard let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return }
            let stalePrefixes = [
                "renplay-wifi-",
                "renplay-import-",
                "renplay-dl-",
                "renplay-save-import-",
                "renplay-save-export-",
                "renplay-smb-archive-",
                "renplay-gallery-video",
            ]
            for url in items {
                let name = url.lastPathComponent
                if name == "RenPlayDiagnostics" || stalePrefixes.contains(where: { name.hasPrefix($0) }) {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    public func showError(_ message: String, title: String = "Error") {
        activeErrorTitle = title
        activeError = message
        activeAlert = AppAlertContext(title: title, message: message)
    }

    public func showSMBUnavailableAlert(
        message: String,
        game: GameEntry,
        autoloadSlot: String?,
        needsResync: Bool
    ) {
        activeErrorTitle = "SMB Share Unavailable"
        activeError = message
        activeAlert = AppAlertContext(
            title: "SMB Share Unavailable",
            message: message,
            retryGameID: game.id,
            retrySlot: autoloadSlot,
            smbEditGameID: game.id,
            smbResyncGameID: needsResync ? game.id : nil
        )
    }

    public func dismissActiveAlert() {
        activeAlert = nil
        activeError = nil
    }

    public func refreshLibrary() {
        do {
            games = try libraryStore.syncWithDisk()
            ThumbnailCache.shared.purgeOrphanedCaches(keepingGameIDs: Set(games.map(\.id)))
        } catch {
            showError(error.localizedDescription, title: "Library Error")
        }
    }

    public func refreshLibraryAsync() async {
        let start = ContinuousClock.now
        let store = libraryStore
        do {
            let synced = try await Task.detached(priority: .userInitiated) {
                try store.syncWithDisk()
            }.value
            let elapsed = ContinuousClock.now - start
            if elapsed < .milliseconds(280) {
                try? await Task.sleep(for: .milliseconds(280) - elapsed)
            }
            games = synced
        } catch {
            showError(error.localizedDescription, title: "Library Error")
        }
    }

    public func refreshAllGameArtwork() async -> ArtworkRefreshSummary {
        guard !isRefreshingArtwork else {
            return ArtworkRefreshSummary(totalGames: games.count, updatedCount: 0, smbOfflineCount: 0)
        }
        isRefreshingArtwork = true
        artworkRefreshProgress = 0
        artworkRefreshStatus = "Scanning games..."
        let store = libraryStore

        let summary = await Task.detached(priority: .userInitiated) {
            store.refreshAllArtwork { frac, title in
                Task { @MainActor in
                    self.artworkRefreshProgress = frac
                    self.artworkRefreshStatus = title
                }
            }
        }.value

        ArtworkLoader.shared.invalidateAll()
        games = libraryStore.loadGames()
        isRefreshingArtwork = false
        artworkRefreshProgress = 0
        artworkRefreshStatus = ""
        return summary
    }

    public func refreshAllGameMetadata(updateTitles: Bool) async -> MetadataRefreshSummary {
        guard !isRefreshingMetadata else {
            return MetadataRefreshSummary(totalGames: games.count, titlesUpdated: 0, versionsUpdated: 0, enginesUpdated: 0)
        }
        isRefreshingMetadata = true
        metadataRefreshProgress = 0
        metadataRefreshStatus = "Scanning games..."
        let store = libraryStore

        let summary = await Task.detached(priority: .userInitiated) {
            store.refreshAllMetadata(updateTitles: updateTitles) { frac, title in
                Task { @MainActor in
                    self.metadataRefreshProgress = frac
                    self.metadataRefreshStatus = title
                }
            }
        }.value

        games = libraryStore.loadGames()
        isRefreshingMetadata = false
        metadataRefreshProgress = 0
        metadataRefreshStatus = ""
        return summary
    }

    public func saveAppSettings() {
        do {
            try libraryStore.saveSettings(appSettings)
        } catch {
            showError(error.localizedDescription, title: "Settings Error")
        }
    }

    public func updateGame(_ updated: GameEntry) {
        if let idx = games.firstIndex(where: { $0.id == updated.id }) {
            games[idx] = updated
        }
        do {
            try libraryStore.saveGames(games)
        } catch {
            showError(error.localizedDescription, title: "Save Error")
        }
    }

    public func deleteGame(_ game: GameEntry, deleteSaves: Bool) {
        do {
            try libraryStore.deleteGame(game, deleteSaves: deleteSaves)
            games.removeAll { $0.id == game.id }
            ArtworkLoader.shared.invalidate(forGameID: game.id)
        } catch {
            showError(error.localizedDescription, title: "Delete Failed")
        }
    }

    public func renameGameDirectory(_ game: GameEntry, to newName: String) {
        do {
            let updated = try libraryStore.renameGameDirectory(game, to: newName)
            if let idx = games.firstIndex(where: { $0.id == updated.id }) {
                games[idx] = updated
            }
        } catch {
            showError(error.localizedDescription, title: "Rename Failed")
        }
    }

    public func linkGame(_ gameID: UUID, toSaveFolder folderID: String) {
        do {
            let updated = try libraryStore.linkGame(gameID, toSaveFolder: folderID)
            if let idx = games.firstIndex(where: { $0.id == updated.id }) {
                games[idx] = updated
            }
        } catch {
            showError(error.localizedDescription, title: "Link Failed")
        }
    }

    @discardableResult
    public func createSaveFolder(named rawName: String) -> String? {
        do {
            return try libraryStore.createSaveFolder(named: rawName)
        } catch {
            showError(error.localizedDescription, title: "Create Folder Failed")
            return nil
        }
    }

    @discardableResult
    public func renameSaveFolder(from oldID: String, to newName: String) -> String? {
        do {
            let renamed = try libraryStore.renameSaveFolder(from: oldID, to: newName)
            games = libraryStore.loadGames()
            return renamed
        } catch {
            showError(error.localizedDescription, title: "Rename Folder Failed")
            return nil
        }
    }

    public func setCustomArtwork(data: Data, kind: CustomArtworkKind, for game: GameEntry) {
        do {
            let updated = try libraryStore.setCustomArtwork(data: data, kind: kind, for: game)
            ArtworkLoader.shared.invalidate(forGameID: game.id)
            if let idx = games.firstIndex(where: { $0.id == updated.id }) {
                games[idx] = updated
            }
        } catch {
            showError(error.localizedDescription, title: "Artwork Failed")
        }
    }

    public func clearCustomArtwork(kind: CustomArtworkKind, for game: GameEntry) {
        do {
            let updated = try libraryStore.clearCustomArtwork(kind: kind, for: game)
            ArtworkLoader.shared.invalidate(forGameID: game.id)
            if let idx = games.firstIndex(where: { $0.id == updated.id }) {
                games[idx] = updated
            }
        } catch {
            showError(error.localizedDescription, title: "Artwork Failed")
        }
    }

    public func backupAllSaves() -> URL? {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let dst = libraryStore.exportsDir.appendingPathComponent("RenPlay-Saves-\(fmt.string(from: Date())).zip")
        do {
            _ = try libraryStore.backupAllSavesZip(to: dst)
            return dst
        } catch {
            showError(error.localizedDescription, title: "Backup Failed")
            return nil
        }
    }

    public func importUploadedArchive(
        at url: URL,
        password: String? = nil,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async -> Result<GameEntry, Error> {
        let store = libraryStore
        do {
            let entry = try await Task.detached(priority: .userInitiated) {
                try store.importGameArchive(from: url, password: password, progress: progress)
            }.value
            games.append(entry)
            return .success(entry)
        } catch {
            return .failure(error)
        }
    }

    public func saveSMBServer(_ server: SMBServerProfile, password: String) {
        do {
            smbServers = try libraryStore.upsertSMBServer(server, password: password)
            games = libraryStore.loadGames()
        } catch {
            showError(error.localizedDescription, title: "SMB Server Error")
        }
    }

    public func deleteSMBServer(_ server: SMBServerProfile) {
        do {
            smbServers = try libraryStore.deleteSMBServer(server)
            let before = appSettings.smbFavoriteFolders.count
            appSettings.smbFavoriteFolders.removeAll { $0.serverID == server.id }
            if appSettings.smbFavoriteFolders.count != before {
                saveAppSettings()
            }
        } catch {
            showError(error.localizedDescription, title: "SMB Server Error")
        }
    }

    private func beginOperation(
        title: String,
        status: String,
        initialProgress: Double = 0.02,
        gameID: UUID? = nil
    ) -> Bool {
        guard !isImporting && !isLaunching else { return false }
        isImporting = true
        importTitle = title
        importProgress = initialProgress
        importStatus = status
        activeOperationGameID = gameID
        return true
    }

    private func endOperation() {
        isImporting = false
        importTitle = "Importing"
        importProgress = 0
        importStatus = ""
        activeOperationGameID = nil
    }

    public func updateGameSMBSource(
        _ game: GameEntry,
        source: SMBGameSource,
        customPassword: String? = nil,
        resync: Bool
    ) async -> Bool {
        guard !isImporting && !isLaunching else { return false }
        do {
            let updatedGames = try libraryStore.updateGameSMBSource(game.id, source: source, customPassword: customPassword)
            games = updatedGames
            if resync, let updated = updatedGames.first(where: { $0.id == game.id }) {
                await refreshRemoteSMBGame(updated)
            }
            return true
        } catch {
            showError(error.localizedDescription, title: "SMB Update Failed")
            return false
        }
    }

    public func isFavoriteSMBFolder(serverID: UUID, share: String, path: String) -> Bool {
        let normalizedPath = SMBClient.normalizeRelativePath(path)
        return appSettings.smbFavoriteFolders.contains {
            $0.serverID == serverID
                && $0.share.caseInsensitiveCompare(share) == .orderedSame
                && $0.path == normalizedPath
        }
    }

    public func toggleFavoriteSMBFolder(
        server: SMBServerProfile,
        share: String,
        path: String,
        displayName: String? = nil
    ) {
        let normalizedPath = SMBClient.normalizeRelativePath(path)
        if let idx = appSettings.smbFavoriteFolders.firstIndex(where: {
            $0.serverID == server.id
                && $0.share.caseInsensitiveCompare(share) == .orderedSame
                && $0.path == normalizedPath
        }) {
            appSettings.smbFavoriteFolders.remove(at: idx)
        } else {
            let fallbackName = normalizedPath.isEmpty
                ? share
                : (normalizedPath.split(separator: "/").last.map(String.init) ?? share)
            let cleaned = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let entry = SMBFavoriteFolder(
                serverID: server.id,
                share: share,
                path: normalizedPath,
                displayName: (cleaned?.isEmpty == false) ? cleaned! : fallbackName
            )
            appSettings.smbFavoriteFolders.append(entry)
        }
        saveAppSettings()
    }

    public func importRemoteSMBGame(
        server: SMBServerProfile,
        password: String,
        share: String,
        remotePath: String,
        preferredName: String? = nil
    ) async -> Bool {
        guard beginOperation(title: "Adding SMB Game", status: "Indexing SMB game...", initialProgress: 0.02) else {
            return false
        }
        let store = libraryStore

        do {
            let entry = try await Task.detached(priority: .userInitiated) {
                try store.importRemoteSMBGame(
                    server: server,
                    password: password,
                    share: share,
                    remotePath: remotePath,
                    preferredName: preferredName
                ) { frac, msg in
                    Task { @MainActor in
                        guard self.isImporting else { return }
                        self.importProgress = frac
                        self.importStatus = msg
                    }
                }
            }.value
            games.append(entry)
            endOperation()
            return true
        } catch {
            endOperation()
            showError("Failed to add game: \(error.localizedDescription)", title: "SMB Error")
            return false
        }
    }

    public func importRemoteSMBArchive(
        server: SMBServerProfile,
        password: String,
        share: String,
        remotePath: String,
        fileName: String
    ) async -> Bool {
        guard beginOperation(title: "Importing Archive", status: "Downloading \(fileName)...", initialProgress: 0.02) else {
            return false
        }
        let store = libraryStore
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("renplay-smb-archive-\(UUID().uuidString)", isDirectory: true)
        let localArchiveURL = stagingDir.appendingPathComponent(fileName)
        var keepStagingForPassword = false

        defer {
            if !keepStagingForPassword {
                try? FileManager.default.removeItem(at: stagingDir)
            }
        }

        do {
            try await Task.detached(priority: .userInitiated) {
                try SMBClient.downloadFile(
                    server: server,
                    password: password,
                    share: share,
                    remotePath: remotePath,
                    to: localArchiveURL
                ) { frac, msg in
                    Task { @MainActor in
                        guard self.isImporting else { return }
                        self.importProgress = frac * 0.55
                        self.importStatus = msg
                    }
                }
            }.value

            importProgress = 0.55
            importStatus = "Extracting \(fileName)..."
            let entry = try await Task.detached(priority: .userInitiated) {
                try store.importGameArchive(from: localArchiveURL, preferredName: nil) { frac, name in
                    Task { @MainActor in
                        guard self.isImporting else { return }
                        self.importProgress = 0.55 + frac * 0.45
                        self.importStatus = name
                    }
                }
            }.value

            games.append(entry)
            endOperation()
            return true
        } catch ArchiveError.encryptedArchive {
            keepStagingForPassword = true
            endOperation()
            let item = PickedImportItem(
                url: localArchiveURL,
                deleteAfterImport: true,
                stopSecurityScope: { try? FileManager.default.removeItem(at: stagingDir) }
            )
            pendingArchivePassword = PendingArchivePasswordPrompt(
                item: item,
                preferredName: nil,
                errorHint: nil
            )
            return false
        } catch {
            endOperation()
            showError("Failed to import archive: \(error.localizedDescription)", title: "SMB Import Failed")
            return false
        }
    }

    public func refreshRemoteSMBGame(_ game: GameEntry) async {
        guard beginOperation(
            title: "Syncing Scripts",
            status: "Connecting to SMB share...",
            initialProgress: 0.03,
            gameID: game.id
        ) else {
            return
        }
        let store = libraryStore
        do {
            let updated = try await Task.detached(priority: .userInitiated) {
                try store.refreshRemoteSMBGame(game) { frac, msg in
                    Task { @MainActor in
                        guard self.isImporting else { return }
                        self.importProgress = frac
                        self.importStatus = msg
                    }
                }
            }.value
            ArtworkLoader.shared.invalidateAll()
            if let idx = games.firstIndex(where: { $0.id == updated.id }) {
                games[idx] = updated
            }
            endOperation()
        } catch {
            endOperation()
            showError("Failed to sync scripts: \(error.localizedDescription)", title: "Sync Failed")
        }
    }

    public var isDemoInstalled: Bool {
        libraryStore.existingDemoGame(in: games) != nil
    }

    public func category(for game: GameEntry) -> CustomGameCategory? {
        guard let cid = game.effectiveCategoryID else { return nil }
        return appSettings.categories.first { $0.id == cid }
    }

    public func addCategory(name: String, hexColor: UInt32) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        appSettings.categories.append(CustomGameCategory(id: UUID().uuidString, name: clean, hexColor: hexColor))
        saveAppSettings()
    }

    public func updateCategory(_ updated: CustomGameCategory) {
        let clean = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty,
              let idx = appSettings.categories.firstIndex(where: { $0.id == updated.id }) else {
            return
        }
        appSettings.categories[idx] = CustomGameCategory(id: updated.id, name: clean, hexColor: updated.hexColor)
        saveAppSettings()
    }

    public func deleteCategory(id: String) {
        appSettings.categories.removeAll { $0.id == id }
        saveAppSettings()
        var touched = false
        for idx in games.indices where games[idx].effectiveCategoryID == id {
            games[idx].setCategoryID(nil)
            touched = true
        }
        if touched {
            do {
                try libraryStore.saveGames(games)
            } catch {
                showError(error.localizedDescription, title: "Save Error")
            }
        }
    }

    public func moveCategories(from offsets: IndexSet, to destination: Int) {
        var list = appSettings.categories
        let moving = offsets.sorted().map { list[$0] }
        for idx in offsets.sorted(by: >) {
            list.remove(at: idx)
        }
        let adjusted = min(max(0, destination - offsets.filter { $0 < destination }.count), list.count)
        list.insert(contentsOf: moving, at: adjusted)
        appSettings.categories = list
        saveAppSettings()
    }

    public func resetCategoriesToDefaults() {
        appSettings.categories = CustomGameCategory.defaultCategories
        saveAppSettings()
    }

    public func installDemoGame() {
        guard !isImporting else { return }
        if let existing = libraryStore.existingDemoGame(in: games) {
            showError("'\(existing.displayName)' is already in your library.", title: "Demo Installed")
            return
        }
        let bundledDemoURL: URL? = Bundle.main.url(forResource: "TheQuestionDemo", withExtension: "zip")
            ?? {
                let direct = Bundle.main.bundleURL.appendingPathComponent("TheQuestionDemo.zip")
                return FileManager.default.fileExists(atPath: direct.path) ? direct : nil
            }()

        guard beginOperation(
            title: "Installing Demo",
            status: "Installing The Question (Demo)...",
            initialProgress: 0.25
        ) else { return }
        let store = libraryStore

        Task {
            do {
                let entry = try await Task.detached(priority: .userInitiated) {
                    try store.installDemoGame(fromArchiveURL: bundledDemoURL)
                }.value
                games.append(entry)
                endOperation()
            } catch let demoErr as DemoInstallError {
                endOperation()
                showError(demoErr.localizedDescription, title: "Demo Installed")
            } catch {
                endOperation()
                showError(error.localizedDescription, title: "Demo Failed")
            }
        }
    }

    public func importFiles(_ urls: [URL], deleteSourceAfterImport: Bool = false) {
        let items: [PickedImportItem] = urls.map { url in
            let accessed = url.startAccessingSecurityScopedResource()
            let cleanup: (@Sendable () -> Void)?
            if accessed {
                cleanup = { url.stopAccessingSecurityScopedResource() }
            } else {
                cleanup = nil
            }
            return PickedImportItem(url: url, deleteAfterImport: deleteSourceAfterImport, stopSecurityScope: cleanup)
        }
        importPickedItems(items)
    }

    public func importPickedItems(_ items: [PickedImportItem]) {
        guard !items.isEmpty else { return }
        guard beginOperation(title: "Importing", status: "Preparing import...", initialProgress: 0.0) else {
            for item in items {
                item.stopSecurityScope?()
            }
            return
        }
        let store = libraryStore

        Task {
            var errors: [String] = []
            var queuedPasswordPrompt: PendingArchivePasswordPrompt?
            for item in items {
                var shouldCleanup = true
                defer {
                    if shouldCleanup {
                        item.stopSecurityScope?()
                        if item.deleteAfterImport {
                            try? FileManager.default.removeItem(at: item.url)
                        }
                    }
                }
                do {
                    let entry: GameEntry = try await Task.detached(priority: .userInitiated) {
                        let fm = FileManager.default
                        var isDir: ObjCBool = false
                        fm.fileExists(atPath: item.url.path, isDirectory: &isDir)
                        if isDir.boolValue {
                            await MainActor.run {
                                guard self.isImporting else { return }
                                self.importStatus = "Copying \(item.url.lastPathComponent)..."
                            }
                            return try store.importGameFolder(from: item.url)
                        } else {
                            return try store.importGameArchive(from: item.url) { frac, name in
                                Task { @MainActor in
                                    guard self.isImporting else { return }
                                    self.importProgress = frac
                                    self.importStatus = name
                                }
                            }
                        }
                    }.value
                    games.append(entry)
                } catch ArchiveError.encryptedArchive, ArchiveError.wrongArchivePassword {
                    if queuedPasswordPrompt == nil {
                        shouldCleanup = false
                        queuedPasswordPrompt = PendingArchivePasswordPrompt(item: item, preferredName: nil, errorHint: nil)
                    } else {
                        errors.append("\(item.url.lastPathComponent): Password required (import one encrypted archive at a time).")
                    }
                } catch {
                    errors.append("\(item.url.lastPathComponent): \(error.localizedDescription)")
                }
            }
            endOperation()
            if let prompt = queuedPasswordPrompt {
                pendingArchivePassword = prompt
            } else if !errors.isEmpty {
                showError("Import failed for \(errors.joined(separator: "; "))", title: "Import Failed")
            }
        }
    }

    public func submitArchivePassword(_ password: String) {
        guard let prompt = pendingArchivePassword else { return }
        guard beginOperation(
            title: "Unlocking Archive",
            status: "Unlocking \(prompt.item.url.lastPathComponent)...",
            initialProgress: 0.02
        ) else { return }
        pendingArchivePassword = nil
        let store = libraryStore
        let archiveURL = prompt.item.url
        let preferredName = prompt.preferredName

        Task {
            do {
                let entry = try await Task.detached(priority: .userInitiated) {
                    try store.importGameArchive(
                        from: archiveURL,
                        preferredName: preferredName,
                        password: password
                    ) { frac, name in
                        Task { @MainActor in
                            guard self.isImporting else { return }
                            self.importProgress = frac
                            self.importStatus = name
                        }
                    }
                }.value
                prompt.item.stopSecurityScope?()
                if prompt.item.deleteAfterImport {
                    try? FileManager.default.removeItem(at: prompt.item.url)
                }
                games.append(entry)
                endOperation()
            } catch ArchiveError.wrongArchivePassword, ArchiveError.encryptedArchive {
                endOperation()
                pendingArchivePassword = PendingArchivePasswordPrompt(
                    item: prompt.item,
                    preferredName: prompt.preferredName,
                    errorHint: "Incorrect password. Please try again."
                )
            } catch {
                prompt.item.stopSecurityScope?()
                if prompt.item.deleteAfterImport {
                    try? FileManager.default.removeItem(at: prompt.item.url)
                }
                endOperation()
                showError("\(prompt.item.url.lastPathComponent): \(error.localizedDescription)", title: "Import Failed")
            }
        }
    }

    public func cancelArchivePasswordPrompt() {
        guard let prompt = pendingArchivePassword else { return }
        pendingArchivePassword = nil
        prompt.item.stopSecurityScope?()
        if prompt.item.deleteAfterImport {
            try? FileManager.default.removeItem(at: prompt.item.url)
        }
    }

    public func scanDropzones(silentIfEmpty: Bool = true) {
        let store = libraryStore
        let extraDirs = [
            documentsDir,
            documentsDir.appendingPathComponent("Inbox", isDirectory: true),
            documentsDir.appendingPathComponent("Import", isDirectory: true),
        ]
        if silentIfEmpty {
            guard !isImporting && !isLaunching else { return }
        } else {
            guard beginOperation(
                title: "Scanning Folder",
                status: "Scanning folders...",
                initialProgress: 0.02
            ) else { return }
        }
        Task {
            do {
                let count = try await Task.detached(priority: .userInitiated) {
                    try store.scanAndImportDropzones(additionalDirs: extraDirs) { frac, name in
                        Task { @MainActor in
                            guard self.isImporting else { return }
                            self.importProgress = frac
                            self.importStatus = name
                        }
                    }
                }.value
                if !silentIfEmpty { endOperation() }
                refreshLibrary()
                if !silentIfEmpty && count == 0 {
                    showError("No archives or game folders found in Documents, Inbox, or Import.", title: "Nothing Found")
                }
            } catch {
                if !silentIfEmpty { endOperation() }
                showError("Folder scan failed: \(error.localizedDescription)", title: "Import Failed")
            }
        }
    }

    public func downloadAndImport(urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            showError("Enter a valid http:// or https:// archive URL.", title: "Invalid URL")
            return
        }
        guard beginOperation(
            title: "Downloading",
            status: "Downloading \(url.lastPathComponent)...",
            initialProgress: 0.02
        ) else { return }

        Task {
            do {
                let (tmpURL, response) = try await URLSession.shared.download(from: url)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    try? FileManager.default.removeItem(at: tmpURL)
                    endOperation()
                    showError("Download failed: server returned HTTP \(http.statusCode).", title: "Download Failed")
                    return
                }
                let suggested = (response as? HTTPURLResponse)?.suggestedFilename
                    ?? (url.lastPathComponent.isEmpty ? "downloaded-game.zip" : url.lastPathComponent)
                let staged = FileManager.default.temporaryDirectory
                    .appendingPathComponent("renplay-dl-\(UUID().uuidString)-\(suggested)")
                try? FileManager.default.removeItem(at: staged)
                try FileManager.default.moveItem(at: tmpURL, to: staged)
                endOperation()
                importPickedItems([PickedImportItem(url: staged, deleteAfterImport: true)])
            } catch {
                endOperation()
                showError("Download failed: \(error.localizedDescription)", title: "Download Failed")
            }
        }
    }

    public func resolvedEngine(for game: GameEntry) -> EngineInfo? {
        switch game.settings.engineMode {
        case .pinned(let versionID):
            if let pinned = engines.first(where: { $0.id == versionID || $0.version == versionID }) {
                return pinned
            }
        case .auto:
            break
        }
        // Detection runs at import/sync time; re-scanning the game folder here would run on every grid render.
        let detected = game.detectedEngineVersion.flatMap(DetectedVersion.init(storedDescription:))
        return EngineSelector.selectEngine(
            detected: detected,
            available: engines,
            strategy: appSettings.defaultEngineStrategy
        )
    }

    public func launch(game: GameEntry, autoloadSlot: String? = nil) {
        guard !isLaunching && !isImporting else { return }
        guard let engine = resolvedEngine(for: game) else {
            showError("No matching Ren'Py engine is bundled to launch this game.", title: "Launch Failed")
            return
        }
        isLaunching = true
        launchStatus = game.remoteSource != nil
            ? "Checking SMB share..."
            : "Preparing Ren'Py \(engine.version)..."

        Task {
            do {
                try await launcher.launch(
                    game: game,
                    engine: engine,
                    appSettings: appSettings,
                    autoloadSlot: autoloadSlot
                ) { status in
                    Task { @MainActor in
                        self.launchStatus = status
                    }
                } onWillStartEngine: {
                    var updated = game
                    updated.lastPlayedAt = Date()
                    self.updateGame(updated)
                } onFailure: { msg in
                    self.isLaunching = false
                    self.launchStatus = ""
                    self.showError(msg, title: "Launch Failed")
                }
            } catch let launchError as LaunchError {
                isLaunching = false
                launchStatus = ""
                if case .smbUnavailable(let message, let needsResync) = launchError {
                    showSMBUnavailableAlert(
                        message: message,
                        game: game,
                        autoloadSlot: autoloadSlot,
                        needsResync: needsResync
                    )
                } else {
                    showError(launchError.localizedDescription, title: "Launch Failed")
                }
            } catch {
                isLaunching = false
                launchStatus = ""
                showError(error.localizedDescription, title: "Launch Failed")
            }
        }
    }
}
#endif
