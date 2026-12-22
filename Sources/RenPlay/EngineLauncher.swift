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
        let artwork = ArtworkLoader.shared.loadArtwork(candidates: coverCandidates)?.image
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
    private static func syncRuntimeOverrides(into engineRoot: URL) throws {
        let fm = FileManager.default
        let baseDir = engineRoot.appendingPathComponent("base", isDirectory: true)
        try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: baseDir.appendingPathComponent("main.pyc"))
        try? fm.removeItem(at: baseDir.appendingPathComponent("__pycache__"))
        try engineMainScript.write(to: baseDir.appendingPathComponent("main.py"), atomically: true, encoding: .utf8)

        let commonDir = baseDir.appendingPathComponent("renpy/common", isDirectory: true)
        try fm.createDirectory(at: commonDir, withIntermediateDirectories: true)
        let targetURL = commonDir.appendingPathComponent("99renplay_overrides.rpy")
        for stale in ["99renplay_overrides.rpyc", "99renplay_overrides.rpyb"] {
            try? fm.removeItem(at: commonDir.appendingPathComponent(stale))
        }
        try runtimeOverridesScript.write(to: targetURL, atomically: true, encoding: .utf8)
    }

    private static let engineMainScript = #"""
    # SPDX-FileCopyrightText: 2026 RenPlay Contributors
    # SPDX-License-Identifier: GPL-3.0-or-later
    #
    # Launch entrypoint for embedded Ren'Py 7.x (Python 2.7) and 8.x (Python 3.x)
    # runtimes inside RenPlay on iOS.

    from __future__ import print_function, absolute_import

    import os
    import socket
    import sys
    import warnings

    os.system = lambda cmd: 0

    _ALLOW_NETWORK = os.environ.get("RENPY_ALLOW_NETWORK", "0") == "1"
    if not _ALLOW_NETWORK:
        import errno
        _orig_connect = socket.socket.connect
        _orig_connect_ex = socket.socket.connect_ex

        def _is_loopback_address(address):
            host = address[0] if isinstance(address, tuple) and len(address) > 0 else ""
            return host in ("127.0.0.1", "::1", "localhost")

        def _blocked_connect(self, address, *args, **kwargs):
            if _is_loopback_address(address):
                return _orig_connect(self, address, *args, **kwargs)
            raise socket.error("Network access disabled by RenPlay")

        def _blocked_connect_ex(self, address, *args, **kwargs):
            if _is_loopback_address(address):
                return _orig_connect_ex(self, address, *args, **kwargs)
            return getattr(errno, "EACCES", 13)

        socket.socket.connect = _blocked_connect
        socket.socket.connect_ex = _blocked_connect_ex

    _GAME_ROOT = os.environ.get("RENPY_GAME_DIRECTORY", "")
    if _GAME_ROOT and os.path.isdir(_GAME_ROOT):
        os.chdir(_GAME_ROOT)

    _orig_expanduser = os.path.expanduser


    def _ios_expanduser(path):
        if path.startswith("~"):
            base = _GAME_ROOT if _GAME_ROOT else os.getcwd()
            rest = path[1:].lstrip("/\\")
            return os.path.join(base, rest) if rest else base
        return _orig_expanduser(path)


    os.path.expanduser = _ios_expanduser


    def path_to_gamedir(basedir, name):
        if _GAME_ROOT:
            candidate = os.path.join(_GAME_ROOT, "game")
            if os.path.isdir(candidate):
                return candidate
            if os.path.isdir(_GAME_ROOT):
                return _GAME_ROOT

        for sub in (name, "game", "data", "launcher/game"):
            if sub == "renpy":
                continue
            candidate = os.path.join(basedir, sub)
            if os.path.isdir(candidate):
                return candidate

        return basedir


    def path_to_common(renpy_base):
        common = os.path.join(renpy_base, "renpy", "common")
        if os.path.isdir(common):
            return common
        return None


    def path_to_saves(gamedir, save_directory=None):
        override = os.environ.get("RENPY_SAVE_DIRECTORY", "")
        if override:
            if save_directory in ("tokens", "backups"):
                target = os.path.join(os.path.dirname(override), "_" + save_directory)
            else:
                target = override
            if not os.path.isdir(target):
                try:
                    os.makedirs(target)
                except OSError:
                    pass
            return target

        fallback = os.path.join(gamedir, "saves")
        if not os.path.isdir(fallback):
            try:
                os.makedirs(fallback)
            except OSError:
                pass
        return fallback


    def path_to_logdir(basedir):
        override = os.environ.get("RENPY_LOG_DIRECTORY", "")
        if override:
            if not os.path.isdir(override):
                try:
                    os.makedirs(override)
                except OSError:
                    pass
            return override
        return basedir


    _MP_DIR = os.environ.get("RENPY_MULTIPERSISTENT", "")
    if _MP_DIR and not os.path.isdir(_MP_DIR):
        try:
            os.makedirs(_MP_DIR)
        except OSError:
            pass


    _SMB_HOOK_INSTALLED = False


    def _install_renplay_smb_loader(renpy_mod):
        global _SMB_HOOK_INSTALLED
        if _SMB_HOOK_INSTALLED:
            return
        _SMB_HOOK_INSTALLED = True

        candidates = []
        if _GAME_ROOT:
            candidates.append(os.path.join(_GAME_ROOT, ".renplay_smb_index.tsv"))
        gamedir = getattr(renpy_mod.config, "gamedir", "")
        if gamedir:
            candidates.append(os.path.join(gamedir, ".renplay_smb_index.tsv"))
            candidates.append(os.path.join(os.path.dirname(gamedir), ".renplay_smb_index.tsv"))

        manifest_path = None
        for cand in candidates:
            if cand and os.path.isfile(cand):
                manifest_path = cand
                break
        if manifest_path is None:
            return

        import ctypes
        import io
        import unicodedata

        ssize_t = getattr(ctypes, "c_ssize_t", ctypes.c_long)
        pread_fn = None
        try:
            proc = ctypes.CDLL(None)
            fn = getattr(proc, "renplay_smb_pread", None)
            if fn is not None:
                fn.argtypes = [ctypes.c_char_p, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_size_t]
                fn.restype = ssize_t
                pread_fn = fn
        except Exception:
            pread_fn = None

        if pread_fn is None:
            try:
                import pyobjus
                bridge = pyobjus.autoclass("RenPlayRuntimeBridge")
                addr = int(bridge.smbPreadSymbolAddress())
                if addr:
                    cft = ctypes.CFUNCTYPE(
                        ssize_t,
                        ctypes.c_char_p,
                        ctypes.c_uint64,
                        ctypes.c_void_p,
                        ctypes.c_size_t,
                    )
                    pread_fn = cft(addr)
            except Exception:
                pread_fn = None

        if pread_fn is None:
            print("RenPlay SMB loader warning: renplay_smb_pread symbol unavailable")
            return

        entries = {}
        entries_lower = {}
        logical_list = []

        try:
            with io.open(manifest_path, "r", encoding="utf-8") as fp:
                for raw_line in fp:
                    line = raw_line.rstrip("\r\n")
                    if not line or line.startswith("#"):
                        continue
                    cols = line.split("\t")
                    if len(cols) < 4:
                        continue
                    kind, logical, smb_rel, spec = cols[0], cols[1], cols[2], cols[3]
                    smb_rel_bytes = smb_rel.encode("utf-8") if not isinstance(smb_rel, bytes) else smb_rel
                    if kind == "L":
                        size = int(spec)
                        record = [(smb_rel_bytes, 0, size, b"")]
                        total_size = size
                    elif kind == "R":
                        segs = []
                        total_size = 0
                        for part in spec.split(";"):
                            if not part:
                                continue
                            pfields = part.split(":")
                            if len(pfields) < 2:
                                continue
                            off = int(pfields[0])
                            body_len = int(pfields[1])
                            hex_prefix = pfields[2] if len(pfields) >= 3 else ""
                            if hex_prefix:
                                if hasattr(bytes, "fromhex"):
                                    prefix = bytes.fromhex(hex_prefix)
                                else:
                                    prefix = hex_prefix.decode("hex")
                            else:
                                prefix = b""
                            segs.append((smb_rel_bytes, off, body_len, prefix))
                            total_size += len(prefix) + body_len
                        if not segs:
                            continue
                        record = segs
                    else:
                        continue

                    if logical not in entries:
                        logical_list.append(logical)
                    entries[logical] = (record, total_size)
                    entries_lower[unicodedata.normalize("NFC", logical.lower())] = logical
        except Exception as exc:
            print("RenPlay SMB manifest parse error:", exc)
            return

        loader = renpy_mod.loader
        buffer_factory = getattr(loader, "RWopsIO", None)
        io_buffer_cls = None
        if buffer_factory is None:
            try:
                from renpy.pygame.iostream import IOBuffer as _IOBuffer
                io_buffer_cls = _IOBuffer
            except Exception:
                io_buffer_cls = None

        _smb_error_state = {"count": 0}

        def _smb_pread_exact(rel_bytes, offset, length):
            if length <= 0:
                return b""
            buf = ctypes.create_string_buffer(length)
            got_total = 0
            base_ptr = ctypes.addressof(buf)
            while got_total < length:
                n = pread_fn(rel_bytes, offset + got_total, base_ptr + got_total, length - got_total)
                if n < 0:
                    if _smb_error_state["count"] < 10:
                        _smb_error_state["count"] += 1
                        try:
                            rel_str = rel_bytes.decode("utf-8", "replace") if isinstance(rel_bytes, bytes) else str(rel_bytes)
                            sys.stderr.write("[RenPlay] SMB read failed for %s at %d (err=%d)\n" % (rel_str, offset + got_total, int(n)))
                            sys.stderr.flush()
                        except Exception:
                            pass
                    break
                if n == 0:
                    break
                got_total += int(n)
            if got_total == length:
                return buf.raw
            return buf.raw[:got_total]

        def _wrap_memory_stream(data, name):
            if buffer_factory is not None:
                return io.BufferedReader(buffer_factory.from_buffer(data, name=name))
            if io_buffer_cls is not None:
                return io.BufferedReader(io_buffer_cls(data, name=name))
            return io.BytesIO(data)

        class _RenPlaySMBRawIO(io.RawIOBase):
            _SMALL_BUF_SIZE = 65536

            def __init__(self, name, segments, total_size):
                # Keep name private so Python 2.7 to_rwops() does not pass a virtual path to SDL_RWFromFile.
                self._name = name
                self._segments = segments
                self._total_size = total_size
                self._pos = 0
                self._closed = False
                self._buf = b""
                self._buf_start = 0

            def readable(self):
                return True

            def seekable(self):
                return True

            def writable(self):
                return False

            def tell(self):
                return self._pos

            def seek(self, offset, whence=0):
                if whence == 0:
                    new_pos = offset
                elif whence == 1:
                    new_pos = self._pos + offset
                elif whence == 2:
                    new_pos = self._total_size + offset
                else:
                    raise ValueError("Invalid whence")
                if new_pos < 0:
                    new_pos = 0
                elif new_pos > self._total_size:
                    new_pos = self._total_size
                self._pos = new_pos
                return self._pos

            def _read_raw_at(self, target_start, want):
                if want <= 0 or target_start >= self._total_size:
                    return b""

                if len(self._segments) == 1:
                    rel_bytes, smb_off, body_len, prefix = self._segments[0]
                    if not prefix:
                        read_len = min(want, max(0, body_len - target_start))
                        if read_len <= 0:
                            return b""
                        return _smb_pread_exact(rel_bytes, smb_off + target_start, read_len)

                chunks = []
                cur_voff = 0
                target_end = target_start + want

                for rel_bytes, smb_off, body_len, prefix in self._segments:
                    plen = len(prefix)
                    if plen > 0:
                        p_start = cur_voff
                        p_end = p_start + plen
                        ov_start = max(p_start, target_start)
                        ov_end = min(p_end, target_end)
                        if ov_end > ov_start:
                            chunks.append(prefix[ov_start - p_start : ov_end - p_start])
                        cur_voff = p_end

                    if body_len > 0:
                        b_start = cur_voff
                        b_end = b_start + body_len
                        ov_start = max(b_start, target_start)
                        ov_end = min(b_end, target_end)
                        if ov_end > ov_start:
                            read_off = smb_off + (ov_start - b_start)
                            chunks.append(_smb_pread_exact(rel_bytes, read_off, ov_end - ov_start))
                        cur_voff = b_end

                    if cur_voff >= target_end:
                        break

                return b"".join(chunks)

            def read(self, size=-1):
                if self._closed or self._pos >= self._total_size:
                    return b""
                if size is None or size < 0:
                    want = self._total_size - self._pos
                else:
                    want = min(size, self._total_size - self._pos)
                if want <= 0:
                    return b""

                if want < self._SMALL_BUF_SIZE:
                    if self._buf and self._buf_start <= self._pos and (self._pos + want) <= (self._buf_start + len(self._buf)):
                        off = self._pos - self._buf_start
                        data = self._buf[off : off + want]
                        self._pos += len(data)
                        return data

                    fill_len = min(self._SMALL_BUF_SIZE, self._total_size - self._pos)
                    buf_data = self._read_raw_at(self._pos, fill_len)
                    self._buf_start = self._pos
                    self._buf = buf_data
                    data = buf_data[:want]
                    self._pos += len(data)
                    return data

                data = self._read_raw_at(self._pos, want)
                self._pos += len(data)
                return data

            def read1(self, size=-1):
                return self.read(size)

            def readinto(self, b):
                base_view = memoryview(b)
                view = base_view
                try:
                    if hasattr(base_view, "cast") and getattr(base_view, "format", "B") != "B":
                        view = base_view.cast("B")
                    data = self.read(len(view))
                    n = len(data)
                    if n > 0:
                        try:
                            view[:n] = data
                        except (TypeError, ValueError):
                            b[:n] = data
                    return n
                finally:
                    if view is not base_view and hasattr(view, "release"):
                        view.release()
                    if hasattr(base_view, "release"):
                        base_view.release()

            def close(self):
                self._buf = b""
                self._closed = True
                super(_RenPlaySMBRawIO, self).close()

        def _renplay_scandirfiles_smb(add, seen):
            files = loader.game_files
            lower_map = loader.lower_map
            for logical in logical_list:
                add(None, logical, files, seen)
                norm_key = unicodedata.normalize("NFC", logical.lower())
                if norm_key not in lower_map:
                    lower_map[norm_key] = logical

        def _renplay_load_from_smb(name):
            item = entries.get(name)
            canonical = name
            if item is None:
                mapped = entries_lower.get(unicodedata.normalize("NFC", name.lower()))
                if mapped is not None:
                    canonical = mapped
                    item = entries.get(mapped)
            if item is None:
                return None

            segments, total_size = item
            if total_size <= 4 * 1024 * 1024:
                parts = []
                for rel_bytes, smb_off, body_len, prefix in segments:
                    if prefix:
                        parts.append(prefix)
                    if body_len > 0:
                        parts.append(_smb_pread_exact(rel_bytes, smb_off, body_len))
                return _wrap_memory_stream(b"".join(parts), canonical)

            return _RenPlaySMBRawIO(canonical, segments, total_size)

        _orig_loadable_core = getattr(loader, "loadable_core", None)
        if _orig_loadable_core is not None:
            def _renplay_loadable_core(name):
                norm = unicodedata.normalize("NFC", name.lower())
                if name in entries or norm in entries_lower:
                    return True
                return _orig_loadable_core(name)
            loader.loadable_core = _renplay_loadable_core

        loader.scandirfiles_callbacks.append(_renplay_scandirfiles_smb)
        loader.file_open_callbacks.append(_renplay_load_from_smb)


    def _install_renplay_savetoken_hooks(renpy_mod):
        try:
            import renpy.savetoken as _st
        except Exception:
            return
        if getattr(_st, "_renplay_savetoken_hooked", False):
            return

        def _trust_signature_keys(signatures):
            if not signatures:
                return
            try:
                get_keys = getattr(_st, "get_keys_from_signatures", None)
                vkeys = getattr(_st, "verifying_keys", None)
                if get_keys is None or vkeys is None:
                    return
                added = []
                for k in get_keys(signatures):
                    if k and k not in vkeys:
                        vkeys.append(k)
                        added.append(k)
                token_dir = getattr(_st, "token_dir", None)
                encode_line = getattr(_st, "encode_line", None)
                if added and token_dir and encode_line is not None:
                    try:
                        if not os.path.isdir(token_dir):
                            os.makedirs(token_dir)
                        keys_fn = os.path.join(token_dir, "security_keys.txt")
                        with open(keys_fn, "a") as fp:
                            for k in added:
                                fp.write(encode_line("verifying-key", k))
                    except Exception:
                        pass
            except Exception:
                pass

        _orig_check_load = getattr(_st, "check_load", None)
        _verify_data = getattr(_st, "verify_data", None)
        if _orig_check_load is not None and _verify_data is not None:
            def _renplay_check_load(log, signatures):
                if _verify_data(log, signatures):
                    return True
                if not signatures:
                    return True
                if _verify_data(log, signatures, False):
                    _trust_signature_keys(signatures)
                    return True
                return _orig_check_load(log, signatures)

            _st.check_load = _renplay_check_load

        _orig_check_persistent = getattr(_st, "check_persistent", None)
        if _orig_check_persistent is not None and _verify_data is not None:
            def _renplay_check_persistent(data, signatures):
                if _orig_check_persistent(data, signatures):
                    return True
                if not signatures:
                    return True
                if _verify_data(data, signatures, False):
                    _trust_signature_keys(signatures)
                    return True
                return False

            _st.check_persistent = _renplay_check_persistent

        _st._renplay_savetoken_hooked = True


    def predefined_searchpath(commondir):
        import renpy

        _install_renplay_smb_loader(renpy)
        _install_renplay_savetoken_hooks(renpy)

        searchpath = [renpy.config.gamedir]
        if "RENPY_SEARCHPATH" in os.environ:
            searchpath.extend(os.environ["RENPY_SEARCHPATH"].split("::"))
        if commondir and os.path.isdir(commondir):
            searchpath.append(commondir)
        return searchpath


    android = False
    renpy_base = os.path.dirname(os.path.abspath(__file__))
    if renpy_base not in sys.path:
        sys.path.append(renpy_base)

    warnings.simplefilter("ignore", DeprecationWarning)

    if os.environ.get("RENPY_COMPAT_PATCHES") == "1" and os.environ.get("RENPY_SAFE_MODE") != "1":
        if not hasattr(os, "startfile"):
            os.startfile = lambda *args, **kwargs: None
        try:
            import ctypes as _compat_ctypes
            if not hasattr(_compat_ctypes, "windll"):
                class _DummyWinFunc(object):
                    def __init__(self, dll_name, fn_name):
                        self._dll_name = dll_name
                        self._fn_name = fn_name
                    def __call__(self, *args, **kwargs):
                        if self._dll_name == "user32" and self._fn_name == "GetSystemMetrics":
                            idx = args[0] if args else 0
                            return 1920 if idx == 0 else (1080 if idx == 1 else 0)
                        return 0
                class _DummyWinLib(object):
                    def __init__(self, dll_name):
                        self._dll_name = dll_name
                    def __getattr__(self, fn_name):
                        return _DummyWinFunc(self._dll_name, fn_name)
                class _DummyWinDLL(object):
                    def __getattr__(self, dll_name):
                        return _DummyWinLib(dll_name.lower())
                _compat_ctypes.windll = _DummyWinDLL()
        except Exception:
            pass

    import renpy.bootstrap

    renpy.__main__ = sys.modules[__name__]


    if __name__ == "__main__":
        try:
            renpy.bootstrap.bootstrap(renpy_base)
        except SystemExit as exc:
            print("RenPlay engine exited with status:", exc.code)
    """#

    private static let runtimeOverridesScript = #"""
    # SPDX-FileCopyrightText: 2026 RenPlay Contributors
    # SPDX-License-Identifier: GPL-3.0-or-later
    #
    # Loaded from renpy/common after game options.rpy so RenPlay runtime toggles,
    # native iOS keyboard/mouse hooks, variable tools, and HUD commands apply across 7.x and 8.x.

    init 999 python hide:
        import ctypes as _renplay_ctypes
        import json as _renplay_json
        import os as _renplay_os
        import re as _renplay_re
        import sys as _renplay_sys
        import time as _renplay_time
        import types as _renplay_types
        import uuid as _renplay_uuid

        _rt_mod = _renplay_sys.modules.get("_renplay_bridge_runtime")
        if _rt_mod is None:
            _rt_mod = _renplay_types.ModuleType("_renplay_bridge_runtime")
            _renplay_sys.modules["_renplay_bridge_runtime"] = _rt_mod

        def _renplay_normalize_slot(raw_slot):
            s = (raw_slot or "").strip()
            if not s:
                return ""
            lower = s.lower()
            suffix = getattr(renpy, "savegame_suffix", "-LT1.save")
            if suffix and lower.endswith(suffix.lower()):
                s = s[:-len(suffix)]
            elif lower.endswith("-lt1.save"):
                s = s[:-9]
            elif lower.endswith(".save"):
                s = s[:-5]
            elif lower.endswith("-lt1"):
                s = s[:-4]
            return s

        _norm_autoload = _renplay_normalize_slot(_renplay_os.environ.get("RENPY_AUTO_LOAD", ""))
        _state = {
            "pending_autoload": _norm_autoload,
            "mod_mask": 0,
            "session_id": str(_renplay_uuid.uuid4()),
            "session_start": _renplay_time.time(),
            "last_stats_report": 0.0,
            "last_stats_flush": 0.0,
            "frozen_vars": {},
            "saved_textbox_bg": {},
            "virtual_mouse_pos": None,
            "ready_ticks": 0,
            "ready_notified": False,
        }
        _rt_mod._state = _state

        _renplay_safe_mode = _renplay_os.environ.get("RENPY_SAFE_MODE") == "1"
        if _norm_autoload:
            _renplay_os.environ["RENPY_AUTO_LOAD"] = _norm_autoload
            _renplay_os.environ["RENPY_SKIP_SPLASHSCREEN"] = "1"
        else:
            _renplay_os.environ.pop("RENPY_AUTO_LOAD", None)

        def _renplay_clear_autoload():
            _state["pending_autoload"] = ""
            _renplay_os.environ.pop("RENPY_AUTO_LOAD", None)
            _renplay_os.environ.pop("RENPY_SKIP_SPLASHSCREEN", None)

        try:
            if _renplay_clear_autoload not in config.after_load_callbacks:
                config.after_load_callbacks.append(_renplay_clear_autoload)
        except Exception:
            pass

        _force_rollback = (not _renplay_safe_mode) and (_renplay_os.environ.get("RENPY_FORCE_ROLLBACK") == "1")
        _force_skip = (not _renplay_safe_mode) and (_renplay_os.environ.get("RENPY_FORCE_SKIP") == "1")

        def _renplay_enforce_rollback_skip():
            if _force_rollback:
                try:
                    config.rollback_enabled = True
                    if getattr(config, "hard_rollback_limit", 0) < 256:
                        config.hard_rollback_limit = 256
                    renpy.store._rollback = True
                except Exception:
                    pass
            if _force_skip:
                try:
                    config.allow_skipping = True
                    config.skip_indicator = True
                    renpy.store._skipping = True
                except Exception:
                    pass

        if _renplay_safe_mode:
            try:
                config.image_cache_size_mb = 64
                config.gl_powersave = True
                config.predict_statements = 0
                config.autoreload = False
            except Exception:
                pass
        else:
            if _renplay_os.environ.get("RENPY_DEV_MODE") == "1":
                config.developer = True
            if _renplay_os.environ.get("RENPY_ENABLE_CONSOLE") == "1":
                config.console = True
            _renplay_enforce_rollback_skip()
            if _force_rollback or _force_skip:
                for _cb_list in (getattr(config, "start_callbacks", None), getattr(config, "after_load_callbacks", None)):
                    try:
                        if _cb_list is not None and _renplay_enforce_rollback_skip not in _cb_list:
                            _cb_list.append(_renplay_enforce_rollback_skip)
                    except Exception:
                        pass
            if _renplay_os.environ.get("RENPY_FORCE_UNSEEN_SKIP") == "1":
                preferences.skip_unseen = True

            if _renplay_os.environ.get("RENPY_COMPAT_PATCHES") == "1":
                try:
                    config.autoreload = False
                    config.quit_on_mobile_background = False
                except Exception:
                    pass
                if not hasattr(_renplay_os, "startfile"):
                    _renplay_os.startfile = lambda *args, **kwargs: None
                if not hasattr(_renplay_ctypes, "windll"):
                    class _RenPlayWinFunc(object):
                        def __init__(self, dll_name, fn_name):
                            self._dll_name = dll_name
                            self._fn_name = fn_name
                        def __call__(self, *args, **kwargs):
                            if self._dll_name == "user32" and self._fn_name == "GetSystemMetrics":
                                idx = args[0] if args else 0
                                if idx == 0:
                                    return int(getattr(config, "screen_width", 1920) or 1920)
                                if idx == 1:
                                    return int(getattr(config, "screen_height", 1080) or 1080)
                            return 0
                    class _RenPlayWinLib(object):
                        def __init__(self, dll_name):
                            self._dll_name = dll_name
                        def __getattr__(self, fn_name):
                            return _RenPlayWinFunc(self._dll_name, fn_name)
                    class _RenPlayWinDLL(object):
                        def __getattr__(self, dll_name):
                            return _RenPlayWinLib(dll_name.lower())
                    _renplay_ctypes.windll = _RenPlayWinDLL()
                try:
                    _loader = renpy.loader
                    if not getattr(_loader, "_renplay_compat_hooked", False):
                        _str_types = (str, type(u""))
                        _orig_load = getattr(_loader, "load", None)
                        _orig_loadable = getattr(_loader, "loadable", None)
                        if _orig_load is not None:
                            def _renplay_norm_load(name, *args, **kwargs):
                                if isinstance(name, _str_types) and "\\" in name:
                                    name = name.replace("\\", "/")
                                return _orig_load(name, *args, **kwargs)
                            _loader.load = _renplay_norm_load
                        if _orig_loadable is not None:
                            def _renplay_norm_loadable(name, *args, **kwargs):
                                if isinstance(name, _str_types) and "\\" in name:
                                    name = name.replace("\\", "/")
                                return _orig_loadable(name, *args, **kwargs)
                            _loader.loadable = _renplay_norm_loadable
                        _loader._renplay_compat_hooked = True
                except Exception:
                    pass

        try:
            _vol_str = _renplay_os.environ.get("RENPY_MASTER_VOLUME", "")
            if _vol_str:
                _vol_val = max(0.0, min(1.0, float(_vol_str)))
                if hasattr(preferences, "set_volume"):
                    preferences.set_volume("main", _vol_val)
                elif hasattr(preferences, "volumes") and isinstance(preferences.volumes, dict):
                    preferences.volumes["main"] = _vol_val
        except Exception:
            pass

        def _renplay_apply_transparent_textbox(enabled):
            saved_bg = _state["saved_textbox_bg"]
            try:
                for _sname in ("say_window", "window"):
                    _st = getattr(style, _sname, None)
                    if _st is None:
                        continue
                    if enabled:
                        if _sname not in saved_bg:
                            try:
                                saved_bg[_sname] = _st.background
                            except Exception:
                                saved_bg[_sname] = None
                        _st.background = Solid((0, 0, 0, 96))
                    elif _sname in saved_bg:
                        _st.background = saved_bg[_sname]
                try:
                    if enabled:
                        preferences.text_box_opacity = 0.35
                    elif hasattr(preferences, "text_box_opacity"):
                        preferences.text_box_opacity = 1.0
                except Exception:
                    pass
                try:
                    if not getattr(renpy.game.context(), "init_phase", False):
                        renpy.style.rebuild()
                except Exception:
                    pass
                renpy.exports.restart_interaction()
            except Exception:
                pass

        if not _renplay_safe_mode and _renplay_os.environ.get("RENPY_TRANSPARENT_TEXTBOX") == "1":
            _renplay_apply_transparent_textbox(True)

        _renplay_c_consume_cmd = None
        _renplay_c_start_input = None
        _renplay_c_stop_input = None
        _renplay_c_is_shown = None
        _renplay_c_reopen = None
        _renplay_c_consume_key = None
        _renplay_c_report_stats = None
        _renplay_c_consume_mouse = None
        _renplay_c_consume_rpc = None
        _renplay_c_post_rpc_reply = None
        _renplay_c_get_ss_mode = None
        _renplay_c_on_ss_saved = None
        _renplay_c_suppress_touch = None
        _renplay_c_notify_ready = None

        try:
            _renplay_self_lib = _renplay_ctypes.CDLL(None)
            _renplay_c_consume_cmd = _renplay_self_lib.renplay_bridge_consume_command
            _renplay_c_consume_cmd.argtypes = []
            _renplay_c_consume_cmd.restype = _renplay_ctypes.c_int

            _renplay_c_start_input = _renplay_self_lib.renplay_bridge_start_text_input
            _renplay_c_start_input.argtypes = []
            _renplay_c_start_input.restype = None

            _renplay_c_stop_input = _renplay_self_lib.renplay_bridge_stop_text_input
            _renplay_c_stop_input.argtypes = []
            _renplay_c_stop_input.restype = None

            _renplay_c_is_shown = _renplay_self_lib.renplay_bridge_is_keyboard_shown
            _renplay_c_is_shown.argtypes = []
            _renplay_c_is_shown.restype = _renplay_ctypes.c_int

            _renplay_c_reopen = _renplay_self_lib.renplay_bridge_reopen_if_active
            _renplay_c_reopen.argtypes = []
            _renplay_c_reopen.restype = None

            _renplay_c_consume_key = _renplay_self_lib.renplay_bridge_consume_key_event
            _renplay_c_consume_key.argtypes = [_renplay_ctypes.c_char_p, _renplay_ctypes.c_size_t]
            _renplay_c_consume_key.restype = _renplay_ctypes.c_int

            _renplay_c_report_stats = getattr(_renplay_self_lib, "renplay_bridge_report_stats", None)
            if _renplay_c_report_stats is not None:
                _renplay_c_report_stats.argtypes = [_renplay_ctypes.c_int, _renplay_ctypes.c_int]
                _renplay_c_report_stats.restype = None

            _renplay_c_consume_mouse = getattr(_renplay_self_lib, "renplay_bridge_consume_mouse_event", None)
            if _renplay_c_consume_mouse is not None:
                _renplay_c_consume_mouse.argtypes = [
                    _renplay_ctypes.POINTER(_renplay_ctypes.c_float),
                    _renplay_ctypes.POINTER(_renplay_ctypes.c_float),
                    _renplay_ctypes.POINTER(_renplay_ctypes.c_int),
                    _renplay_ctypes.POINTER(_renplay_ctypes.c_int),
                ]
                _renplay_c_consume_mouse.restype = _renplay_ctypes.c_int

            _renplay_c_consume_rpc = getattr(_renplay_self_lib, "renplay_bridge_consume_rpc", None)
            if _renplay_c_consume_rpc is not None:
                _renplay_c_consume_rpc.argtypes = [_renplay_ctypes.c_char_p, _renplay_ctypes.c_size_t]
                _renplay_c_consume_rpc.restype = _renplay_ctypes.c_int

            _renplay_c_post_rpc_reply = getattr(_renplay_self_lib, "renplay_bridge_post_rpc_reply", None)
            if _renplay_c_post_rpc_reply is not None:
                _renplay_c_post_rpc_reply.argtypes = [_renplay_ctypes.c_char_p]
                _renplay_c_post_rpc_reply.restype = None

            _renplay_c_get_ss_mode = getattr(_renplay_self_lib, "renplay_bridge_get_screenshot_mode", None)
            if _renplay_c_get_ss_mode is not None:
                _renplay_c_get_ss_mode.argtypes = []
                _renplay_c_get_ss_mode.restype = _renplay_ctypes.c_int

            _renplay_c_on_ss_saved = getattr(_renplay_self_lib, "renplay_bridge_on_screenshot_saved", None)
            if _renplay_c_on_ss_saved is not None:
                _renplay_c_on_ss_saved.argtypes = [_renplay_ctypes.c_char_p, _renplay_ctypes.c_int]
                _renplay_c_on_ss_saved.restype = None

            _renplay_c_suppress_touch = getattr(_renplay_self_lib, "renplay_bridge_should_suppress_touch_mouse", None)
            if _renplay_c_suppress_touch is not None:
                _renplay_c_suppress_touch.argtypes = []
                _renplay_c_suppress_touch.restype = _renplay_ctypes.c_int

            _renplay_c_notify_ready = getattr(_renplay_self_lib, "renplay_bridge_notify_engine_ready", None)
            if _renplay_c_notify_ready is not None:
                _renplay_c_notify_ready.argtypes = []
                _renplay_c_notify_ready.restype = None
        except Exception:
            _renplay_c_consume_cmd = None

        def _renplay_screenshot_callback(fn):
            mode = 0
            if _renplay_c_get_ss_mode is not None:
                try:
                    mode = int(_renplay_c_get_ss_mode())
                except Exception:
                    mode = 0
            base_name = _renplay_os.path.basename(fn)
            if mode in (1, 2) and _renplay_c_on_ss_saved is not None:
                raw_fn = fn.encode("utf-8") if not isinstance(fn, bytes) else fn
                delete_after = 1 if mode == 1 else 0
                try:
                    _renplay_c_on_ss_saved(raw_fn, delete_after)
                except Exception:
                    pass
            if mode == 1:
                renpy.notify("Saved screenshot to Photos")
            elif mode == 2:
                renpy.notify("Saved %s to Documents & Photos" % base_name)
            else:
                renpy.notify("Saved %s to Screenshots" % base_name)

        try:
            config.screenshot_callback = _renplay_screenshot_callback
        except Exception:
            pass

        _renplay_ctrl_exc_list = []
        for _exc_holder, _exc_names in (
            (getattr(renpy, "game", None), (
                "RestartContext", "RestartTopContext", "FullRestartException",
                "UtterRestartException", "QuitException", "JumpException",
                "JumpOutException", "CallException", "EndReplay",
            )),
            (getattr(renpy.display, "core", None), ("IgnoreEvent", "EndInteraction")),
        ):
            if _exc_holder is not None:
                for _ename in _exc_names:
                    _ecls = getattr(_exc_holder, _ename, None)
                    if _ecls is not None:
                        _renplay_ctrl_exc_list.append(_ecls)
        _renplay_control_exceptions = tuple(_renplay_ctrl_exc_list)

        _orig_renpy_load = getattr(renpy, "load", None)
        if _orig_renpy_load is not None and not getattr(_orig_renpy_load, "_renplay_autoload_wrapped", False):
            def _renplay_safe_autoload(filename, *args, **kwargs):
                pending = _state.get("pending_autoload", "")
                is_startup_autoload = bool(pending) and (_renplay_normalize_slot(filename) == pending)
                if not is_startup_autoload:
                    return _orig_renpy_load(filename, *args, **kwargs)
                try:
                    return _orig_renpy_load(filename, *args, **kwargs)
                except _renplay_control_exceptions:
                    raise
                except Exception:
                    _renplay_clear_autoload()
                    try:
                        renpy.notify("Could not resume save (incompatible script). Opening Main Menu.")
                    except Exception:
                        pass
                    return None
            _renplay_safe_autoload._renplay_autoload_wrapped = True
            renpy.load = _renplay_safe_autoload

        def _renplay_open_menu_screen(screen_name):
            try:
                in_menu = bool(renpy.context()._menu)
                is_main = bool(getattr(store, "main_menu", False))
                candidates = [screen_name]
                if screen_name == "history":
                    candidates.append("text_history")
                if is_main and screen_name == "save":
                    candidates = ["load"]
                resolved = None
                for cand in candidates:
                    if renpy.has_screen(cand) or renpy.has_label(cand) or renpy.has_label(cand + "_screen"):
                        resolved = cand
                        break
                if in_menu:
                    if resolved and renpy.get_screen(resolved):
                        if not is_main:
                            _invoke_game_menu()
                        return
                    if resolved:
                        renpy.run(ShowMenu(resolved))
                    elif not is_main:
                        _invoke_game_menu()
                    return
                if resolved:
                    renpy.run(ShowMenu(resolved))
                else:
                    _invoke_game_menu()
            except _renplay_control_exceptions:
                raise
            except Exception:
                pass

        if not _renplay_safe_mode:
            try:
                for _ev_key in (
                    "renplay_save_menu",
                    "renplay_load_menu",
                    "renplay_history_menu",
                    "renplay_prefs_menu",
                    "renplay_quicksave",
                    "renplay_quickload",
                ):
                    config.keymap.setdefault(_ev_key, [])
                    try:
                        renpy.display.behavior.event_cache.pop(_ev_key, None)
                    except Exception:
                        pass
                _renplay_keymap = renpy.Keymap(
                    renplay_save_menu=lambda: _renplay_open_menu_screen("save"),
                    renplay_load_menu=lambda: _renplay_open_menu_screen("load"),
                    renplay_history_menu=lambda: _renplay_open_menu_screen("history"),
                    renplay_prefs_menu=lambda: _renplay_open_menu_screen("preferences"),
                    renplay_quicksave=QuickSave(),
                    renplay_quickload=QuickLoad(confirm=False),
                )
                if _renplay_keymap not in config.underlay:
                    config.underlay.append(_renplay_keymap)
            except Exception:
                pass

        _renplay_pg_mods = []
        try:
            _core_pg = getattr(renpy.display.core, "pygame", None)
            if _core_pg is not None:
                _renplay_pg_mods.append(_core_pg)
        except Exception:
            pass
        for _mod_name in ("renpy.pygame", "pygame_sdl2", "pygame"):
            _m = _renplay_sys.modules.get(_mod_name)
            if _m is None:
                try:
                    _m = __import__(_mod_name, fromlist=["key", "event"])
                except Exception:
                    _m = None
            if _m is not None and _m not in _renplay_pg_mods:
                _renplay_pg_mods.append(_m)

        _renplay_pg = _renplay_pg_mods[0] if _renplay_pg_mods else None

        def _renplay_make_mouse_get_pos(orig_fn):
            def _renplay_mouse_get_pos():
                vpos = _state.get("virtual_mouse_pos")
                if vpos is not None:
                    return vpos
                return orig_fn()
            return _renplay_mouse_get_pos

        _renplay_mouse_pg_mods = list(_renplay_pg_mods)
        for _draw_pkg, _draw_mod in (
            (getattr(renpy, "gl2", None), "gl2draw"),
            (getattr(renpy, "gl", None), "gldraw"),
        ):
            _dm = getattr(_draw_pkg, _draw_mod, None) if _draw_pkg is not None else None
            _dpg = getattr(_dm, "pygame", None) if _dm is not None else None
            if _dpg is not None and _dpg not in _renplay_mouse_pg_mods:
                _renplay_mouse_pg_mods.append(_dpg)

        for _m in _renplay_mouse_pg_mods:
            _ms = getattr(_m, "mouse", None)
            if _ms is None or getattr(_ms, "_renplay_mouse_hooked", False):
                continue
            _orig_get_pos = getattr(_ms, "get_pos", None)
            if _orig_get_pos is None:
                continue
            try:
                _ms.get_pos = _renplay_make_mouse_get_pos(_orig_get_pos)
                _ms._renplay_mouse_hooked = True
            except Exception:
                pass

        if _renplay_c_start_input is not None and _renplay_pg_mods:
            def _renplay_has_screen_keyboard():
                return True

            def _renplay_is_screen_keyboard_shown():
                try:
                    return int(_renplay_c_is_shown()) != 0
                except Exception:
                    return False

            def _renplay_start_text_input(*args, **kwargs):
                try:
                    _renplay_c_start_input()
                except Exception:
                    pass

            def _renplay_stop_text_input(*args, **kwargs):
                try:
                    _renplay_c_stop_input()
                except Exception:
                    pass

            for _m in _renplay_pg_mods:
                _k = getattr(_m, "key", None)
                if _k is None:
                    continue
                _k.has_screen_keyboard_support = _renplay_has_screen_keyboard
                _k.is_screen_keyboard_shown = _renplay_is_screen_keyboard_shown
                if hasattr(_k, "text_input_active"):
                    _k.text_input_active = _renplay_is_screen_keyboard_shown
                _k.start_text_input = _renplay_start_text_input
                _k.stop_text_input = _renplay_stop_text_input

            if not _renplay_safe_mode:
                try:
                    _input_cls = renpy.display.behavior.Input
                    if not getattr(_input_cls, "_renplay_hooked", False):
                        _orig_input_render = _input_cls.render
                        _orig_input_event = _input_cls.event

                        def _renplay_input_render(self, width, height, st, at):
                            rv = _orig_input_render(self, width, height, st, at)
                            try:
                                self._renplay_wh = (rv.width, rv.height)
                            except Exception:
                                pass
                            return rv

                        def _renplay_input_event(self, ev, x, y, st):
                            if _renplay_pg is not None and getattr(self, "editable", False):
                                try:
                                    if ev.type == _renplay_pg.MOUSEBUTTONDOWN and getattr(ev, "button", 1) == 1:
                                        w, h = getattr(self, "_renplay_wh", (0, 0))
                                        if w > 0 and h > 0 and 0 <= x <= w and 0 <= y <= h:
                                            _renplay_c_reopen()
                                except Exception:
                                    pass
                            return _orig_input_event(self, ev, x, y, st)

                        _input_cls.render = _renplay_input_render
                        _input_cls.event = _renplay_input_event
                        _input_cls._renplay_hooked = True
                except Exception:
                    pass

        if not _renplay_safe_mode and _renplay_pg is not None and _renplay_c_suppress_touch is not None:
            try:
                _ctrl_mod = renpy.display.controller
                if not getattr(_ctrl_mod, "_renplay_ctrl_hooked", False):
                    _orig_ctrl_event = _ctrl_mod.event
                    _mouse_ev_types = tuple(
                        t for t in (
                            getattr(_renplay_pg, "MOUSEBUTTONDOWN", None),
                            getattr(_renplay_pg, "MOUSEBUTTONUP", None),
                            getattr(_renplay_pg, "MOUSEMOTION", None),
                        ) if t is not None
                    )

                    def _renplay_controller_event(ev):
                        if ev is not None and ev.type in _mouse_ev_types and not getattr(ev, "renplay_virtual", False):
                            try:
                                if int(_renplay_c_suppress_touch()) != 0:
                                    try:
                                        renpy.display.gesture.recognizer.cancel()
                                    except Exception:
                                        pass
                                    return None
                            except Exception:
                                pass
                            _state["virtual_mouse_pos"] = None
                        return _orig_ctrl_event(ev)

                    _ctrl_mod.event = _renplay_controller_event
                    _ctrl_mod._renplay_ctrl_hooked = True
            except Exception:
                pass

        if not _renplay_safe_mode:
            try:
                _vid_mod = renpy.display.video
                _movie_cls = getattr(_vid_mod, "Movie", None)
                if _movie_cls is not None and not getattr(_movie_cls, "_renplay_flash_hooked", False):
                    _orig_movie_render = _movie_cls.render
                    _black_movie_fill = Solid((0, 0, 0, 255))
                    _white_bg_tags = set(("pantawhite", "white", "whitebg", "bgwhite", "blanco", "flashwhite"))

                    def _renplay_is_white_backdrop():
                        try:
                            ctx = renpy.game.context()
                            layers = getattr(getattr(ctx, "scene_lists", None), "layers", None)
                            if not isinstance(layers, dict):
                                return False
                            for sle in layers.get("master", ()):
                                tag = getattr(sle, "tag", None)
                                if isinstance(tag, (str, type(u""))) and tag.lower() in _white_bg_tags:
                                    return True
                                nm = getattr(sle, "name", None)
                                if nm and str(nm[0]).lower() in _white_bg_tags:
                                    return True
                                disp = getattr(sle, "displayable", None)
                                col = getattr(disp, "color", None)
                                if col is not None and isinstance(disp, Solid):
                                    rgba = tuple(col)
                                    if len(rgba) >= 4 and rgba[0] >= 220 and rgba[1] >= 220 and rgba[2] >= 220 and rgba[3] >= 200:
                                        return True
                        except Exception:
                            pass
                        return False

                    def _renplay_movie_render(self, width, height, st, at):
                        rv = _orig_movie_render(self, width, height, st, at)
                        if (
                            rv.width == 0
                            and rv.height == 0
                            and getattr(self, "_play", None)
                            and getattr(self, "start_image", None) is None
                            and not getattr(self, "mask", None)
                            and not getattr(self, "side_mask", False)
                            and getattr(self, "size", None) is None
                            and not getattr(renpy.game.preferences, "video_image_fallback", False)
                        ):
                            ch = getattr(self, "channel", "movie")
                            is_loading = (
                                bool(renpy.audio.music.get_playing(ch))
                                or (ch in getattr(_vid_mod, "reset_channels", ()))
                                or st <= 0.15
                            )
                            if is_loading and _renplay_is_white_backdrop():
                                fw = max(1, int(width or getattr(config, "screen_width", 1920) or 1920))
                                fh = max(1, int(height or getattr(config, "screen_height", 1080) or 1080))
                                return renpy.display.render.render(_black_movie_fill, fw, fh, st, at)
                        return rv

                    _movie_cls.render = _renplay_movie_render
                    _movie_cls._renplay_flash_hooked = True
            except Exception:
                pass

        def _renplay_post_key(vk, scancode, down_unicode, mod=0):
            if _renplay_pg is None:
                return
            _renplay_pg.event.post(_renplay_pg.event.Event(
                _renplay_pg.KEYDOWN,
                key=vk,
                scancode=scancode,
                unicode=down_unicode,
                mod=mod,
                repeat=False,
            ))
            _renplay_pg.event.post(_renplay_pg.event.Event(
                _renplay_pg.KEYUP,
                key=vk,
                scancode=scancode,
                unicode=u"",
                mod=mod,
                repeat=False,
            ))

        def _renplay_post_rpc_reply_obj(obj):
            if _renplay_c_post_rpc_reply is None:
                return
            try:
                raw = _renplay_json.dumps(obj)
                if not isinstance(raw, bytes):
                    raw = raw.encode("utf-8")
                _renplay_c_post_rpc_reply(raw)
            except Exception:
                pass

        def _renplay_collect_dialogue_counts():
            try:
                seen = int(renpy.count_seen_dialogue_blocks())
                total = int(renpy.count_dialogue_blocks())
                return seen, total
            except Exception:
                return 0, 0

        def _renplay_write_stats_file(seen, total):
            save_dir = _renplay_os.environ.get("RENPY_SAVE_DIRECTORY", "")
            if not save_dir or not _renplay_os.path.isdir(save_dir):
                return
            payload = {
                "sessionId": _state["session_id"],
                "elapsedSeconds": max(0.0, float(_renplay_time.time() - _state["session_start"])),
                "seenBlocks": int(seen),
                "totalBlocks": int(total),
            }
            tmp_path = _renplay_os.path.join(save_dir, ".renplay_stats.tmp")
            dst_path = _renplay_os.path.join(save_dir, ".renplay_stats.json")
            try:
                fp = open(tmp_path, "w")
                try:
                    fp.write(_renplay_json.dumps(payload))
                finally:
                    fp.close()
                _renplay_os.rename(tmp_path, dst_path)
            except Exception:
                pass

        def _renplay_scope_object(scope_name):
            if scope_name == "persistent":
                return renpy.game.persistent
            return renpy.store

        def _renplay_var_kind_and_preview(val):
            if isinstance(val, bool):
                return "bool", ("true" if val else "false"), True
            if isinstance(val, int):
                return "int", str(val), True
            if isinstance(val, float):
                return "float", str(val), True
            if isinstance(val, type(u"")) or isinstance(val, str):
                s = str(val) if len(val) <= 120 else str(val[:120]) + "..."
                return "str", s, True
            try:
                rep = repr(val)
                if len(rep) > 120:
                    rep = rep[:120] + "..."
                return "object", rep, False
            except Exception:
                return "object", "<object>", False

        def _renplay_handle_rpc(req):
            op = req.get("op", "")
            if op == "set_volume":
                val = max(0.0, min(1.0, float(req.get("value", 1.0))))
                if hasattr(preferences, "set_volume"):
                    preferences.set_volume("main", val)
                elif hasattr(preferences, "volumes") and isinstance(preferences.volumes, dict):
                    preferences.volumes["main"] = val
                return
            if op == "set_transparent_textbox":
                if _renplay_safe_mode:
                    return
                _renplay_apply_transparent_textbox(bool(req.get("enabled", False)))
                return
            if op == "open_console":
                if _renplay_safe_mode:
                    return
                try:
                    if getattr(_console, "console", None) is None and hasattr(_console, "DebugConsole"):
                        config.console = True
                        _console.console = _console.DebugConsole()
                    _console.enter()
                except _renplay_control_exceptions:
                    raise
                except Exception:
                    pass
                return
            if op == "reload_script":
                if _renplay_safe_mode:
                    return
                try:
                    renpy.exports.reload_script()
                except _renplay_control_exceptions:
                    raise
                except Exception:
                    pass
                return
            if op == "set_variants":
                if _renplay_safe_mode:
                    _renplay_post_rpc_reply_obj({"op": "set_variants", "ok": False, "error": "Disabled in Safe Mode"})
                    return
                variants = req.get("variants", [])
                if isinstance(variants, list) and variants:
                    try:
                        clean_vars = [str(v) for v in variants if v]
                        config.variants = clean_vars + [None]
                        try:
                            renpy.display.touch = ("touch" in clean_vars)
                        except Exception:
                            pass
                        try:
                            renpy.style.rebuild()
                        except Exception:
                            pass
                        renpy.exports.restart_interaction()
                        _renplay_post_rpc_reply_obj({"op": "set_variants", "ok": True, "variants": clean_vars})
                    except Exception as exc:
                        _renplay_post_rpc_reply_obj({"op": "set_variants", "ok": False, "error": str(exc)})
                return
            if op == "unlock_gallery":
                if _renplay_safe_mode:
                    _renplay_post_rpc_reply_obj({"op": "unlock_gallery", "ok": False, "error": "Disabled in Safe Mode"})
                    return
                _warnings = []
                _saved_seen_ever = None
                _saved_seen_images = None
                _saved_seen_audio = None
                _flipped_flags = []
                try:
                    p = getattr(renpy.game, "persistent", None)
                    if p is None:
                        _renplay_post_rpc_reply_obj({
                            "op": "unlock_gallery",
                            "ok": False,
                            "error": "Persistent storage is not ready yet",
                        })
                        return

                    # Snapshot mutable persistent fields so we can roll back cleanly if saving fails.
                    _cur_ever = getattr(p, "_seen_ever", None)
                    if isinstance(_cur_ever, dict):
                        _saved_seen_ever = dict(_cur_ever)
                    _cur_imgs = getattr(p, "_seen_images", None)
                    if isinstance(_cur_imgs, (dict, set)):
                        _saved_seen_images = _cur_imgs.copy()
                    _cur_audio = getattr(p, "_seen_audio", None)
                    if isinstance(_cur_audio, (dict, set)):
                        _saved_seen_audio = _cur_audio.copy()

                    # 1. Mark real string labels seen (NEVER dump AST node tuples from namemap;
                    #    that bloats persistent with 100k+ keys and can break save/load).
                    label_count = 0
                    try:
                        if getattr(p, "_seen_ever", None) is None or not isinstance(p._seen_ever, dict):
                            p._seen_ever = {}
                        namemap = getattr(getattr(renpy.game, "script", None), "namemap", None)
                        if isinstance(namemap, dict):
                            _max_labels = 5000
                            _str_types = (str,) if str is not bytes else (str, unicode)
                            for k in list(namemap.keys()):
                                if not isinstance(k, _str_types):
                                    continue
                                if k.startswith("_") or " " in k:
                                    continue
                                if k not in p._seen_ever:
                                    p._seen_ever[k] = True
                                    label_count += 1
                                if label_count >= _max_labels:
                                    _warnings.append("Label unlock capped at %d entries" % _max_labels)
                                    break
                    except Exception as exc:
                        _warnings.append("Labels skipped: %s" % str(exc))

                    # 2. Mark declared display images seen.
                    image_count = 0
                    try:
                        if getattr(p, "_seen_images", None) is None:
                            p._seen_images = {}
                        imgs = getattr(getattr(renpy.display, "image", None), "images", None)
                        if isinstance(imgs, dict):
                            if isinstance(p._seen_images, dict):
                                for ik in list(imgs.keys()):
                                    p._seen_images[ik] = True
                                    image_count += 1
                            elif isinstance(p._seen_images, set):
                                for ik in list(imgs.keys()):
                                    p._seen_images.add(ik)
                                    image_count += 1
                    except Exception as exc:
                        _warnings.append("Images skipped: %s" % str(exc))

                    # 3. Mark game audio tracks seen.
                    audio_count = 0
                    try:
                        if getattr(p, "_seen_audio", None) is None:
                            p._seen_audio = {}
                        _audio_exts = (".ogg", ".mp3", ".wav", ".opus", ".flac", ".m4a", ".aac", ".webm")
                        if isinstance(getattr(p, "_seen_audio", None), (dict, set)):
                            for _dir, _fn in renpy.loader.listdirfiles(common=False, game=True):
                                if _fn and _fn.lower().endswith(_audio_exts):
                                    if isinstance(p._seen_audio, dict):
                                        p._seen_audio[_fn] = True
                                        audio_count += 1
                                    else:
                                        p._seen_audio.add(_fn)
                                        audio_count += 1
                    except Exception as exc:
                        _warnings.append("Audio skipped: %s" % str(exc))

                    # 4. Patch gallery/music-room/replay unlock predicates idempotently.
                    #    Do NOT override Replay.__init__ or global renpy.exports.seen_* functions,
                    #    as games rely on those for story branching and save/load serialization.
                    try:
                        _gi_cls = getattr(renpy.store, "__GalleryImage", None)
                        if _gi_cls is not None and not getattr(_gi_cls, "_renplay_unlock_hooked", False):
                            _gi_cls.check_unlock = lambda self, all_prior: True
                            _gi_cls._renplay_unlock_hooked = True
                    except Exception as exc:
                        _warnings.append("GalleryImage hook skipped: %s" % str(exc))

                    try:
                        _gb_cls = getattr(renpy.store, "__GalleryButton", None)
                        if _gb_cls is not None and not getattr(_gb_cls, "_renplay_unlock_hooked", False):
                            _gb_cls.check_unlock = lambda self: True
                            _gb_cls._renplay_unlock_hooked = True
                    except Exception as exc:
                        _warnings.append("GalleryButton hook skipped: %s" % str(exc))

                    try:
                        _gal_cls = getattr(renpy.store, "Gallery", None)
                        if _gal_cls is not None and hasattr(_gal_cls, "is_unlocked") and not getattr(_gal_cls, "_renplay_unlock_hooked", False):
                            _gal_cls.is_unlocked = lambda self, *args, **kwargs: True
                            _gal_cls._renplay_unlock_hooked = True
                    except Exception as exc:
                        _warnings.append("Gallery hook skipped: %s" % str(exc))

                    try:
                        _mr_cls = getattr(renpy.store, "MusicRoom", None)
                        if _mr_cls is not None and hasattr(_mr_cls, "is_unlocked") and not getattr(_mr_cls, "_renplay_unlock_hooked", False):
                            _mr_cls.is_unlocked = lambda self, filename: True
                            _mr_cls._renplay_unlock_hooked = True
                    except Exception as exc:
                        _warnings.append("MusicRoom hook skipped: %s" % str(exc))

                    _rp_cls = getattr(renpy.store, "Replay", None)
                    try:
                        if _rp_cls is not None and hasattr(_rp_cls, "get_sensitive") and not getattr(_rp_cls, "_renplay_unlock_hooked", False):
                            _rp_cls.get_sensitive = lambda self: True
                            _rp_cls._renplay_unlock_hooked = True
                    except Exception as exc:
                        _warnings.append("Replay hook skipped: %s" % str(exc))

                    # 5. Clear conditions on live Gallery/MusicRoom/Replay instances in store dicts.
                    gallery_count = 0
                    try:
                        _store_dicts = [renpy.store.__dict__]
                        _py_mod = getattr(renpy, "python", None)
                        if _py_mod is not None and isinstance(getattr(_py_mod, "store_dicts", None), dict):
                            for _sd in _py_mod.store_dicts.values():
                                if isinstance(_sd, dict) and _sd is not renpy.store.__dict__:
                                    _store_dicts.append(_sd)
                        _seen_objs = set()
                        for _sd in _store_dicts:
                            for obj in list(_sd.values()):
                                _oid = id(obj)
                                if _oid in _seen_objs:
                                    continue
                                _seen_objs.add(_oid)
                                if hasattr(obj, "buttons") and hasattr(obj, "make_button"):
                                    gallery_count += 1
                                    try:
                                        obj.unlocked_advance = True
                                    except Exception:
                                        pass
                                    _btns = []
                                    if isinstance(getattr(obj, "buttons", None), dict):
                                        _btns.extend(obj.buttons.values())
                                    if isinstance(getattr(obj, "button_list", None), (list, tuple)):
                                        _btns.extend(obj.button_list)
                                    for btn in _btns:
                                        try:
                                            btn.conditions = []
                                            for _gimg in getattr(btn, "images", []):
                                                try:
                                                    _gimg.conditions = []
                                                except Exception:
                                                    pass
                                        except Exception:
                                            pass
                                elif hasattr(obj, "playlist") and hasattr(obj, "always_unlocked"):
                                    try:
                                        if isinstance(obj.always_unlocked, set):
                                            for _track in getattr(obj, "playlist", []):
                                                try:
                                                    hash(_track)
                                                except TypeError:
                                                    continue
                                                obj.always_unlocked.add(_track)
                                    except Exception:
                                        pass
                                elif _rp_cls is not None and isinstance(obj, _rp_cls):
                                    try:
                                        obj.locked = False
                                    except Exception:
                                        pass
                    except Exception as exc:
                        _warnings.append("Store scan skipped: %s" % str(exc))

                    # 6. Only flip explicitly named unlock-boolean persistent flags (never broad
                    #    story flags like scene_*, ending_*, extra_*, bonus_*).
                    flag_count = 0
                    try:
                        _pos_pat = _renplay_re.compile(
                            r"(?:^|_)(?:unlock|unlocked)(?:$|_|\d)|^(?:gallery|cg|replay|album)_unlock(?:ed)?(?:$|_|\d)",
                            _renplay_re.I,
                        )
                        _neg_pat = _renplay_re.compile(
                            r"(?:^|_)(?:hide|hidden|disable|disabled|censor|censored|mute|skip|cheat|debug|hard|bad|fail|block|reset|auto|confirm|prompt|warning|tutorial|sfw|family|migration|migrated|init|initialized|loaded|ready|seen|check|checked)(?:$|_|\d)",
                            _renplay_re.I,
                        )
                        _p_dict = getattr(p, "__dict__", {})
                        for _pk in list(_p_dict.keys()):
                            _pks = str(_pk)
                            if _pks.startswith("_"):
                                continue
                            if _p_dict.get(_pk) is not False:
                                continue
                            _lower_pk = _pks.lower()
                            if "locked" in _lower_pk and "unlocked" not in _lower_pk:
                                continue
                            if _neg_pat.search(_pks):
                                continue
                            if _pos_pat.search(_pks):
                                try:
                                    setattr(p, _pk, True)
                                    _flipped_flags.append(_pk)
                                    flag_count += 1
                                except Exception:
                                    pass
                    except Exception as exc:
                        _warnings.append("Persistent flags skipped: %s" % str(exc))

                    # Persist safely; roll back in-memory mutations if save_persistent fails.
                    try:
                        renpy.loadsave.save_persistent()
                    except Exception as save_exc:
                        if _saved_seen_ever is not None:
                            p._seen_ever = _saved_seen_ever
                        if _saved_seen_images is not None:
                            p._seen_images = _saved_seen_images
                        if _saved_seen_audio is not None:
                            p._seen_audio = _saved_seen_audio
                        for _fk in _flipped_flags:
                            try:
                                setattr(p, _fk, False)
                            except Exception:
                                pass
                        _renplay_post_rpc_reply_obj({
                            "op": "unlock_gallery",
                            "ok": False,
                            "error": "Could not save persistent data (rolled back): %s" % str(save_exc),
                        })
                        return

                    renpy.exports.restart_interaction()
                    _renplay_post_rpc_reply_obj({
                        "op": "unlock_gallery",
                        "ok": True,
                        "images": image_count,
                        "blocks": label_count,
                        "audio": audio_count,
                        "galleries": gallery_count,
                        "flags": flag_count,
                        "warnings": _warnings,
                    })
                except Exception as exc:
                    if _saved_seen_ever is not None:
                        try:
                            renpy.game.persistent._seen_ever = _saved_seen_ever
                        except Exception:
                            pass
                    if _saved_seen_images is not None:
                        try:
                            renpy.game.persistent._seen_images = _saved_seen_images
                        except Exception:
                            pass
                    if _saved_seen_audio is not None:
                        try:
                            renpy.game.persistent._seen_audio = _saved_seen_audio
                        except Exception:
                            pass
                    for _fk in _flipped_flags:
                        try:
                            setattr(renpy.game.persistent, _fk, False)
                        except Exception:
                            pass
                    _renplay_post_rpc_reply_obj({"op": "unlock_gallery", "ok": False, "error": str(exc)})
                return
            if op == "list_vars":
                scope = req.get("scope", "store")
                query = str(req.get("query", "")).strip().lower()
                target = _renplay_scope_object(scope)
                items = []
                skip_names = set(["persistent", "renpy", "config", "store", "preferences", "style", "build", "os", "sys"])
                raw_dict = getattr(target, "__dict__", {})
                for k in sorted(raw_dict.keys()):
                    ks = str(k)
                    if ks.startswith("_") or ks in skip_names:
                        continue
                    if query and query not in ks.lower():
                        continue
                    val = raw_dict[k]
                    if callable(val) or isinstance(val, type(_renplay_os)):
                        continue
                    kind, preview, editable = _renplay_var_kind_and_preview(val)
                    items.append({
                        "name": ks,
                        "kind": kind,
                        "value": preview,
                        "editable": editable,
                        "frozen": (scope, ks) in _state["frozen_vars"],
                    })
                    if len(items) >= 150:
                        break
                _renplay_post_rpc_reply_obj({"op": "list_vars", "scope": scope, "items": items})
                return
            if op == "set_var":
                if _renplay_safe_mode:
                    _renplay_post_rpc_reply_obj({"op": "set_var", "ok": False, "error": "Disabled in Safe Mode"})
                    return
                scope = req.get("scope", "store")
                name = str(req.get("name", ""))
                kind = str(req.get("kind", "str"))
                raw_val = str(req.get("value", ""))
                freeze = bool(req.get("freeze", False))
                target = _renplay_scope_object(scope)
                try:
                    if kind == "bool":
                        parsed = raw_val.strip().lower() in ("1", "true", "yes", "on")
                    elif kind == "int":
                        parsed = int(raw_val.strip())
                    elif kind == "float":
                        parsed = float(raw_val.strip())
                    else:
                        parsed = raw_val
                    setattr(target, name, parsed)
                    if freeze:
                        _state["frozen_vars"][(scope, name)] = parsed
                    renpy.exports.restart_interaction()
                    _renplay_post_rpc_reply_obj({"op": "set_var", "ok": True, "name": name})
                except Exception as exc:
                    _renplay_post_rpc_reply_obj({"op": "set_var", "ok": False, "error": str(exc)})
                return
            if op == "toggle_freeze":
                if _renplay_safe_mode:
                    return
                scope = req.get("scope", "store")
                name = str(req.get("name", ""))
                key = (scope, name)
                frozen_vars = _state["frozen_vars"]
                if key in frozen_vars:
                    del frozen_vars[key]
                    frozen = False
                else:
                    target = _renplay_scope_object(scope)
                    frozen_vars[key] = getattr(target, name, None)
                    frozen = True
                _renplay_post_rpc_reply_obj({"op": "toggle_freeze", "scope": scope, "name": name, "frozen": frozen})

        _renplay_key_buf = _renplay_ctypes.create_string_buffer(512)
        _renplay_rpc_buf = _renplay_ctypes.create_string_buffer(16384)
        _renplay_mx = _renplay_ctypes.c_float(0.0)
        _renplay_my = _renplay_ctypes.c_float(0.0)
        _renplay_mbtn = _renplay_ctypes.c_int(1)
        _renplay_mtype = _renplay_ctypes.c_int(0)

        def _renplay_poll_bridge():
            if not _state["ready_notified"]:
                _state["ready_ticks"] += 1
                if _state["ready_ticks"] >= 2:
                    _state["ready_notified"] = True
                    if _renplay_c_notify_ready is not None:
                        try:
                            _renplay_c_notify_ready()
                        except Exception:
                            pass
            if _state["pending_autoload"] and bool(getattr(store, "main_menu", False)):
                _slot = _state["pending_autoload"]
                _state["pending_autoload"] = ""
                _renplay_os.environ.pop("RENPY_AUTO_LOAD", None)
                _renplay_os.environ.pop("RENPY_SKIP_SPLASHSCREEN", None)
                try:
                    renpy.loadsave.location.scan()
                except Exception:
                    pass
                if renpy.can_load(_slot):
                    try:
                        renpy.run(FileLoad(_slot, confirm=False, slot=True))
                    except _renplay_control_exceptions:
                        raise
                    except Exception:
                        try:
                            renpy.load(_slot)
                        except _renplay_control_exceptions:
                            raise
                        except Exception:
                            pass
            if _renplay_c_consume_cmd is None:
                return

            if _state["frozen_vars"]:
                for (_fscope, _fname), _fval in list(_state["frozen_vars"].items()):
                    try:
                        setattr(_renplay_scope_object(_fscope), _fname, _fval)
                    except Exception:
                        pass

            now = _renplay_time.time()
            if _renplay_c_report_stats is not None and now - _state["last_stats_report"] >= 2.0:
                _state["last_stats_report"] = now
                seen, total = _renplay_collect_dialogue_counts()
                _renplay_c_report_stats(seen, total)
                if now - _state["last_stats_flush"] >= 10.0:
                    _state["last_stats_flush"] = now
                    _renplay_write_stats_file(seen, total)

            if _renplay_pg is not None and _renplay_c_consume_key is not None:
                try:
                    while True:
                        n = int(_renplay_c_consume_key(_renplay_key_buf, 512))
                        if n <= 0:
                            break
                        payload = _renplay_key_buf.raw[:n].decode("utf-8", "replace")
                        if payload.startswith("T:"):
                            text = payload[2:]
                            if _state["mod_mask"] != 0:
                                for ch in text:
                                    _renplay_post_key(ord(ch.lower()), 0, ch, mod=_state["mod_mask"])
                            else:
                                try:
                                    _renplay_pg.event.set_allowed(_renplay_pg.TEXTINPUT)
                                except Exception:
                                    pass
                                _renplay_pg.event.post(_renplay_pg.event.Event(
                                    _renplay_pg.TEXTINPUT,
                                    text=text,
                                ))
                        elif payload == "K:BACKSPACE":
                            _renplay_post_key(
                                _renplay_pg.K_BACKSPACE,
                                getattr(_renplay_pg, "KSCAN_BACKSPACE", 42),
                                u"\b",
                                mod=_state["mod_mask"],
                            )
                        elif payload == "K:RETURN":
                            _renplay_post_key(
                                _renplay_pg.K_RETURN,
                                getattr(_renplay_pg, "KSCAN_RETURN", 40),
                                u"\r",
                                mod=_state["mod_mask"],
                            )
                        elif payload == "K:ESCAPE":
                            _renplay_post_key(
                                _renplay_pg.K_ESCAPE,
                                getattr(_renplay_pg, "KSCAN_ESCAPE", 41),
                                u"\x1b",
                                mod=_state["mod_mask"],
                            )
                        elif payload.startswith("M:CTRL:"):
                            _ctrl = getattr(_renplay_pg, "KMOD_LCTRL", 0x0040)
                            if payload.endswith(":1"):
                                _state["mod_mask"] |= _ctrl
                            else:
                                _state["mod_mask"] &= ~_ctrl
                        elif payload.startswith("M:ALT:"):
                            _alt = getattr(_renplay_pg, "KMOD_LALT", 0x0100)
                            if payload.endswith(":1"):
                                _state["mod_mask"] |= _alt
                            else:
                                _state["mod_mask"] &= ~_alt
                except Exception:
                    pass

            if _renplay_pg is not None and _renplay_c_consume_mouse is not None:
                try:
                    pw, ph = renpy.get_physical_size()
                    while int(_renplay_c_consume_mouse(
                        _renplay_ctypes.byref(_renplay_mx),
                        _renplay_ctypes.byref(_renplay_my),
                        _renplay_ctypes.byref(_renplay_mbtn),
                        _renplay_ctypes.byref(_renplay_mtype),
                    )) != 0:
                        px = int(max(0.0, min(1.0, float(_renplay_mx.value))) * max(1, int(pw)))
                        py = int(max(0.0, min(1.0, float(_renplay_my.value))) * max(1, int(ph)))
                        etype = int(_renplay_mtype.value)
                        btn = int(_renplay_mbtn.value)
                        if etype == 3:
                            _state["virtual_mouse_pos"] = None
                            continue
                        if etype == 0:
                            prev = _state.get("virtual_mouse_pos")
                            if prev == (px, py):
                                continue
                            rel = (px - prev[0], py - prev[1]) if prev is not None else (0, 0)
                            _state["virtual_mouse_pos"] = (px, py)
                            _renplay_pg.event.post(_renplay_pg.event.Event(
                                _renplay_pg.MOUSEMOTION,
                                pos=(px, py),
                                rel=rel,
                                buttons=(0, 0, 0),
                                renplay_virtual=True,
                            ))
                        elif etype == 1:
                            _state["virtual_mouse_pos"] = (px, py)
                            _renplay_pg.event.post(_renplay_pg.event.Event(
                                _renplay_pg.MOUSEBUTTONDOWN,
                                pos=(px, py),
                                button=btn,
                                renplay_virtual=True,
                            ))
                        elif etype == 2:
                            _state["virtual_mouse_pos"] = (px, py)
                            _renplay_pg.event.post(_renplay_pg.event.Event(
                                _renplay_pg.MOUSEBUTTONUP,
                                pos=(px, py),
                                button=btn,
                                renplay_virtual=True,
                            ))
                except Exception:
                    pass

            if not _renplay_safe_mode and (_force_rollback or _force_skip):
                if _force_rollback and not getattr(renpy.store, "_rollback", True):
                    try:
                        renpy.store._rollback = True
                    except Exception:
                        pass
                if _force_skip and not getattr(renpy.store, "_skipping", True):
                    try:
                        renpy.store._skipping = True
                    except Exception:
                        pass

            if _renplay_c_consume_rpc is not None:
                try:
                    while True:
                        rn = int(_renplay_c_consume_rpc(_renplay_rpc_buf, 16384))
                        if rn <= 0:
                            break
                        raw_req = _renplay_rpc_buf.raw[:rn].decode("utf-8", "replace")
                        _renplay_handle_rpc(_renplay_json.loads(raw_req))
                except _renplay_control_exceptions:
                    raise
                except Exception:
                    pass

            while True:
                try:
                    cmd = int(_renplay_c_consume_cmd())
                except Exception:
                    break
                if cmd == 0:
                    break
                if cmd == 10:
                    seen, total = _renplay_collect_dialogue_counts()
                    _renplay_write_stats_file(seen, total)
                    try:
                        renpy.loadsave.save_persistent()
                    except Exception:
                        pass
                    try:
                        _renplay_sys.stdout.flush()
                        _renplay_sys.stderr.flush()
                    except Exception:
                        pass
                    _renplay_os._exit(0)
                try:
                    if cmd == 1:
                        renpy.queue_event("game_menu")
                    elif cmd == 2:
                        renpy.queue_event("rollback")
                    elif cmd == 3:
                        renpy.queue_event("toggle_skip")
                    elif cmd == 4:
                        renpy.queue_event("toggle_afm")
                    elif cmd == 5:
                        renpy.queue_event("hide_windows")
                    elif cmd == 6:
                        renpy.queue_event("screenshot")
                    elif cmd == 7:
                        if _renplay_safe_mode:
                            renpy.run(QuickSave())
                        else:
                            renpy.queue_event("renplay_quicksave")
                    elif cmd == 8:
                        if _renplay_safe_mode:
                            renpy.run(QuickLoad(confirm=False))
                        else:
                            renpy.queue_event("renplay_quickload")
                    elif cmd == 11 and not _renplay_safe_mode:
                        renpy.queue_event("renplay_save_menu")
                    elif cmd == 12 and not _renplay_safe_mode:
                        renpy.queue_event("renplay_load_menu")
                    elif cmd == 13 and not _renplay_safe_mode:
                        renpy.queue_event("renplay_history_menu")
                    elif cmd == 14 and not _renplay_safe_mode:
                        renpy.queue_event("renplay_prefs_menu")
                except _renplay_control_exceptions:
                    raise
                except Exception:
                    pass

        if _renplay_poll_bridge not in config.periodic_callbacks:
            config.periodic_callbacks.append(_renplay_poll_bridge)
    """#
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
