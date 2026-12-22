// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum ImageFormat: String, Sendable, Equatable {
    case png
    case jpeg
    case webp
    case gif
}

public struct ImageHeaderInfo: Sendable, Equatable {
    public let format: ImageFormat
    public let width: Int
    public let height: Int

    public init(format: ImageFormat, width: Int, height: Int) {
        self.format = format
        self.width = width
        self.height = height
    }
}

public enum ArtworkError: Error, LocalizedError, Sendable {
    case invalidImage

    public var errorDescription: String? {
        switch self {
        case .invalidImage:
            return "Selected file is not a valid PNG, JPEG, WebP, or GIF image."
        }
    }
}

public struct ScriptCoverCandidates: Sendable, Equatable {
    public let primaryPaths: [String]
    public let iconPaths: [String]
    public let imageTags: [String]

    public init(primaryPaths: [String], iconPaths: [String], imageTags: [String]) {
        self.primaryPaths = primaryPaths
        self.iconPaths = iconPaths
        self.imageTags = imageTags
    }
}

/// Validates image headers and pixel content (pure Swift, Linux-compatible) so
/// blank transparent overlays, solid placeholder frames, or corrupt files are
/// never selected as game covers, heroes, logos, or splashes.
public enum ArtworkInspector {
    public struct CandidateGroup: Sendable {
        public let paths: [String]
        public let allowIconSize: Bool
        public let isGameRootRelative: Bool

        public init(paths: [String], allowIconSize: Bool, isGameRootRelative: Bool = false) {
            self.paths = paths
            self.allowIconSize = allowIconSize
            self.isGameRootRelative = isGameRootRelative
        }
    }

    private static let imageExts = ["png", "jpg", "jpeg", "webp"]
    private static let imageExtSet: Set<String> = Set(imageExts)
    private static let videoExtSet: Set<String> = ["webm", "ogv", "mp4", "mkv", "avi", "mov"]
    private static let maxCompressedPNGBytes = 16 * 1024 * 1024
    private static let maxDecompressedPNGBytes = 64 * 1024 * 1024
    private static let maxDimension = 32_768
    private static let maxScriptFiles = 64
    private static let maxSingleScriptBytes = 512 * 1024
    private static let maxTotalScriptBytes = 2 * 1024 * 1024

    private static let primaryStems = [
        "gui/main_menu",
        "gui/overlay/main_menu",
        "gui/main_menu_background",
        "presplash",
        "gui/game_menu",
        "gui/overlay/game_menu",
        "images/cover",
        "images/title",
        "images/splash",
        "images/logo",
        "gui/title",
        "gui/logo",
        "images/bg",
    ]

    private static let rootSplashStems = [
        "presplash",
        "android-presplash",
        "ios-presplash",
    ]

    /// Non-icon cover and splash candidates in priority order.
    public static let primaryCoverCandidateGroups: [CandidateGroup] = [
        CandidateGroup(
            paths: primaryStems.flatMap { stem in imageExts.map { "\(stem).\($0)" } },
            allowIconSize: false,
            isGameRootRelative: false
        ),
        CandidateGroup(
            paths: rootSplashStems.flatMap { stem in imageExts.map { "\(stem).\($0)" } },
            allowIconSize: false,
            isGameRootRelative: true
        ),
    ]

    /// Standard window/app icon fallback paths (`allowIconSize: true`).
    public static let iconCoverCandidatePaths: [String] =
        imageExts.map { "gui/window_icon.\($0)" }
        + ["android-icon_foreground.png", "android-icon.png"]

    /// Ordered cover/splash/logo/icon candidates shared by `LibraryStore` and `SMBClient`.
    public static let coverCandidateGroups: [CandidateGroup] =
        primaryCoverCandidateGroups
        + [
            CandidateGroup(
                paths: iconCoverCandidatePaths,
                allowIconSize: true,
                isGameRootRelative: false
            ),
        ]

    // MARK: - Ren'Py Script Cover Discovery

    private static let priorityScriptStems: [String] = [
        "gui",
        "screens",
        "options",
        "script",
        "splash",
        "splashscreen",
        "title",
        "images",
        "definitions",
        "init",
    ]

    private static let trivialSceneTags: Set<String> = [
        "black", "white", "gray", "grey", "none", "solid",
    ]

    private static let sceneClauseKeywords: Set<String> = [
        "with", "at", "as", "behind", "onlayer", "zorder", "expression",
    ]

    private static let uiControlPathTokens: [String] = [
        "button", "_idle", "_hover", "_selected", "cursor",
        "scrollbar", "slider", "textbox", "namebox", "frame",
        "notify", "confirm", "check", "radio", "thumb",
    ]

    private static let fallbackExclusionTokens: [String] = [
        "_idle", "_hover", "_selected", "button", "bar", "slider",
        "scrollbar", "cursor", "textbox", "namebox", "frame",
        "notify", "confirm", "icon", "check", "radio", "thumb",
    ]

    public static func discoverScriptCoverCandidates(
        inGameDir gameDir: URL,
        archives: [RPAArchive] = []
    ) -> ScriptCoverCandidates {
        struct ScriptSource {
            let path: String
            let stemKey: String
            let isCompiled: Bool
            let sortKey: (priority: Int, isCompiled: Bool, isArchive: Bool, lower: String)
            let load: () -> Data?
        }

        let fm = FileManager.default
        var sourcesByStem: [String: ScriptSource] = [:]

        func scriptStemKey(for relPath: String) -> String {
            let lower = relPath.lowercased()
            if lower.hasSuffix(".rpyc") {
                return String(lower.dropLast(5))
            }
            if lower.hasSuffix(".rpy") {
                return String(lower.dropLast(4))
            }
            return lower
        }

        func scriptPriority(for relPath: String) -> Int {
            let fileName = URL(fileURLWithPath: relPath).deletingPathExtension().lastPathComponent.lowercased()
            if let idx = priorityScriptStems.firstIndex(of: fileName) {
                return idx
            }
            return priorityScriptStems.count
        }

        func consider(_ candidate: ScriptSource) {
            if let existing = sourcesByStem[candidate.stemKey] {
                // Prefer .rpy over .rpyc, and loose over archive at equal source/compiled tier.
                if candidate.sortKey.isCompiled == existing.sortKey.isCompiled &&
                    candidate.sortKey.isArchive == existing.sortKey.isArchive {
                    return
                }
                if candidate.sortKey.isCompiled && !existing.sortKey.isCompiled {
                    return
                }
                if candidate.sortKey.isCompiled == existing.sortKey.isCompiled &&
                    candidate.sortKey.isArchive && !existing.sortKey.isArchive {
                    return
                }
            }
            sourcesByStem[candidate.stemKey] = candidate
        }

        let rootPrefix = gameDir.standardizedFileURL.path.hasSuffix("/")
            ? gameDir.standardizedFileURL.path
            : gameDir.standardizedFileURL.path + "/"

        if let enumerator = fm.enumerator(
            at: gameDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            while let url = enumerator.nextObject() as? URL {
                let ext = url.pathExtension.lowercased()
                guard ext == "rpy" || ext == "rpyc" else { continue }
                let fileName = url.lastPathComponent.lowercased()
                if fileName == "99renplay_overrides.rpy" || fileName == "99renplay_overrides.rpyc" { continue }
                let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard vals?.isRegularFile == true,
                      let size = vals?.fileSize,
                      size > 0,
                      size <= maxSingleScriptBytes else { continue }
                let stdPath = url.standardizedFileURL.path
                let rel = stdPath.hasPrefix(rootPrefix) ? String(stdPath.dropFirst(rootPrefix.count)) : url.lastPathComponent
                let norm = normalizeScriptPath(rel)
                guard !norm.isEmpty else { continue }
                let lower = norm.lowercased()
                let isCompiled = ext == "rpyc"
                consider(ScriptSource(
                    path: norm,
                    stemKey: scriptStemKey(for: norm),
                    isCompiled: isCompiled,
                    sortKey: (scriptPriority(for: norm), isCompiled, false, lower),
                    load: { try? Data(contentsOf: url, options: .mappedIfSafe) }
                ))
            }
        }

        let sortedArchives = archives.sorted {
            $0.fileURL.lastPathComponent.localizedStandardCompare($1.fileURL.lastPathComponent) == .orderedDescending
        }
        for archive in sortedArchives {
            for entry in archive.listEntries() {
                let norm = normalizeScriptPath(entry)
                let lower = norm.lowercased()
                let isRpy = lower.hasSuffix(".rpy")
                let isRpyc = lower.hasSuffix(".rpyc")
                guard isRpy || isRpyc else { continue }
                let fileName = URL(fileURLWithPath: norm).lastPathComponent.lowercased()
                if fileName == "99renplay_overrides.rpy" || fileName == "99renplay_overrides.rpyc" { continue }
                if let segs = archive.entries[entry] {
                    let totalLen = segs.reduce(UInt64(0)) { acc, seg in
                        let (sum, ovf) = acc.addingReportingOverflow(seg.length)
                        return ovf ? UInt64.max : sum
                    }
                    guard totalLen > 0, totalLen <= UInt64(maxSingleScriptBytes) else { continue }
                }
                consider(ScriptSource(
                    path: norm,
                    stemKey: scriptStemKey(for: norm),
                    isCompiled: isRpyc,
                    sortKey: (scriptPriority(for: norm), isRpyc, true, lower),
                    load: { try? archive.readEntry(entry) }
                ))
            }
        }

        var sources = Array(sourcesByStem.values)
        sources.sort { lhs, rhs in
            if lhs.sortKey.priority != rhs.sortKey.priority {
                return lhs.sortKey.priority < rhs.sortKey.priority
            }
            if lhs.sortKey.isCompiled != rhs.sortKey.isCompiled {
                return !lhs.sortKey.isCompiled
            }
            if lhs.sortKey.isArchive != rhs.sortKey.isArchive {
                return !lhs.sortKey.isArchive
            }
            return lhs.sortKey.lower < rhs.sortKey.lower
        }

        var loaded: [(path: String, text: String)] = []
        var totalBytes = 0
        for source in sources {
            guard loaded.count < maxScriptFiles, totalBytes < maxTotalScriptBytes else { break }
            guard let data = source.load(),
                  data.count <= maxSingleScriptBytes else { continue }
            let text: String
            if source.isCompiled {
                guard let synthetic = RpycInspector.extractSyntheticScript(from: data) else { continue }
                text = synthetic
            } else {
                text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            }
            let textBytes = text.utf8.count
            guard textBytes > 0, totalBytes + textBytes <= maxTotalScriptBytes else { continue }
            totalBytes += textBytes
            loaded.append((source.path, text))
            loaded.append((source.path, text))
        }

        return extractScriptCoverCandidates(from: loaded)
    }

    public static func extractScriptCoverCandidates(
        from scripts: [(path: String, text: String)]
    ) -> ScriptCoverCandidates {
        var imageTagMap: [String: ScriptRef] = [:]
        var mainMenuBgRefs: [ScriptRef] = []
        var mmRootRefs: [ScriptRef] = []
        var mainMenuScreenRefs: [ScriptRef] = []
        var mainMenuScreenOverlayRefs: [ScriptRef] = []
        var splashRefs: [ScriptRef] = []
        var gameMenuBgRefs: [ScriptRef] = []
        var iconRefs: [String] = []

        func appendMenuScreenRef(_ ref: ScriptRef) {
            if case .path(let p) = ref, p.lowercased().contains("overlay/") {
                mainMenuScreenOverlayRefs.append(ref)
            } else {
                mainMenuScreenRefs.append(ref)
            }
        }

        for script in scripts {
            let lines = script.text.components(separatedBy: .newlines)
            var currentBlock: String?
            var blockIndent = 0
            var atlImageTag: String?
            var atlImageIndent = 0
            var atlImageFound = false

            for rawLine in lines {
                let stripped = stripPythonComment(rawLine)
                let trimmed = stripped.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }

                let indent = leadingIndentWidth(stripped)

                // Handle open ATL image block.
                if let tag = atlImageTag {
                    if indent <= atlImageIndent {
                        atlImageTag = nil
                        atlImageFound = false
                    } else if !atlImageFound {
                        if let imgPath = extractFirstStillImagePath(from: trimmed, skipUIControls: false) {
                            imageTagMap[tag] = .path(imgPath)
                            atlImageFound = true
                        }
                        continue
                    } else {
                        continue
                    }
                }

                // Exit indented screen/label block when indentation returns.
                if currentBlock != nil && indent <= blockIndent {
                    currentBlock = nil
                }

                // 1. Single-line or ATL image declarations: `image <tag> = <expr>` / `image <tag>:`
                if let imageDecl = parseImageDeclaration(trimmed) {
                    if imageDecl.isBlock {
                        atlImageTag = imageDecl.tag
                        atlImageIndent = indent
                        atlImageFound = false
                    } else if let expr = imageDecl.expression {
                        if let imgPath = extractFirstStillImagePath(from: expr, skipUIControls: false) {
                            imageTagMap[imageDecl.tag] = .path(imgPath)
                        } else if let quoted = extractFirstQuotedString(from: expr) {
                            let clean = normalizeImageTag(quoted)
                            if !clean.isEmpty && !isNonStillLiteral(quoted) && !isLikelyPathString(quoted) {
                                imageTagMap[imageDecl.tag] = .tag(clean)
                            }
                        }
                    }
                    continue
                }

                // 2. Direct assignments (optional `define [priority]` / `default` prefix).
                if let assign = parseDirectAssignment(trimmed) {
                    let refs = parseExpressionRefs(assign.expression, skipUIControls: false)
                    switch assign.target {
                    case "gui.main_menu_background":
                        mainMenuBgRefs.append(contentsOf: refs)
                    case "style.mm_root.background":
                        mmRootRefs.append(contentsOf: refs)
                    case "gui.game_menu_background", "style.gm_root.background":
                        gameMenuBgRefs.append(contentsOf: refs)
                    case "config.window_icon":
                        for ref in refs {
                            if case .path(let p) = ref {
                                iconRefs.append(p)
                            }
                        }
                    default:
                        break
                    }
                    continue
                }

                // 3. Detect `screen main_menu`, `label splashscreen`, `label before_main_menu`.
                if let newBlock = parseBlockHeader(trimmed) {
                    currentBlock = newBlock
                    blockIndent = indent
                    continue
                }

                // 4. Parse statements inside active blocks.
                guard let block = currentBlock else { continue }
                if block == "screen:main_menu" {
                    if let expr = parsePrefixExpression(trimmed, keyword: "add")
                        ?? parsePrefixExpression(trimmed, keyword: "background") {
                        let refs = parseExpressionRefs(expr, skipUIControls: true)
                        for ref in refs {
                            appendMenuScreenRef(ref)
                        }
                    }
                } else if block == "label:splash" {
                    if let rest = parsePrefixExpression(trimmed, keyword: "scene")
                        ?? parsePrefixExpression(trimmed, keyword: "show") {
                        splashRefs.append(contentsOf: parseSceneOrShowRefs(rest))
                    }
                }
            }
        }

        // Resolve collected references in strict priority order.
        let orderedRefs = mainMenuBgRefs
            + mmRootRefs
            + mainMenuScreenRefs
            + splashRefs
            + gameMenuBgRefs
            + mainMenuScreenOverlayRefs

        var primaryPaths: [String] = []
        var seenPrimary = Set<String>()
        var imageTags: [String] = []
        var seenTags = Set<String>()

        func addPrimaryPath(_ path: String) {
            let norm = normalizeScriptPath(path)
            guard !norm.isEmpty, isStillImagePath(norm) else { return }
            if seenPrimary.insert(norm.lowercased()).inserted {
                primaryPaths.append(norm)
            }
        }

        func addTag(_ rawTag: String) {
            let tag = normalizeImageTag(rawTag)
            guard !tag.isEmpty, !trivialSceneTags.contains(tag) else { return }
            if seenTags.insert(tag).inserted {
                imageTags.append(tag)
            }
            let slashTag = tag.replacingOccurrences(of: " ", with: "/")
            let underscoreTag = tag.replacingOccurrences(of: " ", with: "_")
            var stems = ["images/\(tag)"]
            if slashTag != tag { stems.append("images/\(slashTag)") }
            if underscoreTag != tag { stems.append("images/\(underscoreTag)") }
            for stem in stems {
                for ext in imageExts {
                    addPrimaryPath("\(stem).\(ext)")
                }
            }
        }

        func resolveTag(_ startTag: String) {
            var current = normalizeImageTag(startTag)
            for _ in 0..<3 {
                guard let mapped = imageTagMap[current] else { break }
                switch mapped {
                case .path(let p):
                    addPrimaryPath(p)
                    return
                case .tag(let next):
                    let normNext = normalizeImageTag(next)
                    if normNext == current || normNext.isEmpty { return }
                    current = normNext
                }
            }
        }

        for ref in orderedRefs {
            switch ref {
            case .path(let p):
                addPrimaryPath(p)
            case .tag(let rawTag):
                let tag = normalizeImageTag(rawTag)
                guard !tag.isEmpty, !trivialSceneTags.contains(tag) else { continue }
                resolveTag(tag)
                addTag(tag)
            }
        }

        var iconPaths: [String] = []
        var seenIcons = Set<String>()
        for raw in iconRefs {
            let norm = normalizeScriptPath(raw)
            guard !norm.isEmpty, isStillImagePath(norm) else { continue }
            if seenIcons.insert(norm.lowercased()).inserted {
                iconPaths.append(norm)
            }
        }

        return ScriptCoverCandidates(
            primaryPaths: primaryPaths,
            iconPaths: iconPaths,
            imageTags: imageTags
        )
    }

    /// Matches Ren'Py auto-defined images under `images/` against lowercased image tags.
    public static func autoImageMatches(forTags tags: [String], availablePaths: [String]) -> [String] {
        let normalizedTags = tags.map { normalizeImageTag($0) }.filter { !$0.isEmpty }
        guard !normalizedTags.isEmpty else { return [] }

        var byTag: [String: [String]] = [:]
        for path in availablePaths {
            let norm = normalizeScriptPath(path)
            let lower = norm.lowercased()
            guard lower.hasPrefix("images/"), isStillImagePath(lower) else { continue }
            let afterImages = String(lower.dropFirst("images/".count))
            let parts = afterImages.split(separator: "/").map(String.init)
            guard let filename = parts.last, let dot = filename.lastIndex(of: ".") else { continue }
            let stem = String(filename[..<dot]).trimmingCharacters(in: .whitespaces)
            let stemSpaced = normalizeImageTag(stem.replacingOccurrences(of: "_", with: " "))
            let stemRaw = normalizeImageTag(stem)

            if !stemRaw.isEmpty { byTag[stemRaw, default: []].append(norm) }
            if !stemSpaced.isEmpty && stemSpaced != stemRaw {
                byTag[stemSpaced, default: []].append(norm)
            }
            if parts.count > 1 {
                let dirJoined = parts.dropLast().joined(separator: " ")
                let combinedRaw = normalizeImageTag("\(dirJoined) \(stem)")
                let combinedSpaced = normalizeImageTag("\(dirJoined) \(stem.replacingOccurrences(of: "_", with: " "))")
                if !combinedRaw.isEmpty { byTag[combinedRaw, default: []].append(norm) }
                if !combinedSpaced.isEmpty && combinedSpaced != combinedRaw {
                    byTag[combinedSpaced, default: []].append(norm)
                }
            }
        }

        var results: [String] = []
        var seen = Set<String>()
        for tag in normalizedTags {
            for match in byTag[tag] ?? [] {
                if seen.insert(match.lowercased()).inserted {
                    results.append(match)
                }
            }
        }
        return results
    }

    /// Scores a relative image path for fallback cover selection, returning `nil`
    /// when the path lacks cover keywords or looks like UI control chrome.
    public static func coverFallbackScore(for relativePath: String) -> Int? {
        let norm = normalizeScriptPath(relativePath)
        let lower = norm.lowercased()
        guard isStillImagePath(lower) else { return nil }
        for token in fallbackExclusionTokens {
            if lower.contains(token) {
                return nil
            }
        }

        if lower.contains("main_menu") { return 100 }
        if lower.contains("titlescreen") || lower.contains("title_screen") { return 95 }
        if lower.contains("presplash") || lower.contains("splashscreen") { return 90 }
        if lower.contains("splash") { return 85 }
        if lower.contains("cover") || lower.contains("keyart") || lower.contains("key_art") || lower.contains("poster") {
            return 80
        }
        if lower.contains("title") { return 70 }
        return nil
    }

    // MARK: - Script Parsing Helpers

    private static func stripPythonComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var out = ""
        out.reserveCapacity(line.count)

        for ch in line {
            if escaped {
                out.append(ch)
                escaped = false
                continue
            }
            if (inSingle || inDouble) && ch == "\\" {
                out.append(ch)
                escaped = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                out.append(ch)
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
                out.append(ch)
            } else if ch == "#" && !inSingle && !inDouble {
                break
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private static func leadingIndentWidth(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 4 }
            else { break }
        }
        return count
    }

    private static func normalizeScriptPath(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("./") { s = String(s.dropFirst(2)) }
        while s.hasPrefix("/") { s = String(s.dropFirst()) }
        if s.lowercased().hasPrefix("game/") {
            s = String(s.dropFirst(5))
        }
        return s
    }

    private static func normalizeImageTag(_ raw: String) -> String {
        raw.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func isStillImagePath(_ path: String) -> Bool {
        let lower = path.lowercased()
        guard let dot = lower.lastIndex(of: ".") else { return false }
        let ext = String(lower[lower.index(after: dot)...])
        return imageExtSet.contains(ext)
    }

    private static func isLikelyPathString(_ value: String) -> Bool {
        let lower = value.lowercased()
        if lower.contains("/") || lower.contains("\\") { return true }
        guard let dot = lower.lastIndex(of: ".") else { return false }
        let ext = String(lower[lower.index(after: dot)...])
        return imageExtSet.contains(ext) || videoExtSet.contains(ext)
    }

    private static func isNonStillLiteral(_ literal: String) -> Bool {
        let trimmed = literal.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.hasPrefix("#") { return true }
        let lower = trimmed.lowercased()
        if let dot = lower.lastIndex(of: ".") {
            let ext = String(lower[lower.index(after: dot)...])
            if videoExtSet.contains(ext) { return true }
        }
        return false
    }

    private static func hasUIControlToken(_ path: String) -> Bool {
        let lower = path.lowercased()
        return uiControlPathTokens.contains(where: { lower.contains($0) })
    }

    private static func extractQuotedStrings(from text: String) -> [String] {
        var results: [String] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\"" || ch == "'" {
                let quote = ch
                idx = text.index(after: idx)
                var value = ""
                var escaped = false
                while idx < text.endIndex {
                    let c = text[idx]
                    if escaped {
                        value.append(c)
                        escaped = false
                    } else if c == "\\" {
                        escaped = true
                    } else if c == quote {
                        idx = text.index(after: idx)
                        break
                    } else {
                        value.append(c)
                    }
                    idx = text.index(after: idx)
                }
                results.append(value)
            } else {
                idx = text.index(after: idx)
            }
        }
        return results
    }

    private static func extractFirstQuotedString(from text: String) -> String? {
        extractQuotedStrings(from: text).first
    }

    private static func extractFirstStillImagePath(from expr: String, skipUIControls: Bool) -> String? {
        let lowerExpr = expr.lowercased()
        if lowerExpr.contains("movie(") && !lowerExpr.contains(".png") && !lowerExpr.contains(".jpg") && !lowerExpr.contains(".jpeg") && !lowerExpr.contains(".webp") {
            return nil
        }
        if lowerExpr.trimmingCharacters(in: .whitespaces).hasPrefix("solid(") ||
            lowerExpr.trimmingCharacters(in: .whitespaces).hasPrefix("null(") {
            return nil
        }
        for literal in extractQuotedStrings(from: expr) {
            guard !isNonStillLiteral(literal) else { continue }
            let norm = normalizeScriptPath(literal)
            guard isStillImagePath(norm) else { continue }
            if skipUIControls && hasUIControlToken(norm) { continue }
            return norm
        }
        return nil
    }

    private static func parseImageDeclaration(_ trimmed: String) -> (tag: String, isBlock: Bool, expression: String?)? {
        guard trimmed.hasPrefix("image ") || trimmed.hasPrefix("image\t") else { return nil }
        let after = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard !after.isEmpty else { return nil }
        if after.hasSuffix(":") && !after.contains("=") {
            let rawTag = String(after.dropLast()).trimmingCharacters(in: .whitespaces)
            let tag = normalizeImageTag(rawTag)
            guard !tag.isEmpty else { return nil }
            return (tag, true, nil)
        }
        if let eq = after.firstIndex(of: "=") {
            let nextIdx = after.index(after: eq)
            if nextIdx < after.endIndex && after[nextIdx] == "=" { return nil }
            let rawTag = String(after[..<eq]).trimmingCharacters(in: .whitespaces)
            let expr = String(after[nextIdx...]).trimmingCharacters(in: .whitespaces)
            let tag = normalizeImageTag(rawTag)
            guard !tag.isEmpty, !expr.isEmpty else { return nil }
            return (tag, false, expr)
        }
        return nil
    }

    private static func parseDirectAssignment(_ trimmed: String) -> (target: String, expression: String)? {
        var rest = trimmed
        if rest.hasPrefix("define ") || rest.hasPrefix("define\t") {
            rest = String(rest.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            // Skip optional numeric priority: `define -1 gui.main_menu_background = ...`
            if let firstSpace = rest.firstIndex(where: { $0.isWhitespace }) {
                let token = String(rest[..<firstSpace])
                if Int(token) != nil {
                    rest = String(rest[firstSpace...]).trimmingCharacters(in: .whitespaces)
                }
            }
        } else if rest.hasPrefix("default ") || rest.hasPrefix("default\t") {
            rest = String(rest.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }

        let targets = [
            "gui.main_menu_background",
            "style.mm_root.background",
            "gui.game_menu_background",
            "style.gm_root.background",
            "config.window_icon",
        ]
        for target in targets where rest.hasPrefix(target) {
            let suffix = rest.dropFirst(target.count).trimmingCharacters(in: .whitespaces)
            guard suffix.hasPrefix("="), !suffix.hasPrefix("==") else { continue }
            let expr = String(suffix.dropFirst()).trimmingCharacters(in: .whitespaces)
            guard !expr.isEmpty else { return nil }
            return (target, expr)
        }
        return nil
    }

    private static func parseBlockHeader(_ trimmed: String) -> String? {
        if let match = trimmed.range(of: #"^screen\s+main_menu\s*(\([^)]*\))?\s*:"#, options: .regularExpression),
           match.lowerBound == trimmed.startIndex {
            return "screen:main_menu"
        }
        if let match = trimmed.range(of: #"^label\s+(splashscreen|before_main_menu)\s*(\([^)]*\))?\s*:"#, options: .regularExpression),
           match.lowerBound == trimmed.startIndex {
            return "label:splash"
        }
        return nil
    }

    private static func parsePrefixExpression(_ trimmed: String, keyword: String) -> String? {
        guard trimmed.hasPrefix(keyword) else { return nil }
        let after = trimmed.dropFirst(keyword.count)
        guard let first = after.first, first.isWhitespace else { return nil }
        let expr = after.trimmingCharacters(in: .whitespaces)
        return expr.isEmpty ? nil : expr
    }

    private enum ScriptRef {
        case path(String)
        case tag(String)
    }

    private static func parseExpressionRefs(_ expr: String, skipUIControls: Bool) -> [ScriptRef] {
        let trimmed = expr.trimmingCharacters(in: .whitespaces)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("solid(") || lower.hasPrefix("null(") { return [] }
        if lower.hasPrefix("movie(") && !lower.contains(".png") && !lower.contains(".jpg") && !lower.contains(".jpeg") && !lower.contains(".webp") {
            return []
        }
        if trimmed.hasPrefix("gui.") || trimmed.hasPrefix("config.") || trimmed.hasPrefix("style.") {
            return []
        }

        let literals = extractQuotedStrings(from: trimmed)
        guard !literals.isEmpty else { return [] }

        var refs: [ScriptRef] = []
        for lit in literals {
            guard !isNonStillLiteral(lit) else { continue }
            let norm = normalizeScriptPath(lit)
            if isStillImagePath(norm) {
                if !(skipUIControls && hasUIControlToken(norm)) {
                    refs.append(.path(norm))
                }
            } else if !isLikelyPathString(lit) {
                let tag = normalizeImageTag(lit)
                if !tag.isEmpty && !trivialSceneTags.contains(tag) && !(skipUIControls && hasUIControlToken(tag)) {
                    refs.append(.tag(tag))
                }
            }
        }
        return refs
    }

    private static func parseSceneOrShowRefs(_ rest: String) -> [ScriptRef] {
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return [] }

        // Handle `scene "images/splash.png"` or `scene expression "gui/splash.webp"`
        let literals = extractQuotedStrings(from: trimmed)
        if trimmed.hasPrefix("\"") || trimmed.hasPrefix("'") || trimmed.lowercased().hasPrefix("expression ") {
            if let first = literals.first {
                guard !isNonStillLiteral(first) else { return [] }
                let norm = normalizeScriptPath(first)
                if isStillImagePath(norm) {
                    return [.path(norm)]
                }
                if !isLikelyPathString(first) {
                    let tag = normalizeImageTag(first)
                    if !tag.isEmpty && !trivialSceneTags.contains(tag) {
                        return [.tag(tag)]
                    }
                }
            }
            return []
        }
        for lit in literals {
            let norm = normalizeScriptPath(lit)
            if isStillImagePath(norm) {
                return [.path(norm)]
            }
        }

        // Bare tag: `scene bg splash with fade` / `show title_card at truecenter:`
        var head = trimmed
        if let colon = head.firstIndex(of: ":") {
            head = String(head[..<colon])
        }
        let tokens = head.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var tagParts: [String] = []
        for token in tokens {
            let lower = token.lowercased()
            if sceneClauseKeywords.contains(lower) { break }
            tagParts.append(lower)
        }
        let tag = normalizeImageTag(tagParts.joined(separator: " "))
        guard !tag.isEmpty, !trivialSceneTags.contains(tag) else { return [] }
        return [.tag(tag)]
    }

    public static func inspectImageData(_ data: Data) -> ImageHeaderInfo? {
        guard data.count >= 24 else { return nil }
        let bytes = [UInt8](data.prefix(min(data.count, 1024 * 1024)))

        if let info = parsePNGHeader(bytes) {
            return validHeader(info)
        }
        if let info = parseGIFHeader(bytes) {
            return validHeader(info)
        }
        if let info = parseWebPHeader(bytes) {
            return validHeader(info)
        }
        if let info = parseJPEGHeader(data) {
            return validHeader(info)
        }
        return nil
    }

    public static func isUsableArtwork(_ data: Data, allowIconSize: Bool = false) -> Bool {
        guard let info = inspectImageData(data) else { return false }
        let longSide = max(info.width, info.height)
        let shortSide = min(info.width, info.height)
        let ratio = Double(longSide) / Double(shortSide)
        guard ratio <= 3.5 else { return false }

        if allowIconSize {
            guard shortSide >= 32 else { return false }
        } else {
            guard longSide >= 160, shortSide >= 64 else { return false }
        }

        if info.format == .png, isBlankOrTransparentPNG(data) {
            return false
        }
        return true
    }

    /// Returns `true` when a non-interlaced 8-bit PNG is overwhelmingly transparent
    /// (>96% alpha < 16) or completely flat single-color (RGB spread < 6).
    /// Returns `false` conservatively for interlaced/16-bit/very large PNGs.
    public static func isBlankOrTransparentPNG(_ data: Data) -> Bool {
        let pngSig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.count >= 33 else { return false }
        let header = [UInt8](data.prefix(8))
        guard header == pngSig else { return false }

        var pos = 8
        var width = 0
        var height = 0
        var bitDepth: UInt8 = 0
        var colorType: UInt8 = 0
        var interlace: UInt8 = 0
        var hasIHDR = false
        var palette: [UInt8] = []
        var trns: [UInt8] = []
        var idat = Data()

        let base = data.startIndex
        func readU32BE(at offset: Int) -> Int {
            let b0 = Int(data[base + offset])
            let b1 = Int(data[base + offset + 1])
            let b2 = Int(data[base + offset + 2])
            let b3 = Int(data[base + offset + 3])
            return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
        }

        while pos + 12 <= data.count {
            let chunkLen = readU32BE(at: pos)
            guard chunkLen >= 0, pos + 12 + chunkLen <= data.count else { break }
            let typeStart = base + pos + 4
            let typeEnd = typeStart + 4
            let chunkType = String(decoding: data[typeStart..<typeEnd], as: UTF8.self)
            let bodyStart = base + pos + 8
            let bodyEnd = bodyStart + chunkLen

            if chunkType == "IHDR", chunkLen >= 13 {
                width = readU32BE(at: pos + 8)
                height = readU32BE(at: pos + 12)
                bitDepth = data[bodyStart + 8]
                colorType = data[bodyStart + 9]
                interlace = data[bodyStart + 12]
                hasIHDR = true
            } else if chunkType == "PLTE" {
                palette = [UInt8](data[bodyStart..<bodyEnd])
            } else if chunkType == "tRNS" {
                trns = [UInt8](data[bodyStart..<bodyEnd])
            } else if chunkType == "IDAT" {
                if idat.count + chunkLen > maxCompressedPNGBytes {
                    return false
                }
                idat.append(data[bodyStart..<bodyEnd])
            } else if chunkType == "IEND" {
                break
            }
            pos += 12 + chunkLen
        }

        guard hasIHDR,
              width > 0, height > 0, width <= maxDimension, height <= maxDimension,
              bitDepth == 8, interlace == 0, !idat.isEmpty else {
            return false
        }

        let bpp: Int
        switch colorType {
        case 0, 3: bpp = 1
        case 2: bpp = 3
        case 4: bpp = 2
        case 6: bpp = 4
        default: return false
        }

        let (rowBytes, rowOvf) = width.multipliedReportingOverflow(by: bpp)
        guard !rowOvf else { return false }
        let stride = rowBytes + 1
        let (expectedLen, lenOvf) = stride.multipliedReportingOverflow(by: height)
        guard !lenOvf, expectedLen > 0, expectedLen <= maxDecompressedPNGBytes else {
            return false
        }

        guard let raw = try? ZlibCodec.inflate(idat, rawDeflate: false, maxOutputBytes: expectedLen),
              raw.count >= expectedLen else {
            return false
        }

        let rawBase = raw.startIndex
        var prevRow = [UInt8](repeating: 0, count: rowBytes)
        var curRow = [UInt8](repeating: 0, count: rowBytes)

        let stepY = max(1, height / 32)
        let stepX = max(1, width / 32)

        var totalSampled = 0
        var transparentCount = 0
        var minR = 255, maxR = 0
        var minG = 255, maxG = 0
        var minB = 255, maxB = 0
        var opaqueCount = 0

        for y in 0..<height {
            let rowStart = rawBase + y * stride
            let filter = raw[rowStart]

            for x in 0..<rowBytes {
                let rawByte = raw[rowStart + 1 + x]
                let a: UInt8 = x >= bpp ? curRow[x - bpp] : 0
                let b: UInt8 = prevRow[x]
                let c: UInt8 = x >= bpp ? prevRow[x - bpp] : 0
                let val: UInt8
                switch filter {
                case 0: val = rawByte
                case 1: val = rawByte &+ a
                case 2: val = rawByte &+ b
                case 3: val = rawByte &+ UInt8((Int(a) + Int(b)) / 2)
                case 4: val = rawByte &+ paethPredictor(a, b, c)
                default: return false
                }
                curRow[x] = val
            }

            if y % stepY == 0 {
                var x = 0
                while x < width {
                    let px = x * bpp
                    let r: Int, g: Int, bl: Int, al: Int
                    switch colorType {
                    case 0:
                        let v = Int(curRow[px])
                        r = v; g = v; bl = v; al = 255
                    case 2:
                        r = Int(curRow[px]); g = Int(curRow[px + 1]); bl = Int(curRow[px + 2]); al = 255
                    case 3:
                        let idx = Int(curRow[px])
                        if idx * 3 + 2 < palette.count {
                            r = Int(palette[idx * 3])
                            g = Int(palette[idx * 3 + 1])
                            bl = Int(palette[idx * 3 + 2])
                        } else {
                            r = 0; g = 0; bl = 0
                        }
                        al = idx < trns.count ? Int(trns[idx]) : 255
                    case 4:
                        let v = Int(curRow[px])
                        r = v; g = v; bl = v; al = Int(curRow[px + 1])
                    case 6:
                        r = Int(curRow[px]); g = Int(curRow[px + 1]); bl = Int(curRow[px + 2]); al = Int(curRow[px + 3])
                    default:
                        r = 0; g = 0; bl = 0; al = 255
                    }

                    totalSampled += 1
                    if al < 16 {
                        transparentCount += 1
                    } else {
                        opaqueCount += 1
                        if r < minR { minR = r }; if r > maxR { maxR = r }
                        if g < minG { minG = g }; if g > maxG { maxG = g }
                        if bl < minB { minB = bl }; if bl > maxB { maxB = bl }
                    }
                    x += stepX
                }
            }

            swap(&prevRow, &curRow)
        }

        guard totalSampled > 0 else { return false }
        if Double(transparentCount) / Double(totalSampled) > 0.96 {
            return true
        }
        if opaqueCount > 0 {
            let spread = max(maxR - minR, max(maxG - minG, maxB - minB))
            if spread < 6 {
                return true
            }
        }
        return false
    }

    private static func paethPredictor(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 {
        let ia = Int(a), ib = Int(b), ic = Int(c)
        let p = ia + ib - ic
        let pa = abs(p - ia)
        let pb = abs(p - ib)
        let pc = abs(p - ic)
        if pa <= pb && pa <= pc { return a }
        if pb <= pc { return b }
        return c
    }

    private static func validHeader(_ info: ImageHeaderInfo) -> ImageHeaderInfo? {
        guard info.width > 0, info.height > 0,
              info.width <= maxDimension, info.height <= maxDimension else {
            return nil
        }
        return info
    }

    private static func parsePNGHeader(_ bytes: [UInt8]) -> ImageHeaderInfo? {
        let sig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard bytes.count >= 24,
              Array(bytes[0..<8]) == sig,
              bytes[12] == 0x49, bytes[13] == 0x48, bytes[14] == 0x44, bytes[15] == 0x52 else {
            return nil
        }
        let w = (Int(bytes[16]) << 24) | (Int(bytes[17]) << 16) | (Int(bytes[18]) << 8) | Int(bytes[19])
        let h = (Int(bytes[20]) << 24) | (Int(bytes[21]) << 16) | (Int(bytes[22]) << 8) | Int(bytes[23])
        return ImageHeaderInfo(format: .png, width: w, height: h)
    }

    private static func parseGIFHeader(_ bytes: [UInt8]) -> ImageHeaderInfo? {
        guard bytes.count >= 10,
              bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38,
              (bytes[4] == 0x37 || bytes[4] == 0x39), bytes[5] == 0x61 else {
            return nil
        }
        let w = Int(bytes[6]) | (Int(bytes[7]) << 8)
        let h = Int(bytes[8]) | (Int(bytes[9]) << 8)
        return ImageHeaderInfo(format: .gif, width: w, height: h)
    }

    private static func parseWebPHeader(_ bytes: [UInt8]) -> ImageHeaderInfo? {
        guard bytes.count >= 30,
              bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46, // RIFF
              bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 // WEBP
        else {
            return nil
        }
        let fourCC = String(decoding: bytes[12..<16], as: UTF8.self)
        switch fourCC {
        case "VP8X":
            guard bytes.count >= 30 else { return nil }
            let w = 1 + (Int(bytes[24]) | (Int(bytes[25]) << 8) | (Int(bytes[26]) << 16))
            let h = 1 + (Int(bytes[27]) | (Int(bytes[28]) << 8) | (Int(bytes[29]) << 16))
            return ImageHeaderInfo(format: .webp, width: w, height: h)
        case "VP8L":
            guard bytes.count >= 25, bytes[20] == 0x2F else { return nil }
            let bits = UInt32(bytes[21])
                | (UInt32(bytes[22]) << 8)
                | (UInt32(bytes[23]) << 16)
                | (UInt32(bytes[24]) << 24)
            let w = Int(bits & 0x3FFF) + 1
            let h = Int((bits >> 14) & 0x3FFF) + 1
            return ImageHeaderInfo(format: .webp, width: w, height: h)
        case "VP8 ":
            guard bytes.count >= 30,
                  bytes[23] == 0x9D, bytes[24] == 0x01, bytes[25] == 0x2A else {
                return nil
            }
            let w = Int(UInt16(bytes[26]) | (UInt16(bytes[27]) << 8)) & 0x3FFF
            let h = Int(UInt16(bytes[28]) | (UInt16(bytes[29]) << 8)) & 0x3FFF
            return ImageHeaderInfo(format: .webp, width: w, height: h)
        default:
            return nil
        }
    }

    private static func parseJPEGHeader(_ data: Data) -> ImageHeaderInfo? {
        guard data.count >= 11 else { return nil }
        let base = data.startIndex
        guard data[base] == 0xFF, data[base + 1] == 0xD8 else { return nil }
        var pos = 2
        while pos + 4 <= data.count {
            while pos < data.count && data[base + pos] == 0xFF {
                pos += 1
            }
            guard pos < data.count else { break }
            let marker = data[base + pos]
            pos += 1

            if marker == 0xD9 || marker == 0xDA { // EOI / SOS
                break
            }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) {
                continue
            }
            guard pos + 2 <= data.count else { break }
            let segLen = (Int(data[base + pos]) << 8) | Int(data[base + pos + 1])
            guard segLen >= 2, pos + segLen <= data.count else { break }

            let isSOF = (0xC0...0xCF).contains(marker)
                && marker != 0xC4 // DHT
                && marker != 0xC8 // JPG
                && marker != 0xCC // DAC
            if isSOF, segLen >= 7 {
                let h = (Int(data[base + pos + 3]) << 8) | Int(data[base + pos + 4])
                let w = (Int(data[base + pos + 5]) << 8) | Int(data[base + pos + 6])
                return ImageHeaderInfo(format: .jpeg, width: w, height: h)
            }
            pos += segLen
        }
        return nil
    }
}
