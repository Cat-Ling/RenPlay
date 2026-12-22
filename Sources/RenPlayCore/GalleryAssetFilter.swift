// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum GalleryAssetClass: String, Sendable, Equatable {
    case artwork
    case uiElement
}

/// Classifies Ren'Py game image assets to separate story artwork (CGs,
/// backgrounds, sprites, screenshots) from interface chrome (buttons, bars,
/// scrollbars, cursors, icons, logos, and extreme-aspect UI strips).
public enum GalleryAssetClassifier {
    private static let uiDirectorySegments: Set<String> = [
        "gui", "ui", "hud", "interface", "icons", "icon",
        "cursor", "cursors", "scrollbar", "scrollbars",
        "slider", "sliders", "bar", "bars", "button", "buttons",
        "textbox", "namebox", "phone", "overlay", "overlays",
        "menus", "menu", "splash", "presplash", "logo", "logos",
        "fonts", "font", "frame", "frames", "notify", "confirm",
        "quick_menu", "tooltip", "tooltips", "badge", "badges",
        "emoji", "emojis", "window", "nvl",
    ]

    private static let uiExactStems: Set<String> = [
        "window_icon", "presplash", "textbox", "namebox", "nvl",
        "scrollbar", "slider", "cursor", "favicon", "app_icon",
        "logo", "icon", "frame", "confirm", "notify", "skip",
        "quick_menu", "ctc", "click_to_continue", "divider",
        "arrow", "arrows", "checkmark", "checkbox", "radio",
    ]

    private static let uiStemPrefixes: [String] = [
        "btn_", "btn-", "button_", "button-",
        "icon_", "icon-", "logo_", "logo-",
        "ui_", "ui-", "gui_", "gui-", "hud_", "hud-",
        "bar_", "bar-", "slider_", "slider-", "scrollbar_", "scrollbar-",
        "check_", "radio_", "choice_", "quick_", "cursor_",
        "textbox_", "namebox_", "frame_", "slot_", "notify_",
    ]

    private static let uiStemSuffixes: [String] = [
        "_idle", "_hover", "_insensitive", "_selected",
        "_selected_idle", "_selected_hover", "_selected_insensitive",
        "_ground", "_thumb", "_bar", "_scrollbar", "_slider",
        "_foreground", "_icon", "-icon", "_logo", "-logo",
        "_btn", "-btn", "_button", "-button", "_cursor",
    ]

    /// Returns `true` when the relative path looks like Ren'Py UI chrome,
    /// an icon, a logo, or a control texture rather than story artwork.
    public static func isLikelyUIPath(_ relativePath: String) -> Bool {
        let normalized = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()

        guard !normalized.isEmpty else { return false }

        let segments = normalized.split(separator: "/").map(String.init)
        guard let filename = segments.last else { return false }

        // User-captured in-game screenshots are always artwork.
        if segments.first == "screenshots" {
            return false
        }

        // Check every directory segment before the filename.
        if segments.count > 1 {
            for dir in segments.dropLast() {
                if uiDirectorySegments.contains(dir) {
                    return true
                }
            }
        }

        let stem: String
        if let dot = filename.lastIndex(of: ".") {
            stem = String(filename[..<dot])
        } else {
            stem = filename
        }

        // Strip Ren'Py oversampling suffix like "@2" or "@3".
        let cleanStem: String
        if let at = stem.lastIndex(of: "@"), stem.index(after: at) < stem.endIndex,
           stem[stem.index(after: at)...].allSatisfy(\.isNumber) {
            cleanStem = String(stem[..<at])
        } else {
            cleanStem = stem
        }

        if uiExactStems.contains(cleanStem) {
            return true
        }
        if uiStemPrefixes.contains(where: { cleanStem.hasPrefix($0) }) {
            return true
        }
        if uiStemSuffixes.contains(where: { cleanStem.hasSuffix($0) }) {
            return true
        }

        return false
    }

    /// Returns `true` for tiny icons/glyphs or extreme-aspect strips/bars
    /// (e.g. 1920x32 horizontal bars, 16x600 scrollbars, 64x64 icons) while
    /// preserving standard CGs, 21:9 ultrawides, and tall character sprites.
    public static func isExtremeAspectOrTiny(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else { return true }
        let longSide = max(width, height)
        let shortSide = min(width, height)

        // Tiny icons / bullets / cursors / thin divider lines.
        if longSide < 160 || shortSide < 64 {
            return true
        }

        // Standard 16:9 is 1.78, 21:9 is 2.33, tall character sprites up to ~3.0.
        // Anything beyond 3.2:1 is almost always a banner, bar, or UI strip.
        let ratio = Double(longSide) / Double(shortSide)
        return ratio > 3.2
    }

    public static func classify(
        relativePath: String,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil
    ) -> GalleryAssetClass {
        if isLikelyUIPath(relativePath) {
            return .uiElement
        }
        if let w = pixelWidth, let h = pixelHeight, isExtremeAspectOrTiny(width: w, height: h) {
            return .uiElement
        }
        return .artwork
    }
}

public struct GallerySearchEntry: Sendable, Equatable {
    public let normalizedPath: String
    public let filename: String
    public let stem: String
    public let filenameTokens: [String]
    public let folderTokens: [String]
    public let allTokenCount: Int

    public init(relativePath: String) {
        let rawNormalizedPath = relativePath.replacingOccurrences(of: "\\", with: "/")
        let rawParts = rawNormalizedPath.split(separator: "/").map(String.init)
        let rawFilename = rawParts.last ?? rawNormalizedPath
        let rawStem: String
        if let dot = rawFilename.lastIndex(of: ".") {
            rawStem = String(rawFilename[..<dot])
        } else {
            rawStem = rawFilename
        }

        self.normalizedPath = rawNormalizedPath.lowercased()
        self.filename = rawFilename.lowercased()
        self.stem = rawStem.lowercased()
        let fnTokens = GalleryAssetSearch.tokenize(rawStem)
        let dirTokens = rawParts.dropLast().flatMap { GalleryAssetSearch.tokenize($0) }
        self.filenameTokens = fnTokens
        self.folderTokens = dirTokens
        self.allTokenCount = fnTokens.count + dirTokens.count
    }
}

/// Smart multi-token search across filename, stem, subfolders, and top-level
/// folder category. Splits on separators and camelCase boundaries so queries
/// like `"beach alice"`, `"cg sunset"`, or `"chapter2 park"` match accurately
/// regardless of word order.
public enum GalleryAssetSearch {
    /// Splits text into lowercase searchable tokens across path separators,
    /// punctuation, whitespace, and camelCase transitions.
    public static func tokenize(_ text: String) -> [String] {
        var rawTokens: [String] = []
        var current = ""
        let scalars = Array(text.unicodeScalars)

        for i in scalars.indices {
            let s = scalars[i]
            let isAlnum = CharacterSet.alphanumerics.contains(s)
            if !isAlnum {
                if !current.isEmpty {
                    rawTokens.append(current.lowercased())
                    current = ""
                }
                continue
            }

            if !current.isEmpty,
               CharacterSet.uppercaseLetters.contains(s),
               let prev = scalars[safe: i - 1] {
                let prevIsLowerOrDigit = CharacterSet.lowercaseLetters.contains(prev) || CharacterSet.decimalDigits.contains(prev)
                let nextIsLower = scalars[safe: i + 1].map { CharacterSet.lowercaseLetters.contains($0) } ?? false
                if prevIsLowerOrDigit || (CharacterSet.uppercaseLetters.contains(prev) && nextIsLower) {
                    rawTokens.append(current.lowercased())
                    current = ""
                }
            }
            current.unicodeScalars.append(s)
        }

        if !current.isEmpty {
            rawTokens.append(current.lowercased())
        }
        return rawTokens
    }

    /// Returns a relevance score (> 0 when matched, `nil` when not matched) using a pre-tokenized entry.
    public static func score(
        queryLower: String,
        queryTokens: [String],
        entry: GallerySearchEntry
    ) -> Int? {
        guard !queryLower.isEmpty else { return 0 }
        if queryTokens.isEmpty {
            return entry.normalizedPath.contains(queryLower) ? 10 : nil
        }

        var totalScore = 0
        for qt in queryTokens {
            if entry.filenameTokens.contains(qt) {
                totalScore += 40
            } else if entry.filenameTokens.contains(where: { $0.hasPrefix(qt) }) {
                totalScore += 28
            } else if entry.folderTokens.contains(qt) {
                totalScore += 24
            } else if entry.folderTokens.contains(where: { $0.hasPrefix(qt) }) {
                totalScore += 16
            } else if entry.stem.contains(qt) {
                totalScore += 14
            } else if entry.normalizedPath.contains(qt) {
                totalScore += 8
            } else {
                return nil
            }
        }

        if entry.stem == queryLower || entry.filename == queryLower {
            totalScore += 120
        } else if entry.stem.hasPrefix(queryLower) {
            totalScore += 60
        } else if entry.normalizedPath.contains(queryLower) {
            totalScore += 25
        }

        let compactnessBonus = max(0, 10 - entry.allTokenCount)
        return totalScore + compactnessBonus
    }

    /// Returns a relevance score (> 0 when matched, `nil` when not matched).
    /// Higher scores indicate stronger matches (exact filename/stem match,
    /// prefix match, filename token hits, folder/subfolder token hits).
    public static func score(query: String, relativePath: String) -> Int? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        let entry = GallerySearchEntry(relativePath: relativePath)
        return score(queryLower: trimmed.lowercased(), queryTokens: tokenize(trimmed), entry: entry)
    }

    public static func filterAndRank<T>(
        items: [T],
        query: String,
        entry: (T) -> GallerySearchEntry
    ) -> [T] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }
        let queryLower = trimmed.lowercased()
        let queryTokens = tokenize(trimmed)

        var scored: [(index: Int, score: Int, item: T)] = []
        scored.reserveCapacity(min(items.count, 512))
        for (idx, item) in items.enumerated() {
            if let s = score(queryLower: queryLower, queryTokens: queryTokens, entry: entry(item)) {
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

    public static func filterAndRank<T>(
        items: [T],
        query: String,
        relativePath: (T) -> String
    ) -> [T] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }
        return filterAndRank(items: items, query: trimmed) { item in
            GallerySearchEntry(relativePath: relativePath(item))
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        guard index >= 0 && index < count else { return nil }
        return self[index]
    }
}
