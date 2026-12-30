// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import RenPlayCore
import SwiftUI

struct SettingsView: View {
    @Bindable var appState: AppState
    var showDoneButton = false
    @Environment(\.dismiss) private var dismiss

    @State private var navPath: [SettingsRoute] = []
    @State private var searchText = ""
    @State private var totalStorageBytes: Int64?
    @State private var showSMBBrowser = false

    private var appVersionLabel: String {
        AppVersionInfo.shortLabel
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var searchResults: [SettingsSearchItem] {
        SettingsSearchCatalog.search(trimmedSearch)
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            Group {
                if !trimmedSearch.isEmpty {
                    searchResultsList
                } else {
                    rootCategoriesForm
                }
            }
            .navigationTitle("Settings")
            .searchable(text: $searchText, prompt: "Search settings & keywords")
            .navigationDestination(for: SettingsRoute.self) { route in
                destinationView(for: route)
            }
            .toolbar {
                if showDoneButton {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .task {
                await refreshStorageSummary()
            }
            .onChange(of: appState.appSettings) {
                appState.saveAppSettings()
            }
            .sheet(isPresented: $showSMBBrowser) {
                SMBBrowserView(appState: appState)
            }
        }
    }

    private var rootCategoriesForm: some View {
        Form {
            Section {
                categoryRow(
                    title: "Playback & Engine",
                    systemImage: "play.rectangle",
                    detail: "\(strategyShortLabel) · \(rotationShortLabel)"
                ) {
                    navPath.append(.playback)
                }

                categoryRow(
                    title: "Controls & Overlay",
                    systemImage: "slider.horizontal.3",
                    detail: appState.appSettings.gestures.isEnabled ? "Gestures On" : "Gestures Off"
                ) {
                    navPath.append(.controlsOverlay)
                }

                categoryRow(
                    title: "Saves & Screenshots",
                    systemImage: "externaldrive",
                    detail: "\(appState.appSettings.autoBackupCount) backups · \(screenshotShortLabel)"
                ) {
                    navPath.append(.savesScreenshots)
                }

                categoryRow(
                    title: "Categories",
                    systemImage: "tag",
                    detail: categoriesCountLabel
                ) {
                    navPath.append(.categories)
                }
            }

            Section {
                categoryRow(
                    title: "Storage & Transfers",
                    systemImage: "internaldrive",
                    detail: totalStorageBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                ) {
                    navPath.append(.storageManager)
                }

                categoryRow(
                    title: "SMB Network Shares",
                    systemImage: "externaldrive.connected.to.line.below",
                    detail: smbServerCountLabel
                ) {
                    showSMBBrowser = true
                }
            }

            Section {
                categoryRow(
                    title: "About & Diagnostics",
                    systemImage: "info.circle",
                    detail: appVersionLabel
                ) {
                    navPath.append(.aboutLicenses)
                }
            }
        }
    }

    @ViewBuilder
    private var searchResultsList: some View {
        let results = searchResults
        if results.isEmpty {
            ContentUnavailableView.search(text: trimmedSearch)
        } else {
            List(results) { item in
                Button {
                    handleSearchSelection(item)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: item.systemImage)
                            .font(.body)
                            .foregroundStyle(.tint)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Text("\(item.category.displayName) · \(item.subtitle)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func categoryRow(
        title: String,
        systemImage: String,
        detail: String?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Label(title, systemImage: systemImage)
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func handleSearchSelection(_ item: SettingsSearchItem) {
        switch item.route {
        case .smbShares:
            showSMBBrowser = true
        case .scanImport:
            appState.scanDropzones(silentIfEmpty: false)
        case .shareDiagnostics:
            AIHelp.share(appState: appState, game: nil)
        default:
            navPath.append(item.route)
        }
    }

    @ViewBuilder
    private func destinationView(for route: SettingsRoute) -> some View {
        switch route {
        case .playback:
            PlaybackSettingsView(appState: appState)
        case .renpyOptions:
            AdvancedRenPySettingsView(appState: appState)
        case .bundledEngines:
            BundledEnginesView(appState: appState)
        case .controlsOverlay:
            OverlayControlsSettingsView(appState: appState)
        case .touchGestures:
            TouchGesturesSettingsView(appState: appState)
        case .savesScreenshots:
            SavesAndScreenshotsSettingsView(appState: appState)
        case .storageManager:
            StorageManagerView(appState: appState)
        case .categories:
            CategoriesSettingsView(appState: appState)
        case .aboutLicenses:
            AboutAndDiagnosticsView(appState: appState)
        case .smbShares, .scanImport, .shareDiagnostics:
            EmptyView()
        }
    }

    private var strategyShortLabel: String {
        appState.appSettings.defaultEngineStrategy == .accurate ? "Closest" : "Latest"
    }

    private var rotationShortLabel: String {
        switch appState.appSettings.defaultRotation {
        case .auto: return "Auto"
        case .landscape: return "Landscape"
        case .portrait: return "Portrait"
        }
    }

    private var screenshotShortLabel: String {
        switch appState.appSettings.screenshotDestination {
        case .documents: return "Documents"
        case .photos: return "Photos"
        case .both: return "Both"
        }
    }

    private var smbServerCountLabel: String {
        let count = appState.smbServers.count
        if count == 0 { return "None" }
        return count == 1 ? "1 server" : "\(count) servers"
    }

    private var categoriesCountLabel: String {
        let count = appState.appSettings.categories.count
        if count == 0 { return "None" }
        return count == 1 ? "1" : "\(count)"
    }

    private func refreshStorageSummary() async {
        let store = appState.libraryStore
        let cacheURL = appState.launcher.cachedEnginesDirectory
        let docsDir = appState.documentsDir
        let total = await Task.detached(priority: .utility) {
            let cacheBytes = Self.directorySize(at: cacheURL)
            let thumbBytes = ThumbnailCache.shared.diskCacheBytes()
            return store.computeStorageBreakdown(
                engineCacheBytes: cacheBytes,
                thumbnailCacheBytes: thumbBytes,
                documentsDir: docsDir
            ).totalBytes
        }.value
        totalStorageBytes = total
    }

    nonisolated private static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        while let fileURL = enumerator.nextObject() as? URL {
            if let sz = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(sz)
            }
        }
        return total
    }
}

struct PlaybackSettingsView: View {
    @Bindable var appState: AppState

    var body: some View {
        Form {
            Section("Engine Defaults") {
                Picker("Engine Matching", selection: $appState.appSettings.defaultEngineStrategy) {
                    Text("Closest Version").tag(EngineSelectionStrategy.accurate)
                    Text("Latest in Branch").tag(EngineSelectionStrategy.latest)
                }
                Picker("Default Rotation", selection: $appState.appSettings.defaultRotation) {
                    Text("Auto").tag(GameOrientation.auto)
                    Text("Landscape").tag(GameOrientation.landscape)
                    Text("Portrait").tag(GameOrientation.portrait)
                }
                Toggle("Allow Network by Default", isOn: $appState.appSettings.globalAllowNetwork)
            }

            Section("Audio") {
                HStack(spacing: 12) {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundStyle(.secondary)
                    Slider(value: $appState.appSettings.renpyMasterVolume, in: 0...1, step: 0.05)
                    Text("\(Int(appState.appSettings.renpyMasterVolume * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
            }

            Section {
                NavigationLink("Global Ren'Py Options") {
                    AdvancedRenPySettingsView(appState: appState)
                }
                NavigationLink {
                    BundledEnginesView(appState: appState)
                } label: {
                    HStack {
                        Text("Bundled Engines")
                        Spacer()
                        Text("\(appState.engines.count)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Playback & Engine")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct OverlayControlsSettingsView: View {
    @Bindable var appState: AppState

    var body: some View {
        Form {
            Section("In-Game Overlay") {
                Toggle("Show In-Game Overlay", isOn: $appState.appSettings.showOverlayByDefault)
                Toggle("Show Quick Bar", isOn: $appState.appSettings.showQuickBar)
                Toggle("Show FPS Counter", isOn: $appState.appSettings.showFPSOverlay)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Overlay Opacity")
                        Spacer()
                        Text("\(Int(appState.appSettings.overlayOpacity * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $appState.appSettings.overlayOpacity, in: 0.35...1.0, step: 0.05)
                }
            }

            Section("Virtual Mouse") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Virtual Mouse Speed")
                        Spacer()
                        Text(String(format: "%.1fx", appState.appSettings.virtualMouseSpeed))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $appState.appSettings.virtualMouseSpeed, in: 0.4...2.5, step: 0.1)
                }
            }

            Section("Gestures") {
                NavigationLink {
                    TouchGesturesSettingsView(appState: appState)
                } label: {
                    HStack {
                        Text("Touch Gestures")
                        Spacer()
                        Text(appState.appSettings.gestures.isEnabled ? "On" : "Off")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Controls & Overlay")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SavesAndScreenshotsSettingsView: View {
    @Bindable var appState: AppState

    var body: some View {
        Form {
            Section("Screenshots") {
                Picker("Save Screenshots To", selection: $appState.appSettings.screenshotDestination) {
                    ForEach(ScreenshotDestination.allCases, id: \.self) { dest in
                        Text(dest.displayName).tag(dest)
                    }
                }
            }

            Section {
                Stepper(
                    "Backups Kept: \(appState.appSettings.autoBackupCount)",
                    value: $appState.appSettings.autoBackupCount,
                    in: 0...10
                )
            } header: {
                Text("Backups")
            } footer: {
                Text("Automatic backups run on launch only when saves changed, capped at 150 MB per game.")
            }

            Section {
                NavigationLink("Storage Manager") {
                    StorageManagerView(appState: appState)
                }
            }
        }
        .navigationTitle("Saves & Screenshots")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct BundledEnginesView: View {
    let appState: AppState

    var body: some View {
        List {
            if appState.engines.isEmpty {
                ContentUnavailableView(
                    "No Engines Bundled",
                    systemImage: "shippingbox",
                    description: Text("No Ren'Py runtime frameworks were found inside the app bundle.")
                )
            } else {
                ForEach(appState.engines) { engine in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Ren'Py \(engine.version)")
                                .font(.body.weight(.medium))
                            Text("Python \(engine.pythonVersion) · \(engine.sdlVersion)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(engine.frameworkName)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .navigationTitle("Bundled Engines")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AboutAndDiagnosticsView: View {
    @Bindable var appState: AppState
    @State private var confirmResetSettings = false
    @State private var showLicenseSheet = false

    private var appVersion: String {
        AppVersionInfo.detailedLabel
    }

    private var bundleID: String {
        Bundle.main.bundleIdentifier ?? "com.catling.RenPlay"
    }

    var body: some View {
        Form {
            Section("App") {
                LabeledContent("Version", value: appVersion)
                LabeledContent("Bundle ID", value: bundleID)
                NavigationLink("Bundled Engines (\(appState.engines.count))") {
                    BundledEnginesView(appState: appState)
                }
            }

            Section("Support & Testing") {
                AIHelpButton(appState: appState, game: nil)
                if appState.isDemoInstalled {
                    Label("Demo Game Installed", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                } else {
                    Button("Install Demo Game (The Question)") {
                        appState.installDemoGame()
                    }
                    .disabled(appState.isImporting)
                }
            }

            Section("Reset") {
                Button("Reset Settings to Defaults", role: .destructive) {
                    confirmResetSettings = true
                }
            }

            Section("Legal") {
                Button("Licenses") {
                    showLicenseSheet = true
                }
            }
        }
        .navigationTitle("About & Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Reset Settings to Defaults?",
            isPresented: $confirmResetSettings,
            titleVisibility: .visible
        ) {
            Button("Reset Settings", role: .destructive) {
                let preservedFavorites = appState.appSettings.smbFavoriteFolders
                let preservedCategories = appState.appSettings.categories
                var defaults = AppSettings()
                defaults.smbFavoriteFolders = preservedFavorites
                defaults.categories = preservedCategories
                appState.appSettings = defaults
                appState.saveAppSettings()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Restores global preferences to default values. Your games, saves, categories, SMB servers, and favorite folders are kept.")
        }
        .sheet(isPresented: $showLicenseSheet) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("RenPlay")
                            .font(.title2.bold())
                        Text("Copyright (C) 2026 RenPlay Contributors")
                        Text("This program is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.")
                        Text("Includes libsmb2 (LGPL-2.1-or-later), MobileVLCKit / libvlc (LGPL-2.1-or-later), MetalANGLE (BSD-3-Clause), and Zstandard (BSD-3-Clause). Compatibility patches include fixes ported from JoiPlay's Ren'Py fork (MIT).")
                            .font(.footnote)
                        Text("RenPlay is an independent open-source project and is not affiliated with Ren'Py.")
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                }
                .navigationTitle("Licenses")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Close") { showLicenseSheet = false }
                    }
                }
            }
        }
    }
}

struct AdvancedRenPySettingsView: View {
    @Bindable var appState: AppState
    @State private var showVariantPicker = false

    var body: some View {
        Form {
            Section("Global Ren'Py Options") {
                Toggle("Developer Mode", isOn: $appState.appSettings.globalDeveloperMode)
                Toggle("Enable Console", isOn: $appState.appSettings.globalEnableConsole)
                Toggle("Use Less Memory", isOn: $appState.appSettings.globalLowMemory)
                Toggle("Less Screen Updates", isOn: $appState.appSettings.globalLessUpdates)
                Toggle("Force Rollback", isOn: $appState.appSettings.globalForceRollback)
                Toggle("Force Skip", isOn: $appState.appSettings.globalForceSkip)
                Toggle("Skip Unseen Text", isOn: $appState.appSettings.globalForceUnseenSkip)
                Toggle("Transparent Textboxes", isOn: $appState.appSettings.globalTransparentTextboxes)
                Toggle("Allow Network Access", isOn: $appState.appSettings.globalAllowNetwork)
                Toggle("Compatibility Patches", isOn: $appState.appSettings.globalCompatibilityPatches)
                Toggle("Override Device Variant", isOn: $appState.appSettings.globalOverrideVariant)
                Button("Select Variants") {
                    showVariantPicker = true
                }
                .disabled(!appState.appSettings.globalOverrideVariant)
            }
        }
        .navigationTitle("Global Ren'Py Options")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showVariantPicker) {
            VariantSelectionSheet(selectedVariants: $appState.appSettings.globalSelectedVariants)
        }
    }
}

struct TouchGesturesSettingsView: View {
    @Bindable var appState: AppState

    var body: some View {
        Form {
            Section {
                Toggle("Enable Touch Gestures", isOn: $appState.appSettings.gestures.isEnabled)
            } footer: {
                Text("Uses multi-finger taps and swipes so single-finger dialogue advancement and choices remain instant.")
            }

            Section("Taps") {
                actionPicker("Two-Finger Tap", selection: $appState.appSettings.gestures.twoFingerTap)
                actionPicker("Three-Finger Tap", selection: $appState.appSettings.gestures.threeFingerTap)
            }
            .disabled(!appState.appSettings.gestures.isEnabled)

            Section("Two-Finger Swipes") {
                actionPicker("Swipe Left", selection: $appState.appSettings.gestures.twoFingerSwipeLeft)
                actionPicker("Swipe Right", selection: $appState.appSettings.gestures.twoFingerSwipeRight)
                actionPicker("Swipe Up", selection: $appState.appSettings.gestures.twoFingerSwipeUp)
                actionPicker("Swipe Down", selection: $appState.appSettings.gestures.twoFingerSwipeDown)
            }
            .disabled(!appState.appSettings.gestures.isEnabled)

            Section {
                Button("Reset to Defaults") {
                    appState.appSettings.gestures = GestureProfile()
                }
            }
        }
        .navigationTitle("Touch Gestures")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func actionPicker(_ title: String, selection: Binding<GestureAction>) -> some View {
        Picker(title, selection: selection) {
            ForEach(GestureAction.allCases, id: \.self) { action in
                Text(action.displayName).tag(action)
            }
        }
    }
}

struct CategoriesSettingsView: View {
    @Bindable var appState: AppState
    @State private var editorTarget: CategoryEditorTarget?
    @State private var confirmRestoreDefaults = false

    private enum CategoryEditorTarget: Identifiable {
        case create
        case edit(CustomGameCategory)

        var id: String {
            switch self {
            case .create: return "create"
            case .edit(let cat): return "edit:\(cat.id)"
            }
        }
    }

    var body: some View {
        List {
            if appState.appSettings.categories.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No Categories", systemImage: "tag")
                    } description: {
                        Text("Add custom categories to organize your library.")
                    } actions: {
                        Button("Add Category") {
                            editorTarget = .create
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            } else {
                Section {
                    ForEach(appState.appSettings.categories) { cat in
                        Button {
                            editorTarget = .edit(cat)
                        } label: {
                            HStack(spacing: 12) {
                                Circle()
                                    .fill(Color(hexColor: cat.hexColor))
                                    .frame(width: 12, height: 12)
                                Text(cat.name)
                                    .foregroundStyle(.primary)
                                Spacer()
                                let count = gameCount(for: cat.id)
                                Text("\(count)")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { appState.appSettings.categories[$0].id }
                        for id in ids {
                            appState.deleteCategory(id: id)
                        }
                    }
                    .onMove { offsets, dest in
                        appState.moveCategories(from: offsets, to: dest)
                    }
                } footer: {
                    Text("Tap a category to rename or recolor it. Deleting a category removes it from assigned games without deleting the games.")
                }
            }

            Section {
                Button("Restore Default Categories") {
                    confirmRestoreDefaults = true
                }
            }
        }
        .navigationTitle("Categories")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !appState.appSettings.categories.isEmpty {
                    EditButton()
                }
                Button("Add", systemImage: "plus") {
                    editorTarget = .create
                }
            }
        }
        .sheet(item: $editorTarget) { target in
            switch target {
            case .create:
                CategoryEditorSheet(existing: nil) { name, hex in
                    appState.addCategory(name: name, hexColor: hex)
                }
            case .edit(let cat):
                CategoryEditorSheet(existing: cat) { name, hex in
                    appState.updateCategory(CustomGameCategory(id: cat.id, name: name, hexColor: hex))
                }
            }
        }
        .confirmationDialog(
            "Restore Default Categories?",
            isPresented: $confirmRestoreDefaults,
            titleVisibility: .visible
        ) {
            Button("Restore Defaults", role: .destructive) {
                appState.resetCategoriesToDefaults()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Replaces your category list with Playing, Completed, Backlog, Favorites, Paused, and Dropped.")
        }
    }

    private func gameCount(for categoryID: String) -> Int {
        appState.games.reduce(0) { $0 + ($1.effectiveCategoryID == categoryID ? 1 : 0) }
    }
}

private struct CategoryEditorSheet: View {
    let existing: CustomGameCategory?
    let onSave: (String, UInt32) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var selectedHex: UInt32 = CustomGameCategory.paletteHexColors[0]

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Category name", text: $name)
                }

                Section("Color") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 14) {
                        ForEach(CustomGameCategory.paletteHexColors, id: \.self) { hex in
                            Button {
                                selectedHex = hex
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(Color(hexColor: hex))
                                        .frame(width: 34, height: 34)
                                    if selectedHex == hex {
                                        Image(systemName: "checkmark")
                                            .font(.caption.bold())
                                            .foregroundStyle(.white)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            .navigationTitle(existing == nil ? "New Category" : "Edit Category")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        onSave(trimmedName, selectedHex)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(trimmedName.isEmpty)
                }
            }
            .onAppear {
                if let existing {
                    name = existing.name
                    selectedHex = existing.hexColor
                }
            }
        }
    }
}

struct StorageManagerView: View {
    @Bindable var appState: AppState
    @State private var breakdown: StorageBreakdown?
    @State private var confirmClearBackups = false
    @State private var pendingDeleteGame: GameEntry?
    @State private var copiedDocsPath = false
    @State private var artworkRefreshNote: String?
    @State private var metadataRefreshNote: String?
    @State private var showRefreshMetadataDialog = false

    var body: some View {
        List {
            if let breakdown {
                Section("Summary") {
                    storageBar(breakdown)
                        .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                    usageRow(title: "Total Used", bytes: breakdown.totalBytes, bold: true)
                    usageRow(title: "Games", bytes: breakdown.totalGamesBytes)
                    usageRow(title: "Saves", bytes: breakdown.savesBytes)
                    usageRow(title: "Backups", bytes: breakdown.backupsBytes)
                    usageRow(title: "Screenshots", bytes: breakdown.screenshotsBytes)
                    usageRow(title: "Thumbnail Cache", bytes: breakdown.thumbnailCacheBytes)
                    usageRow(title: "Exports", bytes: breakdown.exportsBytes)
                    usageRow(title: "Engine Cache", bytes: breakdown.engineCacheBytes)
                }

                Section("Games") {
                    if breakdown.games.isEmpty {
                        Text("No games installed")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(breakdown.games) { item in
                            HStack(spacing: 8) {
                                Text(item.title)
                                    .lineLimit(1)
                                if item.isRemote {
                                    Text("SMB")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(item.isRemote ? "Remove" : "Delete", role: .destructive) {
                                    pendingDeleteGame = item.game
                                }
                            }
                        }
                    }
                }

                Section("Cleanup") {
                    Button("Clear Thumbnail Cache", role: .destructive) {
                        ThumbnailCache.shared.clearAllCaches()
                        ArtworkLoader.shared.invalidateAll()
                        Task { await reload() }
                    }
                    .disabled(breakdown.thumbnailCacheBytes == 0)
                    Button("Clear Engine Cache", role: .destructive) {
                        do {
                            try appState.launcher.clearEngineCache()
                            Task { await reload() }
                        } catch {
                            appState.showError(error.localizedDescription, title: "Cleanup Failed")
                        }
                    }
                    Button("Clear All Backups", role: .destructive) {
                        confirmClearBackups = true
                    }
                    .disabled(breakdown.backupsBytes == 0)
                    Button("Clear Saved Screenshots", role: .destructive) {
                        do {
                            try appState.libraryStore.clearScreenshots(in: appState.documentsDir)
                            Task { await reload() }
                        } catch {
                            appState.showError(error.localizedDescription, title: "Cleanup Failed")
                        }
                    }
                    .disabled(breakdown.screenshotsBytes == 0)
                    Button("Clear Exported Archives", role: .destructive) {
                        do {
                            try appState.libraryStore.clearExports()
                            Task { await reload() }
                        } catch {
                            appState.showError(error.localizedDescription, title: "Cleanup Failed")
                        }
                    }
                    .disabled(breakdown.exportsBytes == 0)
                }

                Section("Library Maintenance") {
                    Button {
                        Task {
                            artworkRefreshNote = nil
                            let summary = await appState.refreshAllGameArtwork()
                            if summary.smbOfflineCount > 0 {
                                artworkRefreshNote = "Updated \(summary.updatedCount) of \(summary.totalGames) games (\(summary.smbOfflineCount) SMB share\(summary.smbOfflineCount == 1 ? "" : "s") offline). Custom covers are kept."
                            } else {
                                artworkRefreshNote = "Updated \(summary.updatedCount) of \(summary.totalGames) games. Custom covers are kept."
                            }
                            await reload()
                        }
                    } label: {
                        HStack {
                            Label(
                                appState.isRefreshingArtwork ? "Refreshing Artwork..." : "Refresh All Game Artwork",
                                systemImage: "photo.on.rectangle.angled"
                            )
                            Spacer()
                            if appState.isRefreshingArtwork {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(appState.isRefreshingArtwork || appState.games.isEmpty)

                    if appState.isRefreshingArtwork {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: appState.artworkRefreshProgress)
                            if !appState.artworkRefreshStatus.isEmpty {
                                Text(appState.artworkRefreshStatus)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    } else if let artworkRefreshNote {
                        Text(artworkRefreshNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        showRefreshMetadataDialog = true
                    } label: {
                        HStack {
                            Label(
                                appState.isRefreshingMetadata ? "Refreshing Metadata..." : "Refresh Game Metadata",
                                systemImage: "arrow.triangle.2.circlepath"
                            )
                            Spacer()
                            if appState.isRefreshingMetadata {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(appState.isRefreshingMetadata || appState.games.isEmpty)

                    if appState.isRefreshingMetadata {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: appState.metadataRefreshProgress)
                            if !appState.metadataRefreshStatus.isEmpty {
                                Text(appState.metadataRefreshStatus)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    } else if let metadataRefreshNote {
                        Text(metadataRefreshNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Files & Import") {
                    Button("Scan Import Folder") {
                        appState.scanDropzones(silentIfEmpty: false)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Documents Path")
                            .font(.subheadline)
                        Text(appState.documentsDir.path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Button(copiedDocsPath ? "Copied" : "Copy Path") {
                        UIPasteboard.general.string = appState.documentsDir.path
                        copiedDocsPath = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copiedDocsPath = false
                        }
                    }
                }
            } else {
                ProgressView("Calculating...")
            }
        }
        .navigationTitle("Storage Manager")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
        .refreshable { await reload() }
        .gameDeletionDialog(pending: $pendingDeleteGame, appState: appState) {
            Task { await reload() }
        }
        .confirmationDialog(
            "Clear All Save Backups?",
            isPresented: $confirmClearBackups,
            titleVisibility: .visible
        ) {
            Button("Clear Backups", role: .destructive) {
                do {
                    try appState.libraryStore.clearAllBackups()
                    Task { await reload() }
                } catch {
                    appState.showError(error.localizedDescription, title: "Cleanup Failed")
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes rotated backup ZIPs across all games. Active save slots are not deleted.")
        }
        .confirmationDialog(
            "Refresh Game Metadata",
            isPresented: $showRefreshMetadataDialog,
            titleVisibility: .visible
        ) {
            Button("Update Titles, Versions & Engine") {
                runMetadataRefresh(updateTitles: true)
            }
            Button("Versions & Engine Only (Keep Titles)") {
                runMetadataRefresh(updateTitles: false)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Re-reads game scripts (.rpy and compiled .rpyc) to update metadata and save correlation keys.")
        }
    }

    private func runMetadataRefresh(updateTitles: Bool) {
        Task {
            metadataRefreshNote = nil
            let s = await appState.refreshAllGameMetadata(updateTitles: updateTitles)
            metadataRefreshNote = "Scanned \(s.totalGames) games: \(s.titlesUpdated) title\(s.titlesUpdated == 1 ? "" : "s"), \(s.versionsUpdated) version\(s.versionsUpdated == 1 ? "" : "s"), \(s.enginesUpdated) engine\(s.enginesUpdated == 1 ? "" : "s") updated."
            await reload()
        }
    }

    private func storageBar(_ b: StorageBreakdown) -> some View {
        let total = max(1, b.totalBytes)
        return GeometryReader { geo in
            HStack(spacing: 2) {
                barSlice(color: .blue, fraction: Double(b.totalGamesBytes) / Double(total), width: geo.size.width)
                barSlice(color: .green, fraction: Double(b.savesBytes + b.backupsBytes) / Double(total), width: geo.size.width)
                barSlice(color: .teal, fraction: Double(b.screenshotsBytes) / Double(total), width: geo.size.width)
                barSlice(color: .orange, fraction: Double(b.engineCacheBytes) / Double(total), width: geo.size.width)
                barSlice(color: .pink, fraction: Double(b.thumbnailCacheBytes) / Double(total), width: geo.size.width)
                barSlice(color: .purple, fraction: Double(b.exportsBytes) / Double(total), width: geo.size.width)
            }
            .frame(height: 12)
            .background(Color(.tertiarySystemFill))
            .clipShape(.capsule)
        }
        .frame(height: 12)
    }

    @ViewBuilder
    private func barSlice(color: Color, fraction: Double, width: CGFloat) -> some View {
        if fraction > 0.005 {
            Rectangle()
                .fill(color)
                .frame(width: max(4, width * fraction))
        }
    }

    private func usageRow(title: String, bytes: Int64, bold: Bool = false) -> some View {
        HStack {
            Text(title)
                .fontWeight(bold ? .semibold : .regular)
            Spacer()
            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func reload() async {
        let store = appState.libraryStore
        let cacheURL = appState.launcher.cachedEnginesDirectory
        let docsDir = appState.documentsDir
        breakdown = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var cacheBytes: Int64 = 0
            if let enumerator = fm.enumerator(at: cacheURL, includingPropertiesForKeys: [.fileSizeKey]) {
                while let url = enumerator.nextObject() as? URL {
                    if let sz = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                        cacheBytes += Int64(sz)
                    }
                }
            }
            let thumbBytes = ThumbnailCache.shared.diskCacheBytes()
            return store.computeStorageBreakdown(
                engineCacheBytes: cacheBytes,
                thumbnailCacheBytes: thumbBytes,
                documentsDir: docsDir
            )
        }.value
    }
}
#endif
