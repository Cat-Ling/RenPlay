// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import CRenPlayBridge
import Darwin
import Foundation
import RenPlayCore
import SwiftUI
import UIKit

public enum LaunchError: Error, LocalizedError, Sendable {
    case missingEngineArchive(String)
    case missingFramework(String)
    case missingGameFolder(String)
    case invalidGameFolder(String)
    case smbUnavailable(message: String, needsResync: Bool)
    case engineFailure(String)

    public var errorDescription: String? {
        switch self {
        case .missingEngineArchive(let name):
            return "Bundled engine archive missing: \(name)"
        case .missingFramework(let name):
            return "Bundled engine framework missing: \(name)"
        case .missingGameFolder(let title):
            return "Game folder for '\(title)' could not be found on disk. The listing has been kept in your library."
        case .invalidGameFolder(let title):
            return "Game folder for '\(title)' does not contain playable Ren'Py files (game/, .rpy, .rpyc, or .rpa)."
        case .smbUnavailable(let message, _):
            return message
        case .engineFailure(let detail):
            return detail
        }
    }
}

@MainActor
public final class EngineLauncher {
    private let libraryStore: LibraryStore
    private let saveManager: SaveManager
    private var overlayWindow: GameOverlayWindow?
    private var launchSplashWindow: GameLaunchSplashWindow?
    private var overlayPollTimer: Timer?
    private var sdlAppearedAt: CFTimeInterval?

    public init(libraryStore: LibraryStore, saveManager: SaveManager) {
        self.libraryStore = libraryStore
        self.saveManager = saveManager
    }

    public var cachedEnginesDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("RenPlay/Engines", isDirectory: true)
    }

    public func clearEngineCache() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: cachedEnginesDirectory.path) {
            try fm.removeItem(at: cachedEnginesDirectory)
        }
    }

    public func engineCacheSizeBytes() -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: cachedEnginesDirectory, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        while let url = enumerator.nextObject() as? URL {
            if let sz = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(sz)
            }
        }
        return total
    }

    public func launch(
        game: GameEntry,
        engine: EngineInfo,
        appSettings: AppSettings,
        autoloadSlot: String? = nil,
        statusUpdate: @escaping @Sendable (String) -> Void,
        onWillStartEngine: @MainActor @escaping () -> Void = {},
        onFailure: @MainActor @escaping (String) -> Void
    ) async throws {
        let fm = FileManager.default
        let gameDir = libraryStore.gameDirectory(for: game)

        // Pre-flight checks run before unpacking, touching UIKit windows, or calling dlopen.
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: gameDir.path, isDirectory: &isDir), isDir.boolValue else {
            if game.remoteSource != nil {
                throw LaunchError.smbUnavailable(
                    message: "Local SMB script index for '\(game.displayName)' is missing. Tap Sync Scripts to rebuild it. Your game listing has been kept.",
                    needsResync: true
                )
            }
            throw LaunchError.missingGameFolder(game.displayName)
        }

        if game.remoteSource == nil, !Self.localFolderHasRenPyContent(at: gameDir) {
            throw LaunchError.invalidGameFolder(game.displayName)
        }
        if game.remoteSource == nil {
            Self.healDemoFontsIfNeeded(in: gameDir)
        }

        var smbMounted = false
        defer {
            if smbMounted {
                renplay_clear_smb_mount()
            }
        }

        if let remote = game.remoteSource {
            statusUpdate("Checking SMB share \(remote.host)/\(remote.share)...")
            let password = libraryStore.smbPassword(for: remote)
            let verifyError: LaunchError? = await Task.detached(priority: .userInitiated) {
                do {
                    try SMBClient.verifyRemoteGameAccessible(
                        source: remote,
                        password: password,
                        localGameDir: gameDir
                    )
                    return nil
                } catch let smbErr as SMBError {
                    return LaunchError.smbUnavailable(
                        message: smbErr.localizedDescription,
                        needsResync: smbErr.suggestedRecovery == .syncScripts
                    )
                } catch {
                    return LaunchError.smbUnavailable(
                        message: "Unable to verify SMB share: \(error.localizedDescription)",
                        needsResync: false
                    )
                }
            }.value
            if let verifyError {
                throw verifyError
            }

            statusUpdate("Connecting to \(remote.host)/\(remote.share)...")
            let connectError: String? = await Task.detached(priority: .userInitiated) {
                var errBuf = [CChar](repeating: 0, count: 512)
                let rc: Int32 = remote.host.withCString { cHost in
                    remote.share.withCString { cShare in
                        remote.remotePath.withCString { cBase in
                            remote.username.withCString { cUser in
                                password.withCString { cPass in
                                    remote.domain.withCString { cDomain in
                                        renplay_configure_smb_mount(
                                            cHost,
                                            Int32(remote.port),
                                            cShare,
                                            cBase,
                                            cUser,
                                            cPass,
                                            cDomain,
                                            remote.isGuest ? 1 : 0,
                                            &errBuf,
                                            errBuf.count
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
                if rc < 0 {
                    let bytes = errBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                    let msg = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    return msg.isEmpty ? "SMB connection failed (error \(rc))." : msg
                }
                return nil
            }.value
            if let connectError {
                renplay_clear_smb_mount()
                throw LaunchError.smbUnavailable(
                    message: "Unable to mount SMB share: \(connectError) Your game listing has been kept.",
                    needsResync: false
                )
            }
            smbMounted = true
        } else {
            renplay_clear_smb_mount()
        }

        let engineRoot = cachedEnginesDirectory.appendingPathComponent(engine.version, isDirectory: true)
        let cacheStamp = engine.engineSha256 ?? engine.releaseTag
        let markerURL = engineRoot.appendingPathComponent(".ready_\(cacheStamp)")

        if !fm.fileExists(atPath: markerURL.path) {
            let zipName = engine.engineArchive.replacingOccurrences(of: ".zip", with: "")
            guard let zipURL = Bundle.main.url(forResource: zipName, withExtension: "zip", subdirectory: "Engines") else {
                throw LaunchError.missingEngineArchive(engine.engineArchive)
            }
            statusUpdate("Unpacking Ren'Py \(engine.version) runtime...")
            try await Task.detached(priority: .userInitiated) {
                let localFM = FileManager.default
                try? localFM.removeItem(at: engineRoot)
                try ArchiveExtractor.extractZip(at: zipURL, to: engineRoot)
                try Data("ok".utf8).write(to: markerURL, options: .atomic)
            }.value
        }

        try Self.syncRuntimeOverrides(into: engineRoot)

        let fwSubpath = "Frameworks/\(engine.frameworkName).framework/\(engine.frameworkName)"
        let fwURL = Bundle.main.bundleURL.appendingPathComponent(fwSubpath)
        guard fm.fileExists(atPath: fwURL.path) else {
            throw LaunchError.missingFramework("\(engine.frameworkName).framework")
        }

        let saveDir = libraryStore.saveDirectory(for: game)
        let backupDir = libraryStore.backupDirectory(for: game)
        let logDir = libraryStore.logDirectory(for: game)
        let multipersistentDir = libraryStore.multipersistentDir
        let documentsDir = libraryStore.rootDir.deletingLastPathComponent()
        let screenshotDir = libraryStore.screenshotDirectory(for: game, documentsDir: documentsDir)
        let screenshotMode = appSettings.screenshotDestination.bridgeMode
        try fm.createDirectory(at: saveDir, withIntermediateDirectories: true)
        if let saveItems = try? fm.contentsOfDirectory(at: saveDir, includingPropertiesForKeys: nil) {
            for item in saveItems {
                let lower = item.lastPathComponent.lowercased()
                if lower.hasPrefix("_reload-") && lower.hasSuffix(".save") {
                    try? fm.removeItem(at: item)
                }
            }
        }
        try fm.createDirectory(at: logDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: multipersistentDir, withIntermediateDirectories: true)
        if appSettings.screenshotDestination != .photos {
            try? fm.createDirectory(at: screenshotDir, withIntermediateDirectories: true)
        }

        if appSettings.autoBackupCount > 0 {
            statusUpdate("Backing up saves...")
            _ = try? saveManager.createBackup(
                of: saveDir,
                to: backupDir,
                maxBackups: appSettings.autoBackupCount,
                maxTotalBytes: SaveManager.defaultMaxBackupBytesPerGame,
                skipIfUnchanged: true
            )
        }

        statusUpdate("Starting \(game.displayName)...")

        let useGlobal = game.settings.useGlobalSettings
        let safeMode = game.settings.safeMode
        let overrideVariants = !safeMode && (useGlobal ? appSettings.globalOverrideVariant : game.settings.overrideDeviceVariant)
        let selectedVariants = useGlobal ? appSettings.globalSelectedVariants : game.settings.selectedVariants

        let orientationMode = Self.resolvedOrientationMode(game: game, appSettings: appSettings)
        renplay_set_preferred_orientation(orientationMode)
        let gestures = appSettings.gestures
        if safeMode {
            renplay_configure_gestures(0, 0, 0, 0, 0, 0, 0)
        } else {
            Self.applyGestureProfile(gestures)
        }

        let variant: String
        if overrideVariants && !selectedVariants.isEmpty {
            variant = selectedVariants.joined(separator: " ")
        } else {
            switch orientationMode {
            case 3:
                variant = "portrait touch"
            case 1, 2, 4:
                variant = "touch"
            default:
                variant = UIDevice.current.userInterfaceIdiom == .pad ? "tablet touch" : "phone touch"
            }
        }

        let sdlVersion = engine.sdlVersion.uppercased().contains("3") ? 3 : 2
        let allowNetwork = (useGlobal ? appSettings.globalAllowNetwork : game.settings.allowNetwork) ? 1 : 0
        let devMode = (!safeMode && (useGlobal ? appSettings.globalDeveloperMode : game.settings.developerMode)) ? 1 : 0
        let enableConsole = (!safeMode && (useGlobal ? appSettings.globalEnableConsole : game.settings.enableConsole)) ? 1 : 0
        let forceRollback = (!safeMode && (useGlobal ? appSettings.globalForceRollback : game.settings.forceRollback)) ? 1 : 0
        let forceSkip = (!safeMode && (useGlobal ? appSettings.globalForceSkip : game.settings.forceSkip)) ? 1 : 0
        let forceUnseenSkip = (!safeMode && (useGlobal ? appSettings.globalForceUnseenSkip : game.settings.forceUnseenSkip)) ? 1 : 0
        let lessMemory = (safeMode || (useGlobal ? appSettings.globalLowMemory : game.settings.lowMemoryMode)) ? 1 : 0
        let lessUpdates = (useGlobal ? appSettings.globalLessUpdates : game.settings.lessScreenUpdates) ? 1 : 0
        let transparentTextboxes = (!safeMode && (useGlobal ? appSettings.globalTransparentTextboxes : game.settings.transparentTextboxes)) ? 1 : 0
        let compatPatches = (!safeMode && (useGlobal ? appSettings.globalCompatibilityPatches : game.settings.compatibilityPatches)) ? 1 : 0
        let showOverlay = appSettings.showOverlayByDefault
        let overlayOpacity = appSettings.overlayOpacity
        let showFPS = appSettings.showFPSOverlay
        let showQuickBar = appSettings.showQuickBar
        let mouseSpeed = appSettings.virtualMouseSpeed
        let initialVolume = appSettings.renpyMasterVolume
        let gameTitle = game.displayName

        // Hand ownership of the active SMB mount over to the scheduled launch timer.
        smbMounted = false
        onWillStartEngine()

        // Capture the active scene and show a CoreAnimation-driven launch splash before
        // hiding SwiftUI windows and blocking the main thread on dlopen + Python startup.
        renplay_capture_window_scene()
        self.showLaunchSplash(game: game, gameDir: gameDir, engineVersion: engine.version)

        // Schedule engine launch on CFRunLoop rather than GCD main queue so XPC keyboard and UIKit
        // main-queue work continue draining while SDL pumps CFRunLoop during gameplay.
        let launchTimer = Timer(timeInterval: 0.18, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                renplay_capture_window_scene()
                var savedWindows: [(UIWindow, UIViewController?)] = []
                for scene in UIApplication.shared.connectedScenes {
                    guard let ws = scene as? UIWindowScene else { continue }
                    for win in ws.windows where win !== self.overlayWindow && win !== self.launchSplashWindow {
                        savedWindows.append((win, win.rootViewController))
                        win.rootViewController = nil
                        win.isHidden = true
                    }
                }

                self.overlayPollTimer?.invalidate()
                self.sdlAppearedAt = nil
                let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        let hasSDL = renplay_has_sdl_window() != 0
                        if hasSDL && self.sdlAppearedAt == nil {
                            self.sdlAppearedAt = CACurrentMediaTime()
                        }
                        let isReady = renplay_is_engine_ready() != 0
                        let timedOut = self.sdlAppearedAt.map { CACurrentMediaTime() - $0 >= 3.5 } ?? false
                        if hasSDL && (isReady || timedOut) {
                            self.overlayPollTimer?.invalidate()
                            self.overlayPollTimer = nil
                            self.installOverlay(
                                gameID: game.id,
                                gameName: gameTitle,
                                logDir: logDir,
                                opacity: overlayOpacity,
                                initialVolume: initialVolume,
                                showFloatingButton: showOverlay,
                                showFPS: showFPS,
                                showQuickBar: showQuickBar,
                                mouseSpeed: mouseSpeed,
                                initialTransparentTextboxes: transparentTextboxes != 0,
                                initialVariants: variant.split(separator: " ").map(String.init),
                                screenshotDestMode: Int(screenshotMode),
                                initialGestures: gestures,
                                isSafeMode: safeMode
                            )
                            self.dismissLaunchSplash(animated: true)
                        }
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                self.overlayPollTimer = timer

                var errBuf = [CChar](repeating: 0, count: 1024)
                let rc = renplay_launch_engine(
                    fwURL.path,
                    engineRoot.path,
                    gameDir.path,
                    saveDir.path,
                    logDir.path,
                    multipersistentDir.path,
                    variant,
                    autoloadSlot ?? "",
                    screenshotDir.path,
                    screenshotMode,
                    Int32(sdlVersion),
                    Int32(allowNetwork),
                    Int32(devMode),
                    Int32(enableConsole),
                    Int32(forceRollback),
                    Int32(forceSkip),
                    Int32(forceUnseenSkip),
                    Int32(lessMemory),
                    Int32(lessUpdates),
                    Int32(transparentTextboxes),
                    Int32(compatPatches),
                    Int32(safeMode ? 1 : 0),
                    initialVolume,
                    &errBuf,
                    errBuf.count
                )

                self.overlayPollTimer?.invalidate()
                self.overlayPollTimer = nil
                self.removeOverlay()
                self.dismissLaunchSplash(animated: false)
                renplay_set_preferred_orientation(0)
                if rc == 0 {
                    fflush(nil)
                    Darwin._exit(0)
                }

                for (win, rootVC) in savedWindows {
                    win.rootViewController = rootVC
                    win.isHidden = false
                    win.makeKeyAndVisible()
                }

                let utf8Bytes = errBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                let msg = String(decoding: utf8Bytes, as: UTF8.self)
                onFailure(msg.isEmpty ? "Engine exited with code \(rc). Check Session Logs for details." : msg)
            }
        }
        RunLoop.main.add(launchTimer, forMode: .common)
    }

    private static func localFolderHasRenPyContent(at gameDir: URL) -> Bool {
        LibraryStore.isValidRenPyGame(at: gameDir)
    }

    private static func healDemoFontsIfNeeded(in gameDir: URL) {
        let fm = FileManager.default
        let marker = gameDir.appendingPathComponent(LibraryStore.demoMarkerFileName)
        guard fm.fileExists(atPath: marker.path) else { return }
        let gameSubdir = gameDir.appendingPathComponent("game", isDirectory: true)
        let targetFont = gameSubdir.appendingPathComponent("SourceHanSansLite.ttf")
        guard !fm.fileExists(atPath: targetFont.path) else { return }
        guard let demoZip = Bundle.main.url(forResource: "TheQuestionDemo", withExtension: "zip")
            ?? {
                let direct = Bundle.main.bundleURL.appendingPathComponent("TheQuestionDemo.zip")
                return fm.fileExists(atPath: direct.path) ? direct : nil
            }() else {
            return
        }
        let staging = fm.temporaryDirectory.appendingPathComponent("renplay-demo-fonts-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        guard (try? ArchiveExtractor.extractArchive(at: demoZip, to: staging)) != nil else { return }
        let locatedRoot = ArchiveExtractor.locateGameRoot(inside: staging)
        let srcGameDir = locatedRoot.appendingPathComponent("game", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: srcGameDir, includingPropertiesForKeys: nil) else { return }
        try? fm.createDirectory(at: gameSubdir, withIntermediateDirectories: true)
        for item in items where item.pathExtension.lowercased() == "ttf" {
            let dest = gameSubdir.appendingPathComponent(item.lastPathComponent)
            if !fm.fileExists(atPath: dest.path) {
                try? fm.copyItem(at: item, to: dest)
            }
        }
    }

    private static func resolvedOrientationMode(game: GameEntry, appSettings: AppSettings) -> Int32 {
        switch game.settings.screenRotation {
        case .landscapeLeft: return 1
        case .landscapeRight: return 2
        case .portrait: return 3
        case .landscape: return 4
        case .auto: return 0
        case .global:
            let effective = game.settings.orientation == .auto ? appSettings.defaultRotation : game.settings.orientation
            switch effective {
            case .landscape: return 4
            case .portrait: return 3
            case .auto: return 0
            }
        }
    }

    private static func applyGestureProfile(_ profile: GestureProfile) {
        renplay_configure_gestures(
            profile.isEnabled ? 1 : 0,
            profile.twoFingerTap.bridgeCommand,
            profile.threeFingerTap.bridgeCommand,
            profile.twoFingerSwipeLeft.bridgeCommand,
            profile.twoFingerSwipeRight.bridgeCommand,
            profile.twoFingerSwipeUp.bridgeCommand,
            profile.twoFingerSwipeDown.bridgeCommand
        )
    }

    private func installOverlay(
        gameID: UUID,
        gameName: String,
        logDir: URL,
        opacity: Double,
        initialVolume: Double,
        showFloatingButton: Bool,
        showFPS: Bool,
        showQuickBar: Bool,
        mouseSpeed: Double,
        initialTransparentTextboxes: Bool,
        initialVariants: [String],
        screenshotDestMode: Int,
        initialGestures: GestureProfile,
        isSafeMode: Bool
    ) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            return
        }
        let store = self.libraryStore
        let win = GameOverlayWindow(
            windowScene: scene,
            gameID: gameID,
            gameName: gameName,
            logDir: logDir,
            opacity: opacity,
            initialVolume: initialVolume,
            showFloatingButton: showFloatingButton,
            showFPS: showFPS,
            showQuickBar: showQuickBar,
            mouseSpeed: mouseSpeed,
            initialTransparentTextboxes: initialTransparentTextboxes,
            initialVariants: initialVariants,
            screenshotDestMode: screenshotDestMode,
            initialGestures: initialGestures,
            isSafeMode: isSafeMode,
            onPersistSettings: { newOpacity, newFPS, newQuickBar, newMouseSpeed, newScreenshotMode, newVolume in
                var current = store.loadSettings()
                current.overlayOpacity = newOpacity
                current.showFPSOverlay = newFPS
                current.showQuickBar = newQuickBar
                current.virtualMouseSpeed = newMouseSpeed
                current.screenshotDestination = ScreenshotDestination(bridgeMode: Int32(newScreenshotMode))
                current.renpyMasterVolume = newVolume
                try? store.saveSettings(current)
            },
            onPersistGestures: { newGestures in
                if !isSafeMode {
                    Self.applyGestureProfile(newGestures)
                }
                var current = store.loadSettings()
                current.gestures = newGestures
                try? store.saveSettings(current)
            }
        )
        win.isHidden = false
        self.overlayWindow = win
    }

    private func removeOverlay() {
        overlayPollTimer?.invalidate()
        overlayPollTimer = nil
        overlayWindow?.isHidden = true
        overlayWindow?.rootViewController = nil
        overlayWindow = nil
    }

    private func showLaunchSplash(game: GameEntry, gameDir: URL, engineVersion: String) {
        dismissLaunchSplash(animated: false)
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            return
        }
        let coverCandidates = [game.customCoverPath, game.coverRelativePath, game.customHeroPath]
            .compactMap { $0 }
            .map { gameDir.appendingPathComponent($0) }
        let artwork: UIImage? = [380, 960, 140].lazy.compactMap { size in
            let key = ArtworkLoader.cacheKey(gameID: game.id, candidates: coverCandidates, maxPixelSize: size)
            return ArtworkLoader.shared.cachedArtwork(forKey: key).artwork?.image
        }.first ?? coverCandidates.lazy.compactMap { url in
            FileManager.default.fileExists(atPath: url.path) ? UIImage(contentsOfFile: url.path) : nil
        }.first
        let status = game.remoteSource != nil
            ? "Streaming over SMB • Ren'Py \(engineVersion)"
            : "Loading Ren'Py \(engineVersion)..."
        let win = GameLaunchSplashWindow(
            windowScene: scene,
            gameTitle: game.displayName,
            statusText: status,
            artworkImage: artwork
        )
        win.alpha = 1.0
        win.isHidden = false
        launchSplashWindow = win
    }

    private func dismissLaunchSplash(animated: Bool) {
        guard let win = launchSplashWindow else { return }
        launchSplashWindow = nil
        if animated {
            UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseOut]) {
                win.alpha = 0
            } completion: { _ in
                win.isHidden = true
                win.rootViewController = nil
            }
        } else {
            win.isHidden = true
            win.rootViewController = nil
        }
    }

    // Keep cached and bundled engine packs in sync with RenPlay's periodic command bridge without waiting for an engine rebuild.
    private static func bundledScriptURL(name: String, ext: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext) {
            return url
        }
        let direct = Bundle.main.bundleURL.appendingPathComponent("\(name).\(ext)")
        return FileManager.default.fileExists(atPath: direct.path) ? direct : nil
    }

    // Keep cached and bundled engine packs in sync with RenPlay's periodic command bridge without waiting for an engine rebuild.
    private static func syncRuntimeOverrides(into engineRoot: URL) throws {
        let fm = FileManager.default
        let baseDir = engineRoot.appendingPathComponent("base", isDirectory: true)
        try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: baseDir.appendingPathComponent("main.pyc"))
        try? fm.removeItem(at: baseDir.appendingPathComponent("__pycache__"))
        let mainTarget = baseDir.appendingPathComponent("main.py")
        if let bundledMain = bundledScriptURL(name: "engine_main", ext: "py") {
            let mainData = try Data(contentsOf: bundledMain)
            try mainData.write(to: mainTarget, options: .atomic)
        } else if !fm.fileExists(atPath: mainTarget.path) {
            throw LaunchError.engineFailure("Missing bundled runtime script: engine_main.py")
        }

        let commonDir = baseDir.appendingPathComponent("renpy/common", isDirectory: true)
        try fm.createDirectory(at: commonDir, withIntermediateDirectories: true)
        let targetURL = commonDir.appendingPathComponent("99renplay_overrides.rpy")
        for stale in ["99renplay_overrides.rpyc", "99renplay_overrides.rpyb"] {
            try? fm.removeItem(at: commonDir.appendingPathComponent(stale))
        }
        if let bundledOverrides = bundledScriptURL(name: "99renplay_overrides", ext: "rpy") {
            let overridesData = try Data(contentsOf: bundledOverrides)
            try overridesData.write(to: targetURL, options: .atomic)
        } else if !fm.fileExists(atPath: targetURL.path) {
            throw LaunchError.engineFailure("Missing bundled runtime script: 99renplay_overrides.rpy")
        }
    }
}

private final class GameLaunchSplashWindow: UIWindow {
    init(windowScene: UIWindowScene, gameTitle: String, statusText: String, artworkImage: UIImage?) {
        super.init(windowScene: windowScene)
        self.windowLevel = .statusBar + 5
        self.isUserInteractionEnabled = false
        self.backgroundColor = UIColor(red: 0.063, green: 0.067, blue: 0.094, alpha: 1.0)
        self.isOpaque = true
        self.rootViewController = GameLaunchSplashViewController(
            gameTitle: gameTitle,
            statusText: statusText,
            artworkImage: artworkImage
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var canBecomeKey: Bool { false }
}

private final class GameLaunchSplashViewController: UIViewController {
    private let gameTitle: String
    private let statusText: String
    private let artworkImage: UIImage?
    private let barTrack = CALayer()
    private let barIndicator = CALayer()

    init(gameTitle: String, statusText: String, artworkImage: UIImage?) {
        self.gameTitle = gameTitle
        self.statusText = statusText
        self.artworkImage = artworkImage
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.063, green: 0.067, blue: 0.094, alpha: 1.0)

        let cardContainer = UIView()
        cardContainer.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.layer.shadowColor = UIColor.black.cgColor
        cardContainer.layer.shadowOpacity = 0.45
        cardContainer.layer.shadowRadius = 20
        cardContainer.layer.shadowOffset = CGSize(width: 0, height: 10)

        let displayImage = artworkImage ?? Self.loadAppIcon()
        if let displayImage {
            let imageView = UIImageView(image: displayImage)
            imageView.translatesAutoresizingMaskIntoConstraints = false
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.layer.cornerRadius = 24
            imageView.layer.borderWidth = 1
            imageView.layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
            cardContainer.addSubview(imageView)
            NSLayoutConstraint.activate([
                imageView.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
                imageView.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
                imageView.topAnchor.constraint(equalTo: cardContainer.topAnchor),
                imageView.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor),
            ])
        } else {
            let badge = UIView()
            badge.translatesAutoresizingMaskIntoConstraints = false
            badge.backgroundColor = UIColor(red: 0.14, green: 0.12, blue: 0.24, alpha: 1.0)
            badge.layer.cornerRadius = 24
            badge.layer.borderWidth = 1
            badge.layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
            let monogram = UILabel()
            monogram.translatesAutoresizingMaskIntoConstraints = false
            let initial = gameTitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2).uppercased()
            monogram.text = initial.isEmpty ? "RP" : String(initial)
            monogram.textColor = .white
            monogram.font = .systemFont(ofSize: 36, weight: .bold)
            badge.addSubview(monogram)
            cardContainer.addSubview(badge)
            NSLayoutConstraint.activate([
                badge.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
                badge.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
                badge.topAnchor.constraint(equalTo: cardContainer.topAnchor),
                badge.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor),
                monogram.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
                monogram.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            ])
        }

        let titleLabel = UILabel()
        titleLabel.text = gameTitle
        titleLabel.textColor = .white
        titleLabel.font = .preferredFont(forTextStyle: .title3)
        if let desc = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .title3).withSymbolicTraits(.traitBold) {
            titleLabel.font = UIFont(descriptor: desc, size: 0)
        }
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2

        let statusLabel = UILabel()
        statusLabel.text = statusText
        statusLabel.textColor = UIColor.white.withAlphaComponent(0.65)
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 1

        let barHost = UIView()
        barHost.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            barHost.widthAnchor.constraint(equalToConstant: 200),
            barHost.heightAnchor.constraint(equalToConstant: 4),
        ])

        barTrack.frame = CGRect(x: 0, y: 0, width: 200, height: 4)
        barTrack.cornerRadius = 2
        barTrack.backgroundColor = UIColor.white.withAlphaComponent(0.14).cgColor
        barTrack.masksToBounds = true
        barHost.layer.addSublayer(barTrack)

        barIndicator.frame = CGRect(x: 0, y: 0, width: 76, height: 4)
        barIndicator.cornerRadius = 2
        barIndicator.backgroundColor = UIColor(red: 0.878, green: 0.353, blue: 0.427, alpha: 1.0).cgColor
        barTrack.addSublayer(barIndicator)

        let stack = UIStackView(arrangedSubviews: [cardContainer, titleLabel, statusLabel, barHost])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.setCustomSpacing(20, after: cardContainer)
        stack.setCustomSpacing(18, after: statusLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let brandLabel = UILabel()
        brandLabel.text = "RenPlay"
        brandLabel.textColor = UIColor.white.withAlphaComponent(0.38)
        brandLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        brandLabel.textAlignment = .center
        brandLabel.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(stack)
        view.addSubview(brandLabel)

        NSLayoutConstraint.activate([
            cardContainer.widthAnchor.constraint(equalToConstant: 112),
            cardContainer.heightAnchor.constraint(equalToConstant: 112),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -12),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -32),
            brandLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            brandLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -18),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startIndicatorAnimation()
    }

    private func startIndicatorAnimation() {
        barIndicator.removeAnimation(forKey: "renplay.splash.slide")
        let anim = CABasicAnimation(keyPath: "position.x")
        anim.fromValue = CGFloat(38)
        anim.toValue = CGFloat(162)
        anim.duration = 0.95
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.isRemovedOnCompletion = false
        barIndicator.add(anim, forKey: "renplay.splash.slide")
    }

    private static func loadAppIcon() -> UIImage? {
        if let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String],
           let name = files.last,
           let img = UIImage(named: name) {
            return img
        }
        return UIImage(named: "AppIcon")
    }
}
#endif
