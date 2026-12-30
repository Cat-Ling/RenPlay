// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum SettingsCategory: String, CaseIterable, Sendable, Hashable {
    case playbackAndEngine = "Playback & Engine"
    case controlsAndOverlay = "Controls & Overlay"
    case savesAndScreenshots = "Saves & Screenshots"
    case storageAndTransfers = "Storage & Transfers"
    case diagnosticsAndAbout = "Diagnostics & About"

    public var displayName: String { rawValue }
}

public enum SettingsRoute: String, Sendable, Hashable {
    case playback
    case renpyOptions
    case bundledEngines
    case controlsOverlay
    case touchGestures
    case savesScreenshots
    case storageManager
    case categories
    case smbShares
    case scanImport
    case shareDiagnostics
    case aboutLicenses
}

public struct SettingsSearchItem: Identifiable, Sendable, Hashable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let category: SettingsCategory
    public let route: SettingsRoute
    public let systemImage: String
    public let keywords: [String]

    public init(
        id: String,
        title: String,
        subtitle: String,
        category: SettingsCategory,
        route: SettingsRoute,
        systemImage: String,
        keywords: [String]
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.category = category
        self.route = route
        self.systemImage = systemImage
        self.keywords = keywords
    }
}

public enum SettingsSearchCatalog {
    public static let allItems: [SettingsSearchItem] = [
        // Playback & Engine
        SettingsSearchItem(
            id: "engine-matching",
            title: "Engine Matching",
            subtitle: "Choose closest version or latest in branch",
            category: .playbackAndEngine,
            route: .playback,
            systemImage: "cpu",
            keywords: ["closest", "latest", "branch", "auto", "version", "renpy", "detect", "syntax", "bytecode", "mismatch"]
        ),
        SettingsSearchItem(
            id: "default-rotation",
            title: "Default Rotation",
            subtitle: "Auto, Landscape, or Portrait screen lock",
            category: .playbackAndEngine,
            route: .playback,
            systemImage: "rotate.right",
            keywords: ["orientation", "landscape", "portrait", "screen", "horizontal", "vertical", "lock", "spin"]
        ),
        SettingsSearchItem(
            id: "allow-network",
            title: "Allow Network by Default",
            subtitle: "Permit games to open non-local sockets",
            category: .playbackAndEngine,
            route: .playback,
            systemImage: "network",
            keywords: ["internet", "online", "wifi", "socket", "blocked", "network access", "RENPY_ALLOW_NETWORK"]
        ),
        SettingsSearchItem(
            id: "master-volume",
            title: "Master Volume",
            subtitle: "Global audio level applied to Ren'Py mixer",
            category: .playbackAndEngine,
            route: .playback,
            systemImage: "speaker.wave.2",
            keywords: ["audio", "sound", "mute", "music", "sfx", "voice", "loud", "quiet", "RENPY_MASTER_VOLUME"]
        ),
        SettingsSearchItem(
            id: "developer-mode",
            title: "Developer Mode",
            subtitle: "Enable config.developer debugging tools",
            category: .playbackAndEngine,
            route: .renpyOptions,
            systemImage: "hammer",
            keywords: ["dev", "debug", "cheat", "traceback", "reload", "shift+d", "RENPY_DEV_MODE"]
        ),
        SettingsSearchItem(
            id: "enable-console",
            title: "Enable Console",
            subtitle: "Unlock Ren'Py interactive Python console",
            category: .playbackAndEngine,
            route: .renpyOptions,
            systemImage: "terminal",
            keywords: ["cheat", "shift+o", "python", "repl", "command", "debug", "RENPY_ENABLE_CONSOLE"]
        ),
        SettingsSearchItem(
            id: "less-memory",
            title: "Use Less Memory",
            subtitle: "Reduce image cache and memory footprint",
            category: .playbackAndEngine,
            route: .renpyOptions,
            systemImage: "memorychip",
            keywords: ["ram", "memory", "crash", "jetsam", "oom", "killed", "black screen", "heavy", "low memory", "RENPY_LESS_MEMORY"]
        ),
        SettingsSearchItem(
            id: "less-updates",
            title: "Less Screen Updates",
            subtitle: "Lower redraw frequency to save power",
            category: .playbackAndEngine,
            route: .renpyOptions,
            systemImage: "battery.75percent",
            keywords: ["battery", "heat", "lag", "stutter", "power", "redraw", "performance", "RENPY_LESS_UPDATES"]
        ),
        SettingsSearchItem(
            id: "force-rollback",
            title: "Force Rollback",
            subtitle: "Keep rollback enabled even if disabled by script",
            category: .playbackAndEngine,
            route: .renpyOptions,
            systemImage: "backward.frame",
            keywords: ["rewind", "undo", "back", "previous", "dialogue", "RENPY_FORCE_ROLLBACK"]
        ),
        SettingsSearchItem(
            id: "force-skip",
            title: "Force Skip",
            subtitle: "Allow fast-forwarding through dialogue",
            category: .playbackAndEngine,
            route: .renpyOptions,
            systemImage: "forward.frame",
            keywords: ["fast forward", "skip", "speed", "dialogue", "RENPY_FORCE_SKIP"]
        ),
        SettingsSearchItem(
            id: "skip-unseen",
            title: "Skip Unseen Text",
            subtitle: "Allow skipping unread dialogue lines",
            category: .playbackAndEngine,
            route: .renpyOptions,
            systemImage: "forward.end",
            keywords: ["unread", "fast forward", "skip all", "new text", "RENPY_FORCE_UNSEEN_SKIP"]
        ),
        SettingsSearchItem(
            id: "transparent-textboxes",
            title: "Transparent Textboxes",
            subtitle: "Apply semi-transparent dialogue window style",
            category: .playbackAndEngine,
            route: .renpyOptions,
            systemImage: "rectangle.dashed",
            keywords: ["dialogue box", "say_window", "clear", "opacity", "hide box", "RENPY_TRANSPARENT_TEXTBOX"]
        ),
        SettingsSearchItem(
            id: "compatibility-patches",
            title: "Compatibility Patches",
            subtitle: "Shim Windows APIs, paths, missing fonts, and legacy scripts",
            category: .playbackAndEngine,
            route: .renpyOptions,
            systemImage: "wrench.and.screwdriver",
            keywords: ["windows", "windll", "ctypes", "startfile", "backslash", "path", "font", "preference", "tooltip", "narrator", "indentation", "fix", "patch", "error", "RENPY_COMPAT_PATCHES"]
        ),
        SettingsSearchItem(
            id: "override-variant",
            title: "Override Device Variant",
            subtitle: "Force pc, tablet, phone, or large UI variants",
            category: .playbackAndEngine,
            route: .renpyOptions,
            systemImage: "rectangle.3.group",
            keywords: ["pc", "tablet", "phone", "mobile", "touch", "large", "small", "ui", "layout", "cutoff", "cut off", "tiny text", "RENPY_VARIANT"]
        ),
        SettingsSearchItem(
            id: "bundled-engines",
            title: "Bundled Engines",
            subtitle: "Inspect included Ren'Py runtime frameworks",
            category: .playbackAndEngine,
            route: .bundledEngines,
            systemImage: "shippingbox",
            keywords: ["7.4.11", "7.5.3", "7.6.3", "7.7.3", "7.8.4", "7.8.7", "8.0.3", "8.1.3", "8.2.3", "8.3.4", "8.3.7", "8.4.1", "8.5.0", "8.5.2", "8.5.3", "8.6.2", "python", "sdl2", "sdl3", "framework", "runtime"]
        ),

        // Controls & Overlay
        SettingsSearchItem(
            id: "show-overlay",
            title: "Show In-Game Overlay",
            subtitle: "Display the floating Overlay button in games",
            category: .controlsAndOverlay,
            route: .controlsOverlay,
            systemImage: "circle.circle",
            keywords: ["hud", "floating", "button", "menu", "hide", "overlay"]
        ),
        SettingsSearchItem(
            id: "show-quick-bar",
            title: "Show Quick Bar",
            subtitle: "Keep Rollback, Keyboard, Skip, and Quick Save visible",
            category: .controlsAndOverlay,
            route: .controlsOverlay,
            systemImage: "rectangle.grid.1x2",
            keywords: ["toolbar", "rollback", "rewind", "keyboard", "quick save", "skip", "long press"]
        ),
        SettingsSearchItem(
            id: "fps-counter",
            title: "Show FPS Counter",
            subtitle: "Show live frames per second during playback",
            category: .controlsAndOverlay,
            route: .controlsOverlay,
            systemImage: "speedometer",
            keywords: ["frames", "framerate", "hz", "performance", "badge", "counter", "fps"]
        ),
        SettingsSearchItem(
            id: "overlay-opacity",
            title: "Overlay Opacity",
            subtitle: "Adjust translucency of the In-Game Overlay",
            category: .controlsAndOverlay,
            route: .controlsOverlay,
            systemImage: "circle.lefthalf.filled",
            keywords: ["transparency", "alpha", "dim", "fade", "hud"]
        ),
        SettingsSearchItem(
            id: "mouse-speed",
            title: "Virtual Mouse Speed",
            subtitle: "Tune pointer sensitivity on the trackpad",
            category: .controlsAndOverlay,
            route: .controlsOverlay,
            systemImage: "computermouse",
            keywords: ["cursor", "pointer", "trackpad", "hover", "right click", "sensitivity", "mouse"]
        ),
        SettingsSearchItem(
            id: "touch-gestures",
            title: "Touch Gestures",
            subtitle: "Map multi-finger taps and swipes to game actions",
            category: .controlsAndOverlay,
            route: .touchGestures,
            systemImage: "hand.draw",
            keywords: ["two finger", "three finger", "swipe", "tap", "shortcut", "multitouch", "history", "save menu", "accidental", "rewind"]
        ),

        // Saves & Screenshots
        SettingsSearchItem(
            id: "screenshot-destination",
            title: "Save Screenshots To",
            subtitle: "Documents Folder, Photos App, or Both",
            category: .savesAndScreenshots,
            route: .savesScreenshots,
            systemImage: "camera",
            keywords: ["photos", "camera roll", "gallery", "png", "capture", "documents", "screenshots", "RENPY_SCREENSHOT_PATTERN"]
        ),
        SettingsSearchItem(
            id: "backups-kept",
            title: "Backups Kept",
            subtitle: "Deduplicated launch backups (capped at 150 MB/game)",
            category: .savesAndScreenshots,
            route: .savesScreenshots,
            systemImage: "clock.arrow.circlepath",
            keywords: ["auto backup", "zip", "restore", "limit", "rotate", "150mb", "storage", "save", "backup"]
        ),

        // Storage & Transfers
        SettingsSearchItem(
            id: "categories",
            title: "Categories",
            subtitle: "Create, rename, recolor, reorder, or remove library categories",
            category: .storageAndTransfers,
            route: .categories,
            systemImage: "tag",
            keywords: ["tags", "groups", "labels", "organize", "playing", "completed", "backlog", "favorites", "colors", "rename", "custom", "library"]
        ),
        SettingsSearchItem(
            id: "storage-manager",
            title: "Storage Manager",
            subtitle: "Inspect usage and clear caches, backups, or exports",
            category: .storageAndTransfers,
            route: .storageManager,
            systemImage: "internaldrive",
            keywords: ["disk", "space", "gb", "mb", "clear", "cache", "delete", "cleanup", "exports", "backups", "screenshots", "thumbnail", "thumbnails"]
        ),
        SettingsSearchItem(
            id: "refresh-artwork",
            title: "Refresh All Game Artwork",
            subtitle: "Re-detect splash and main menu covers for local and SMB games",
            category: .storageAndTransfers,
            route: .storageManager,
            systemImage: "photo.on.rectangle.angled",
            keywords: ["cover", "splash", "logo", "icon", "thumbnail", "poster", "artwork", "rescan", "redetect", "missing", "initials", "smb", "refresh"]
        ),
        SettingsSearchItem(
            id: "refresh-metadata",
            title: "Refresh Game Metadata",
            subtitle: "Re-detect game titles, versions, engines, and save keys from .rpy/.rpyc",
            category: .storageAndTransfers,
            route: .storageManager,
            systemImage: "arrow.triangle.2.circlepath",
            keywords: ["title", "name", "version", "engine", "metadata", "options", "rpyc", "rpy", "save", "rename", "rescan", "refresh"]
        ),
        SettingsSearchItem(
            id: "smb-shares",
            title: "SMB Network Shares",
            subtitle: "Manage saved SMB servers and favorite folders",
            category: .storageAndTransfers,
            route: .smbShares,
            systemImage: "externaldrive.connected.to.line.below",
            keywords: ["nas", "lan", "pc", "windows", "mac", "server", "share", "stream", "remote", "wifi", "host", "ip"]
        ),
        SettingsSearchItem(
            id: "scan-import",
            title: "Scan Import Folder",
            subtitle: "Import archives and folders dropped into Documents",
            category: .storageAndTransfers,
            route: .scanImport,
            systemImage: "tray.and.arrow.down",
            keywords: ["files app", "dropzone", "inbox", "documents", "import", "zip", "apk", "ipa", "7z", "rar"]
        ),

        // Diagnostics & About
        SettingsSearchItem(
            id: "share-diagnostics",
            title: "Share Diagnostics for AI",
            subtitle: "Export privacy-scrubbed logs and settings",
            category: .diagnosticsAndAbout,
            route: .shareDiagnostics,
            systemImage: "questionmark.bubble",
            keywords: ["logs", "traceback", "help", "ai", "bug", "report", "crash", "troubleshoot", "support"]
        ),
        SettingsSearchItem(
            id: "reset-settings",
            title: "Reset Settings to Defaults",
            subtitle: "Restore default global preferences",
            category: .diagnosticsAndAbout,
            route: .aboutLicenses,
            systemImage: "arrow.counterclockwise",
            keywords: ["factory", "restore", "reset", "default", "undo"]
        ),
        SettingsSearchItem(
            id: "licenses-about",
            title: "Licenses & About",
            subtitle: "App version, GPLv3 notice, and third-party libraries",
            category: .diagnosticsAndAbout,
            route: .aboutLicenses,
            systemImage: "info.circle",
            keywords: ["gpl", "open source", "version", "libsmb2", "zstd", "vlc", "mobilevlckit", "metalangle", "joiplay", "credits"]
        ),
    ]

    public static func search(_ query: String) -> [SettingsSearchItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return allItems }

        let queryLower = trimmed.lowercased()
        let queryTokens = tokenizeQuery(trimmed)

        var scored: [(index: Int, score: Int, item: SettingsSearchItem)] = []
        for (idx, item) in allItems.enumerated() {
            if let s = score(item: item, queryLower: queryLower, queryTokens: queryTokens) {
                scored.append((index: idx, score: s, item: item))
            }
        }
        scored.sort {
            if $0.score != $1.score {
                return $0.score > $1.score
            }
            return $0.index < $1.index
        }
        return scored.map(\.item)
    }

    private static func tokenizeQuery(_ text: String) -> [String] {
        let parts = text
            .lowercased()
            .split { $0.isWhitespace || $0 == "," || $0 == ";" }
            .map(String.init)
            .filter { !$0.isEmpty }
        if !parts.isEmpty {
            return parts
        }
        return GalleryAssetSearch.tokenize(text)
    }

    private static func score(item: SettingsSearchItem, queryLower: String, queryTokens: [String]) -> Int? {
        let titleLower = item.title.lowercased()
        let subtitleLower = item.subtitle.lowercased()
        let categoryLower = item.category.rawValue.lowercased()
        let keywordsLower = item.keywords.map { $0.lowercased() }

        let titleTokens = GalleryAssetSearch.tokenize(item.title)
        let subtitleTokens = GalleryAssetSearch.tokenize(item.subtitle)
        let keywordTokens = keywordsLower.flatMap { GalleryAssetSearch.tokenize($0) }

        // Special-case exact/substring phrase match for queries like "shift+o" or "cut off"
        let hasPhraseInTitle = titleLower.contains(queryLower)
        let hasPhraseInSubtitle = subtitleLower.contains(queryLower)
        let hasPhraseInKeywords = keywordsLower.contains { $0.contains(queryLower) }

        var total = 0
        for qt in queryTokens {
            let normQT = qt.trimmingCharacters(in: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "+._")))
            let tokenCheck = normQT.isEmpty ? qt : normQT

            if titleTokens.contains(tokenCheck) {
                total += 50
            } else if titleTokens.contains(where: { $0.hasPrefix(tokenCheck) }) {
                total += 38
            } else if titleLower.contains(tokenCheck) {
                total += 32
            } else if subtitleTokens.contains(tokenCheck) {
                total += 26
            } else if subtitleTokens.contains(where: { $0.hasPrefix(tokenCheck) }) {
                total += 20
            } else if keywordsLower.contains(tokenCheck) || keywordTokens.contains(tokenCheck) {
                total += 24
            } else if keywordsLower.contains(where: { $0.hasPrefix(tokenCheck) || $0.contains(tokenCheck) }) {
                total += 16
            } else if subtitleLower.contains(tokenCheck) {
                total += 12
            } else if categoryLower.contains(tokenCheck) {
                total += 8
            } else {
                return nil
            }
        }

        if titleLower == queryLower {
            total += 120
        } else if titleLower.hasPrefix(queryLower) {
            total += 70
        } else if hasPhraseInTitle {
            total += 45
        } else if hasPhraseInKeywords {
            total += 30
        } else if hasPhraseInSubtitle {
            total += 18
        }

        return total
    }
}
