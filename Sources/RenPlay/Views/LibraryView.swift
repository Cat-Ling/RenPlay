// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import RenPlayCore
import SwiftUI
import UniformTypeIdentifiers

private enum LibrarySortOrder: String, CaseIterable {
    case recent = "Recent"
    case name = "Title"
    case imported = "Added"
    case size = "Size"
}

struct LibraryView: View {
    @Bindable var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @State private var searchText = ""
    @State private var sortOrder: LibrarySortOrder = .recent
    @State private var filterCategoryID: String?
    @State private var activePickerMode: SideloadPickerMode?
    @State private var showImportOptions = false
    @State private var showWiFiUpload = false
    @State private var showURLDownload = false
    @State private var showSMBBrowser = false
    @State private var showStorageManager = false
    @State private var showCategoriesManager = false
    @State private var gamePendingDelete: GameEntry?
    @State private var gamePendingRename: GameEntry?
    @State private var renameText = ""
    @State private var gameSettingsTarget: GameEntry?
    @State private var smbEditTarget: GameEntry?
    @State private var exportedBackupURL: URL?

    private static let uncategorizedFilterID = "__uncategorized__"

    private var activeCategoriesWithCounts: [(category: CustomGameCategory, count: Int)] {
        appState.appSettings.categories.compactMap { cat in
            let c = appState.games.reduce(0) { $0 + ($1.effectiveCategoryID == cat.id ? 1 : 0) }
            return c > 0 ? (cat, c) : nil
        }
    }

    private var uncategorizedCount: Int {
        let validIDs = Set(appState.appSettings.categories.map(\.id))
        return appState.games.reduce(0) { total, g in
            if let cid = g.effectiveCategoryID, validIDs.contains(cid) {
                return total
            }
            return total + 1
        }
    }

    private var showCategoryStrip: Bool {
        !appState.games.isEmpty && (!activeCategoriesWithCounts.isEmpty || filterCategoryID != nil)
    }

    private var filteredGames: [GameEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var base = query.isEmpty
            ? appState.games
            : appState.games.filter { game in
                if game.displayName.localizedCaseInsensitiveContains(query) { return true }
                if game.folderName.localizedCaseInsensitiveContains(query) { return true }
                if let ver = game.gameVersion, ver.localizedCaseInsensitiveContains(query) { return true }
                if let formatted = game.formattedVersion, formatted.localizedCaseInsensitiveContains(query) { return true }
                if let eng = game.detectedEngineVersion, eng.localizedCaseInsensitiveContains(query) { return true }
                if let remote = game.remoteSource {
                    if remote.host.localizedCaseInsensitiveContains(query) { return true }
                    if remote.share.localizedCaseInsensitiveContains(query) { return true }
                }
                return false
            }
        if let filterCategoryID {
            if filterCategoryID == Self.uncategorizedFilterID {
                let validIDs = Set(appState.appSettings.categories.map(\.id))
                base = base.filter { g in
                    guard let cid = g.effectiveCategoryID else { return true }
                    return !validIDs.contains(cid)
                }
            } else {
                base = base.filter { $0.effectiveCategoryID == filterCategoryID }
            }
        }
        switch sortOrder {
        case .recent:
            return base.sorted { ($0.lastPlayedAt ?? $0.importedAt) > ($1.lastPlayedAt ?? $1.importedAt) }
        case .name:
            return base.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        case .imported:
            return base.sorted { $0.importedAt > $1.importedAt }
        case .size:
            return base.sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if appState.wifiServer.hasActiveTransfers && !showWiFiUpload {
                        wifiTransferBanner
                    }

                    if appState.games.isEmpty && !appState.isImporting {
                        emptyLibraryCard
                    } else if filteredGames.isEmpty {
                        if showCategoryStrip {
                            categoryFilterStrip
                        }
                        sectionHeaderBar
                        ContentUnavailableView {
                            Label("No Matching Games", systemImage: "magnifyingglass")
                        } description: {
                            Text("Try a different search term or category filter.")
                        } actions: {
                            Button("Clear Filters") {
                                searchText = ""
                                filterCategoryID = nil
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.top, 28)
                    } else {
                        if showCategoryStrip {
                            categoryFilterStrip
                        }
                        sectionHeaderBar
                        if appState.appSettings.libraryLayoutMode == .list {
                            listLayoutView
                        } else {
                            gridLayoutView
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .navigationTitle("Library")
            .searchable(text: $searchText, prompt: "Search")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu("Add Game", systemImage: "plus") {
                        importMenuItems
                    }
                    Menu("Library Options", systemImage: "ellipsis.circle") {
                        Button("Manage Categories", systemImage: "tag") {
                            showCategoriesManager = true
                        }
                        Button("Backup All Saves", systemImage: "externaldrive.badge.timemachine") {
                            exportedBackupURL = appState.backupAllSaves()
                        }
                        Button("Storage Manager", systemImage: "internaldrive") {
                            showStorageManager = true
                        }
                        Button("Scan Import Folder", systemImage: "arrow.clockwise") {
                            appState.scanDropzones(silentIfEmpty: false)
                        }
                    }
                }
            }
            .navigationDestination(for: GameEntry.self) { game in
                GameDetailView(appState: appState, gameID: game.id)
            }
            .confirmationDialog("Import Game", isPresented: $showImportOptions, titleVisibility: .visible) {
                importMenuItems
                Button("Cancel", role: .cancel) {}
            }
            .sheet(item: $activePickerMode) { mode in
                SideloadDocumentPicker(
                    mode: mode,
                    onPick: { items in
                        activePickerMode = nil
                        appState.importPickedItems(items)
                    },
                    onError: { msg in
                        activePickerMode = nil
                        appState.showError(msg, title: "Import Failed")
                    }
                )
            }
            .sheet(isPresented: $showWiFiUpload) {
                WiFiUploadSheetView(appState: appState)
            }
            .sheet(isPresented: $showURLDownload) {
                URLDownloadSheetView(appState: appState)
            }
            .sheet(isPresented: $showSMBBrowser) {
                SMBBrowserView(appState: appState)
            }
            .sheet(isPresented: $showStorageManager) {
                NavigationStack {
                    StorageManagerView(appState: appState)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") { showStorageManager = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $showCategoriesManager) {
                NavigationStack {
                    CategoriesSettingsView(appState: appState)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Done") { showCategoriesManager = false }
                            }
                        }
                }
            }
            .sheet(item: $gameSettingsTarget) { target in
                GameSettingsSheet(appState: appState, gameID: target.id)
            }
            .sheet(item: $smbEditTarget) { target in
                SMBGameSourceEditorSheet(appState: appState, gameID: target.id)
            }
            .alert("Rename Game", isPresented: Binding(
                get: { gamePendingRename != nil },
                set: { if !$0 { gamePendingRename = nil } }
            )) {
                TextField("Title", text: $renameText)
                Button("Save") {
                    let clean = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if var g = gamePendingRename, !clean.isEmpty {
                        g.displayName = clean
                        appState.updateGame(g)
                    }
                    gamePendingRename = nil
                }
                Button("Cancel", role: .cancel) { gamePendingRename = nil }
            }
            .alert("Backup Ready", isPresented: Binding(
                get: { exportedBackupURL != nil },
                set: { if !$0 { exportedBackupURL = nil } }
            )) {
                if let url = exportedBackupURL {
                    Button("Share Archive") {
                        exportedBackupURL = nil
                        SharePresenter.present(urls: [url], delay: 0.2)
                    }
                }
                Button("Done", role: .cancel) { exportedBackupURL = nil }
            } message: {
                if let url = exportedBackupURL {
                    Text("Saved to Exports/\(url.lastPathComponent)")
                }
            }
            .gameDeletionDialog(pending: $gamePendingDelete, appState: appState)
            .refreshable {
                await appState.refreshLibraryAsync()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    appState.scanDropzones(silentIfEmpty: true)
                }
            }
            .onChange(of: appState.appSettings) {
                appState.saveAppSettings()
            }
        }
    }

    @ViewBuilder
    private var wifiTransferBanner: some View {
        let activeJob = appState.wifiServer.jobs.first(where: { $0.phase == .receiving || $0.phase == .importing })
        Button {
            showWiFiUpload = true
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "wifi")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(activeJob?.filename ?? "Wi-Fi Transfer")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(activeJob.map { "\($0.phase == .importing ? "Importing" : "Uploading") · \(Int($0.progress * 100))%" } ?? appState.wifiServer.statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                if let activeJob {
                    ProgressView(value: activeJob.progress)
                }
            }
            .padding(12)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private var categoryFilterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                categoryFilterChip(
                    title: "All",
                    count: appState.games.count,
                    dotHex: nil,
                    isSelected: filterCategoryID == nil
                ) {
                    filterCategoryID = nil
                }

                ForEach(activeCategoriesWithCounts, id: \.category.id) { entry in
                    categoryFilterChip(
                        title: entry.category.name,
                        count: entry.count,
                        dotHex: entry.category.hexColor,
                        isSelected: filterCategoryID == entry.category.id
                    ) {
                        filterCategoryID = (filterCategoryID == entry.category.id) ? nil : entry.category.id
                    }
                }

                if uncategorizedCount > 0 && !activeCategoriesWithCounts.isEmpty {
                    categoryFilterChip(
                        title: "Uncategorized",
                        count: uncategorizedCount,
                        dotHex: nil,
                        isSelected: filterCategoryID == Self.uncategorizedFilterID
                    ) {
                        filterCategoryID = (filterCategoryID == Self.uncategorizedFilterID) ? nil : Self.uncategorizedFilterID
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func categoryFilterChip(
        title: String,
        count: Int,
        dotHex: UInt32?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let dotHex {
                    Circle()
                        .fill(isSelected ? Color.white : Color(hexColor: dotHex))
                        .frame(width: 6, height: 6)
                }
                Text("\(title) \(count)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isSelected ? Color(.systemBackground) : Color.primary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(isSelected ? Color.primary : Color(.secondarySystemFill))
            .clipShape(.capsule)
        }
        .buttonStyle(.plain)
    }

    private var sectionHeaderBar: some View {
        HStack(spacing: 8) {
            Text("\(filteredGames.count) \(filteredGames.count == 1 ? "Game" : "Games")")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()

            HStack(spacing: 2) {
                Button {
                    appState.appSettings.libraryLayoutMode = appState.appSettings.libraryLayoutMode == .list ? .grid : .list
                } label: {
                    Image(systemName: appState.appSettings.libraryLayoutMode == .list ? "square.grid.2x2" : "list.bullet")
                        .font(.subheadline)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                Menu {
                    ForEach(LibrarySortOrder.allCases, id: \.self) { order in
                        Button {
                            sortOrder = order
                        } label: {
                            if sortOrder == order {
                                Label(order.rawValue, systemImage: "checkmark")
                            } else {
                                Text(order.rawValue)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.subheadline)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
            }
            .foregroundStyle(.primary)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(.rect(cornerRadius: 8))
        }
    }

    private var emptyLibraryCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "books.vertical")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
            Text("No Games Imported")
                .font(.title3.weight(.semibold))
            Text("Import a Ren'Py archive, pick a folder, transfer over Wi-Fi, or browse a local network share.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("Import Game") { showImportOptions = true }
                    .buttonStyle(.borderedProminent)
                Button("Try Demo") { appState.installDemoGame() }
                    .buttonStyle(.bordered)
                    .disabled(appState.isDemoInstalled || appState.isImporting)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(.rect(cornerRadius: 16))
    }

    private var listLayoutView: some View {
        let items = filteredGames
        let engineMap = resolvedEngineMap(for: items)
        return LazyVStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, game in
                NavigationLink(value: game) {
                    GameListRowView(
                        game: game,
                        category: appState.category(for: game),
                        coverURLs: coverURLs(for: game),
                        resolvedEngine: engineMap[game.id]
                    )
                }
                .buttonStyle(.plain)
                .contextMenu { cardContextMenu(for: game) }

                if index < items.count - 1 {
                    Divider()
                        .padding(.leading, 68)
                }
            }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(.rect(cornerRadius: 12))
    }

    private var gridLayoutView: some View {
        let items = filteredGames
        let engineMap = resolvedEngineMap(for: items)
        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 145, maximum: 200), spacing: 12)],
            spacing: 16
        ) {
            ForEach(items) { game in
                NavigationLink(value: game) {
                    GameCardView(
                        game: game,
                        category: appState.category(for: game),
                        coverURLs: coverURLs(for: game),
                        resolvedEngine: engineMap[game.id]
                    )
                }
                .buttonStyle(.plain)
                .contextMenu { cardContextMenu(for: game) }
            }
        }
    }

    private func resolvedEngineMap(for games: [GameEntry]) -> [UUID: String] {
        var map: [UUID: String] = [:]
        map.reserveCapacity(games.count)
        for game in games {
            if let version = appState.resolvedEngine(for: game)?.version {
                map[game.id] = version
            }
        }
        return map
    }

    @ViewBuilder
    private func cardContextMenu(for game: GameEntry) -> some View {
        let newestSlot = appState.saveManager
            .listSaves(in: appState.libraryStore.saveDirectory(for: game))
            .filter { $0.renpySlotName != nil }
            .max(by: { $0.modifiedAt < $1.modifiedAt })?
            .renpySlotName
        if let newestSlot {
            Button("Resume", systemImage: "play.fill") {
                appState.launch(game: game, autoloadSlot: newestSlot)
            }
            Button("Main Menu", systemImage: "house") {
                appState.launch(game: game, autoloadSlot: nil)
            }
        } else {
            Button("Play", systemImage: "play.fill") {
                appState.launch(game: game)
            }
        }
        Button("Game Settings", systemImage: "gearshape") {
            gameSettingsTarget = game
        }
        if game.remoteSource != nil {
            Button("Edit SMB Source...", systemImage: "network") {
                smbEditTarget = game
            }
        }
        Button("Rename...", systemImage: "pencil") {
            renameText = game.displayName
            gamePendingRename = game
        }
        Menu("Category", systemImage: "tag") {
            Button {
                var copy = game
                copy.setCategoryID(nil)
                appState.updateGame(copy)
            } label: {
                if game.effectiveCategoryID == nil {
                    Label("None", systemImage: "checkmark")
                } else {
                    Text("None")
                }
            }
            ForEach(appState.appSettings.categories) { cat in
                Button {
                    var copy = game
                    copy.setCategoryID(cat.id)
                    appState.updateGame(copy)
                } label: {
                    if game.effectiveCategoryID == cat.id {
                        Label(cat.name, systemImage: "checkmark")
                    } else {
                        Text(cat.name)
                    }
                }
            }
            Divider()
            Button("Manage Categories...", systemImage: "slider.horizontal.3") {
                showCategoriesManager = true
            }
        }
        Divider()
        Button(
            game.remoteSource != nil ? "Remove from Library" : "Delete Game",
            systemImage: "trash",
            role: .destructive
        ) {
            gamePendingDelete = game
        }
    }

    @ViewBuilder
    private var importMenuItems: some View {
        Button("Choose Archive...", systemImage: "doc.zipper") {
            activePickerMode = .archiveCopy
        }
        Button("Open Archive in Place...", systemImage: "externaldrive.badge.plus") {
            activePickerMode = .archiveInPlace
        }
        Button("Choose Folder...", systemImage: "folder") {
            activePickerMode = .folder
        }
        Divider()
        Button("SMB Network Share", systemImage: "externaldrive.connected.to.line.below") {
            showSMBBrowser = true
        }
        Button("Wi-Fi Transfer", systemImage: "wifi") {
            showWiFiUpload = true
        }
        Button("Download from URL", systemImage: "arrow.down.circle") {
            showURLDownload = true
        }
        Button("Scan Import Folder", systemImage: "tray.and.arrow.down") {
            appState.scanDropzones(silentIfEmpty: false)
        }
    }

    private func coverURLs(for game: GameEntry) -> [URL] {
        let dir = appState.libraryStore.gameDirectory(for: game)
        return [game.customCoverPath, game.coverRelativePath]
            .compactMap { $0 }
            .map { dir.appendingPathComponent($0) }
    }
}

private struct GameListRowView: View {
    let game: GameEntry
    let category: CustomGameCategory?
    let coverURLs: [URL]
    let resolvedEngine: String?

    var body: some View {
        HStack(spacing: 12) {
            Color.clear
                .frame(width: 44, height: 44)
                .overlay {
                    GameArtworkView(
                        title: game.displayName,
                        accentHexColor: category?.hexColor,
                        candidateURLs: coverURLs,
                        fitPadding: 4,
                        gameID: game.id,
                        maxPixelSize: 140
                    )
                }
                .clipped()
                .clipShape(.rect(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if let category {
                        Circle()
                            .fill(Color(hexColor: category.hexColor))
                            .frame(width: 7, height: 7)
                    }
                    Text(game.displayName)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }

                Text(subtitleText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(.rect)
    }

    private var subtitleText: String {
        var parts: [String] = []
        if game.remoteSource != nil {
            parts.append("SMB")
        }
        if let ver = game.formattedVersion {
            parts.append(ver)
        } else if let eng = resolvedEngine ?? game.detectedEngineVersion {
            parts.append("Ren'Py \(eng)")
        }
        if let bytes = game.sizeBytes, bytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        }
        return parts.isEmpty ? "Ready" : parts.joined(separator: " · ")
    }
}

private struct GameCardView: View {
    let game: GameEntry
    let category: CustomGameCategory?
    let coverURLs: [URL]
    let resolvedEngine: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Cover sits in an overlay so wide aspect ratios cannot widen the grid column.
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 112)
                .overlay {
                    GameArtworkView(
                        title: game.displayName,
                        accentHexColor: category?.hexColor,
                        candidateURLs: coverURLs,
                        fitPadding: 8,
                        gameID: game.id,
                        maxPixelSize: 380
                    )
                }
                .clipped()
                .clipShape(.rect(cornerRadius: 12))

            if let category {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color(hexColor: category.hexColor))
                        .frame(width: 6, height: 6)
                    Text(game.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            } else {
                Text(game.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }

            Text(cardFooterText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contentShape(.rect(cornerRadius: 12))
    }

    private var cardFooterText: String {
        var parts: [String] = []
        if game.remoteSource != nil {
            parts.append("SMB")
        }
        if let ver = game.formattedVersion {
            parts.append(ver)
        } else if let eng = resolvedEngine ?? game.detectedEngineVersion {
            parts.append("Ren'Py \(eng)")
        }
        if let last = game.lastPlayedAt {
            parts.append(last.formatted(.relative(presentation: .numeric)))
        } else {
            parts.append("Never played")
        }
        return parts.joined(separator: " · ")
    }
}

extension Color {
    init(hexColor: UInt32?) {
        guard let hex = hexColor else {
            self = .accentColor
            return
        }
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0
        )
    }

    init(category: GameCategory?) {
        self.init(hexColor: category?.hexColor)
    }
}

extension View {
    func gameDeletionDialog(
        pending: Binding<GameEntry?>,
        appState: AppState,
        onDeleted: @escaping () -> Void = {}
    ) -> some View {
        let isPresented = Binding<Bool>(
            get: { pending.wrappedValue != nil },
            set: { if !$0 { pending.wrappedValue = nil } }
        )
        let title = if let game = pending.wrappedValue {
            game.remoteSource != nil ? "Remove \(game.displayName)?" : "Delete \(game.displayName)?"
        } else {
            ""
        }
        return confirmationDialog(
            title,
            isPresented: isPresented,
            titleVisibility: .visible,
            presenting: pending.wrappedValue
        ) { game in
            if game.remoteSource != nil {
                Button("Remove & Delete Saves", role: .destructive) {
                    appState.deleteGame(game, deleteSaves: true)
                    pending.wrappedValue = nil
                    onDeleted()
                }
                Button("Remove & Keep Saves") {
                    appState.deleteGame(game, deleteSaves: false)
                    pending.wrappedValue = nil
                    onDeleted()
                }
            } else {
                Button("Delete Game & Saves", role: .destructive) {
                    appState.deleteGame(game, deleteSaves: true)
                    pending.wrappedValue = nil
                    onDeleted()
                }
                Button("Delete Game & Keep Saves") {
                    appState.deleteGame(game, deleteSaves: false)
                    pending.wrappedValue = nil
                    onDeleted()
                }
            }
            Button("Cancel", role: .cancel) {
                pending.wrappedValue = nil
            }
        } message: { game in
            if game.remoteSource != nil {
                Text("Files on the network share are never modified. Kept saves remain available in Save Manager.")
            } else {
                Text("Kept saves remain available in Save Manager and reconnect automatically if you re-import this game.")
            }
        }
    }
}
#endif
