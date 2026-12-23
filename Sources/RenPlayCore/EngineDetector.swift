// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct DetectedVersion: Sendable, Equatable {
    public enum Source: String, Sendable {
        case vcVersionPy
        case renpyInitPy
        case scriptVersionTxt
        case runtimeLibDir
        case rpycHeader
        case cacheFileName
        case remoteListing
        case stored
    }

    public let version: SemVer?
    public let majorHint: Int?
    public let source: Source

    public init(version: SemVer?, majorHint: Int? = nil, source: Source) {
        self.version = version
        self.majorHint = majorHint ?? version?.major
        self.source = source
    }

    // Parses the label persisted in GameEntry.detectedEngineVersion ("8.3.7" or "8.x").
    public init?(storedDescription raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix(".x"), let major = Int(trimmed.dropLast(2)) {
            self.init(version: nil, majorHint: major, source: .stored)
            return
        }
        guard let ver = SemVer(parsing: trimmed) else { return nil }
        self.init(version: ver, source: .stored)
    }

    public var libraryLabel: String? {
        version?.description ?? majorHint.map { "\($0).x" }
    }
}

public enum RenPyVersionDetector {
    // Written by SMB sync from remote lib/ and game/cache listings, which are never downloaded.
    public static let remoteHintFileName = ".renplay_engine_hint"
    private static let maxRpycProbes = 40

    public static func detectVersion(in gameRoot: URL) -> DetectedVersion? {
        let fm = FileManager.default

        let vcPath = gameRoot.appendingPathComponent("renpy/vc_version.py")
        if let text = try? String(contentsOf: vcPath, encoding: .utf8),
           let ver = parseVersionTuple(in: text) {
            return DetectedVersion(version: ver, source: .vcVersionPy)
        }

        let initPath = gameRoot.appendingPathComponent("renpy/__init__.py")

        // Gather runtime major hints before inspecting __init__.py or script_version.txt so
        // dual-branch 7.5-7.6 / 8.0-8.1 files and stale script_version.txt stamps resolve accurately.
        let libDir = gameRoot.appendingPathComponent("lib")
        let libHint: Int? = (try? fm.contentsOfDirectory(atPath: libDir.path))
            .flatMap { majorHint(fromRuntimeEntries: $0) }

        let gameSubdir = gameRoot.appendingPathComponent("game")
        let cacheDir = gameSubdir.appendingPathComponent("cache")
        let cacheHint: Int? = (try? fm.contentsOfDirectory(atPath: cacheDir.path))
            .flatMap { majorHint(fromCacheFileNames: $0) }

        let hintURL = gameRoot.appendingPathComponent(remoteHintFileName)
        let remoteHint: Int? = (try? String(contentsOf: hintURL, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }

        let runtimeMajor = libHint ?? cacheHint ?? remoteHint

        var scriptVersion: SemVer?
        let scriptVerCandidates = [
            gameRoot.appendingPathComponent("game/script_version.txt"),
            gameRoot.appendingPathComponent("renpy/script_version.txt"),
            gameRoot.appendingPathComponent("script_version.txt"),
        ]
        for candidate in scriptVerCandidates {
            if let text = try? String(contentsOf: candidate, encoding: .utf8),
               let ver = parseScriptVersion(in: text) {
                scriptVersion = ver
                break
            }
        }

        if let text = try? String(contentsOf: initPath, encoding: .utf8) {
            let tuples = parseAllVersionTuples(in: text)
            if tuples.count == 1 {
                return DetectedVersion(version: tuples[0], source: .renpyInitPy)
            } else if tuples.count > 1 {
                let resolvedMajor = runtimeMajor ?? scriptVersion?.major ?? {
                    let scanDir = fm.fileExists(atPath: gameSubdir.path) ? gameSubdir : gameRoot
                    return inferMajorFromRpycDirectory(scanDir)?.majorHint
                }()
                if let major = resolvedMajor,
                   let match = tuples.first(where: { $0.major == major }) {
                    return DetectedVersion(version: match, source: .renpyInitPy)
                }
                if let newest = tuples.max() {
                    return DetectedVersion(version: newest, source: .renpyInitPy)
                }
            }
        }

        if let scriptVersion, runtimeMajor == nil || runtimeMajor == scriptVersion.major {
            return DetectedVersion(version: scriptVersion, source: .scriptVersionTxt)
        }

        if let major = libHint {
            return DetectedVersion(version: nil, majorHint: major, source: .runtimeLibDir)
        }
        if let major = cacheHint {
            return DetectedVersion(version: nil, majorHint: major, source: .cacheFileName)
        }
        if let major = remoteHint {
            return DetectedVersion(version: nil, majorHint: major, source: .remoteListing)
        }

        let scanDir = fm.fileExists(atPath: gameSubdir.path) ? gameSubdir : gameRoot
        if let rpycVer = inferMajorFromRpycDirectory(scanDir) {
            return rpycVer
        }

        return nil
    }

    static func majorHint(fromRuntimeEntries names: [String]) -> Int? {
        if names.contains(where: { $0.hasPrefix("py3-") || $0.hasPrefix("python3") }) {
            return 8
        }
        if names.contains(where: { $0.hasPrefix("py2-") || $0.hasPrefix("python2") || $0.hasPrefix("linux-") || $0.hasPrefix("windows-") || $0.hasPrefix("mac-") }) {
            return 7
        }
        return nil
    }

    // Ren'Py names its bytecode cache after the embedded Python (bytecode-39/311/312 on 8.x, bytecode-27 or unversioned on 7.x).
    static func majorHint(fromCacheFileNames names: [String]) -> Int? {
        let lowered = names.map { $0.lowercased() }
        if lowered.contains(where: { $0 == "py3analysis.rpyb" || ($0.hasPrefix("bytecode-3") && $0.hasSuffix(".rpyb")) }) {
            return 8
        }
        if lowered.contains(where: { $0 == "pyanalysis.rpyb" || $0 == "bytecode.rpyb" || ($0.hasPrefix("bytecode-2") && $0.hasSuffix(".rpyb")) }) {
            return 7
        }
        return nil
    }

    public static func parseGameVersion(in gameRoot: URL, fallbackName: String? = nil) -> String? {
        if let text = readOptionsSourceText(in: gameRoot) {
            if let quoted = extractQuotedOptionsAssignment(
                in: text,
                lhsPattern: #"(?m)^\s*(?:define\s+)?config\.version\s*=\s*(?:__\(|_\()?\s*[ru]?"#
            ), !quoted.contains("{"), !quoted.contains("}") {
                return quoted
            }
            if let numeric = extractRegexValue(
                in: text,
                pattern: #"(?m)^\s*(?:define\s+)?config\.version\s*=\s*(\d+(?:\.\d+)*)\b"#
            ) {
                return numeric
            }
            if let buildVer = extractQuotedOptionsAssignment(
                in: text,
                lhsPattern: #"(?m)^\s*(?:define\s+)?build\.version\s*=\s*(?:__\(|_\()?\s*[ru]?"#
            ), !buildVer.contains("{"), !buildVer.contains("}") {
                return buildVer
            }
        }
        if let fallbackName {
            return GameVersionFormatter.extractVersion(fromName: fallbackName)
        }
        return nil
    }

    public static func parseGameName(in gameRoot: URL) -> String? {
        guard let text = readOptionsSourceText(in: gameRoot) else { return nil }
        let lhsPatterns = [
            #"(?m)^\s*(?:define\s+)?config\.name\s*=\s*(?:__\(|_\()?\s*[ru]?"#,
            #"(?m)^\s*(?:define\s+)?build\.name\s*=\s*(?:__\(|_\()?\s*[ru]?"#,
        ]
        let placeholders: Set<String> = ["ren'py", "a ren'py game", "my game"]
        for lhs in lhsPatterns {
            if let raw = extractQuotedOptionsAssignment(in: text, lhsPattern: lhs) {
                let lower = raw.lowercased()
                if !placeholders.contains(lower) && !raw.contains("{") && !raw.contains("}") {
                    return raw
                }
            }
        }
        return nil
    }

    public static func parseConfiguredSaveDirName(in gameRoot: URL) -> String? {
        if let text = readOptionsSourceText(in: gameRoot),
           let val = extractQuotedOptionsAssignment(
               in: text,
               lhsPattern: #"(?m)^\s*(?:define\s+)?config\.save_directory\s*=\s*[ru]?"#
           ) {
            return val
        }

        // Byte-scan fallback for synthetic/minimal options.rpyc files that lack full AST Define nodes.
        let gameSubdir = gameRoot.appendingPathComponent("game", isDirectory: true)
        if let looseRpyc = findCaseInsensitiveFile(named: "options.rpyc", in: gameSubdir)
            ?? findCaseInsensitiveFile(named: "options.rpyc", in: gameRoot),
           let data = try? Data(contentsOf: looseRpyc, options: .mappedIfSafe),
           let val = extractSaveDirectoryFromRpyc(data) {
            return val
        }
        for archive in listRPAArchivesDescending(in: gameSubdir) {
            if let key = archive.listEntries().first(where: { $0.lowercased() == "options.rpyc" || $0.lowercased().hasSuffix("/options.rpyc") }),
               let data = try? archive.readEntry(key),
               let val = extractSaveDirectoryFromRpyc(data) {
                return val
            }
        }
        return nil
    }

    private static func listRPAArchivesDescending(in gameSubdir: URL) -> [RPAArchive] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: gameSubdir, includingPropertiesForKeys: nil) else {
            return []
        }
        return items
            .filter { $0.pathExtension.lowercased() == "rpa" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
            .compactMap { try? RPAArchive(fileURL: $0) }
    }

    private static func readOptionsSourceText(in gameRoot: URL) -> String? {
        let gameSubdir = gameRoot.appendingPathComponent("game", isDirectory: true)
        // 1. Loose options.rpy
        if let optionsURL = findCaseInsensitiveFile(named: "options.rpy", in: gameSubdir)
            ?? findCaseInsensitiveFile(named: "options.rpy", in: gameRoot),
           let fh = try? FileHandle(forReadingFrom: optionsURL),
           let data = try? fh.read(upToCount: 262_144) {
            try? fh.close()
            return String(decoding: data, as: UTF8.self)
        }
        // 2. RPA-packed options.rpy
        let archives = listRPAArchivesDescending(in: gameSubdir)
        for archive in archives {
            if let key = archive.listEntries().first(where: { $0.lowercased() == "options.rpy" || $0.lowercased().hasSuffix("/options.rpy") }),
               let data = try? archive.readEntry(key) {
                return String(decoding: data.prefix(262_144), as: UTF8.self)
            }
        }
        // 3. Loose compiled-only options.rpyc
        if let rpycURL = findCaseInsensitiveFile(named: "options.rpyc", in: gameSubdir)
            ?? findCaseInsensitiveFile(named: "options.rpyc", in: gameRoot),
           let data = try? Data(contentsOf: rpycURL, options: .mappedIfSafe),
           let synthetic = RpycInspector.extractSyntheticScript(from: data) {
            return synthetic
        }
        // 4. RPA-packed compiled-only options.rpyc
        for archive in archives {
            if let key = archive.listEntries().first(where: { $0.lowercased() == "options.rpyc" || $0.lowercased().hasSuffix("/options.rpyc") }),
               let data = try? archive.readEntry(key),
               let synthetic = RpycInspector.extractSyntheticScript(from: data) {
                return synthetic
            }
        }
        return nil
    }

    private static func findCaseInsensitiveFile(named target: String, in dir: URL) -> URL? {
        let lowerTarget = target.lowercased()
        let items = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return items.first { $0.lastPathComponent.lowercased() == lowerTarget }
    }

    private static func extractQuotedOptionsAssignment(in text: String, lhsPattern: String) -> String? {
        // Match double-quoted strings containing apostrophes (e.g. "A Ren'Py Game")
        // or single-quoted strings containing double quotes without cross-matching delimiters.
        let patterns = [
            lhsPattern + #""([^"\n]+)""#,
            lhsPattern + #"'([^'\n]+)'"#,
        ]
        for pattern in patterns {
            if let value = extractRegexValue(in: text, pattern: pattern) {
                return value
            }
        }
        return nil
    }

    private static func extractRegexValue(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        let cleaned = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func extractSaveDirectoryFromRpyc(_ data: Data) -> String? {
        let rpc2Magic = Data("RENPY RPC2".utf8)
        guard data.count >= 22, data.starts(with: rpc2Magic) else { return nil }

        let base = data.startIndex
        var pos = 10
        while pos + 12 <= data.count {
            let slot = data.readUInt32LE(at: base + pos)
            let start = data.readUInt32LE(at: base + pos + 4)
            let length = data.readUInt32LE(at: base + pos + 8)
            pos += 12
            if slot == 0 { break }
            guard slot == 1 else { continue }

            let s = Int(start)
            let l = Int(length)
            guard s >= 0, l > 0, s <= data.count, l <= data.count - s else { return nil }
            let compressed = data.subdata(in: (base + s)..<(base + s + l))
            guard let inflated = try? ZlibCodec.inflate(compressed, rawDeflate: false, maxOutputBytes: 4 * 1024 * 1024) else {
                return nil
            }

            let needle = Data("save_directory".utf8)
            let invalidChars = CharacterSet(charactersIn: "/\\:*?\"<>|\r\n\t\0")
            var searchStart = inflated.startIndex
            while let hit = inflated.range(of: needle, in: searchStart..<inflated.endIndex) {
                let winStart = hit.upperBound
                let winEnd = min(inflated.endIndex, winStart + 128)
                if winStart < winEnd {
                    let window = inflated[winStart..<winEnd]
                    var idx = window.startIndex
                    while idx < window.endIndex {
                        let byte = window[idx]
                        if byte == 0x22 || byte == 0x27 { // " or '
                            let quote = byte
                            let strStart = window.index(after: idx)
                            if let strEnd = window[strStart..<window.endIndex].firstIndex(of: quote),
                               strEnd > strStart {
                                let raw = String(decoding: window[strStart..<strEnd], as: UTF8.self)
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                if !raw.isEmpty,
                                   raw.count <= 120,
                                   raw.rangeOfCharacter(from: invalidChars) == nil,
                                   raw.lowercased() != "save_directory",
                                   raw.lowercased() != "config" {
                                    return raw
                                }
                            }
                        }
                        idx = window.index(after: idx)
                    }
                }
                searchStart = hit.upperBound
            }
            return nil
        }
        return nil
    }

    static func parseVersionTuple(in text: String) -> SemVer? {
        parseAllVersionTuples(in: text).first
    }

    static func parseAllVersionTuples(in text: String) -> [SemVer] {
        // Ren'Py <= 8.1 writes version_tuple (and 7.5-7.6 / 8.0-8.1 contain both PY2 and PY3 branches);
        // 8.2+ vc_version.py only carries version = '8.x.y.build'.
        let patterns = [
            #"version_tuple\s*=\s*\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)"#,
            #"(?m)^\s*version\s*=\s*u?['"](\d+)\.(\d+)\.(\d+)"#,
        ]
        var results: [SemVer] = []
        var seen = Set<SemVer>()
        let fullRange = NSRange(text.startIndex..., in: text)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else {
                continue
            }
            for match in regex.matches(in: text, range: fullRange) where match.numberOfRanges >= 4 {
                func intAt(_ idx: Int) -> Int? {
                    guard let r = Range(match.range(at: idx), in: text) else { return nil }
                    return Int(text[r])
                }
                if let maj = intAt(1), let min = intAt(2), let pat = intAt(3) {
                    let ver = SemVer(major: maj, minor: min, patch: pat)
                    if seen.insert(ver).inserted {
                        results.append(ver)
                    }
                }
            }
        }
        return results
    }

    static func parseScriptVersion(in text: String) -> SemVer? {
        let tuplePattern = #"\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)"#
        if let regex = try? NSRegularExpression(pattern: tuplePattern),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           match.numberOfRanges >= 4,
           let r1 = Range(match.range(at: 1), in: text),
           let r2 = Range(match.range(at: 2), in: text),
           let r3 = Range(match.range(at: 3), in: text),
           let maj = Int(text[r1]),
           let min = Int(text[r2]),
           let pat = Int(text[r3]) {
            return SemVer(major: maj, minor: min, patch: pat)
        }

        let dotPattern = #"(\d+\.\d+\.\d+)"#
        if let regex = try? NSRegularExpression(pattern: dotPattern),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r1 = Range(match.range(at: 1), in: text) {
            return SemVer(parsing: String(text[r1]))
        }
        return nil
    }

    private static func inferMajorFromRpycDirectory(_ dir: URL) -> DetectedVersion? {
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        var probed = 0
        var sawPy2Pickle = false
        while let item = enumerator.nextObject() as? URL {
            let ext = item.pathExtension.lowercased()
            guard ext == "rpyc" || ext == "rpymc" else { continue }
            probed += 1
            if probed > maxRpycProbes { break }
            guard let data = try? Data(contentsOf: item, options: .mappedIfSafe),
                  let compressed = rpycSlotOnePayload(data),
                  let inflated = try? ZlibCodec.inflate(compressed, rawDeflate: false),
                  inflated.count >= 2, inflated[0] == 0x80 else { continue }
            // Pickle protocol 3+ only exists on Python 3 (Ren'Py 8.x); Python 2 tops out at protocol 2 (Ren'Py 7.x).
            // Scan all probed files so a single protocol-2 file doesn't shadow a protocol-3 file.
            if inflated[1] >= 3 {
                return DetectedVersion(version: nil, majorHint: 8, source: .rpycHeader)
            }
            sawPy2Pickle = true
        }
        if sawPy2Pickle {
            return DetectedVersion(version: nil, majorHint: 7, source: .rpycHeader)
        }
        return nil
    }

    // RPC2 layout: "RENPY RPC2" then (slot, start, length) uint32 triples terminated by slot 0.
    // Files without the header are legacy single-stream zlib pickles.
    private static func rpycSlotOnePayload(_ data: Data) -> Data? {
        let magic = Data("RENPY RPC2".utf8)
        guard data.starts(with: magic) else {
            return data.count > 2 ? data : nil
        }
        var pos = magic.count
        while pos + 12 <= data.count {
            let slot = data.readUInt32LE(at: pos)
            let start = Int(data.readUInt32LE(at: pos + 4))
            let length = Int(data.readUInt32LE(at: pos + 8))
            if slot == 0 { return nil }
            if slot == 1 {
                guard length > 0, start >= pos + 12, start + length <= data.count else { return nil }
                return data.subdata(in: start..<(start + length))
            }
            pos += 12
        }
        return nil
    }
}

public enum EngineSelector {
    public static func selectEngine(
        detected: DetectedVersion?,
        available: [EngineInfo],
        strategy: EngineSelectionStrategy
    ) -> EngineInfo? {
        let parsed: [(info: EngineInfo, ver: SemVer)] = available.compactMap { info in
            guard let v = SemVer(parsing: info.version) else { return nil }
            return (info, v)
        }.sorted { $0.ver < $1.ver }

        guard !parsed.isEmpty else { return available.first }

        guard let detected else {
            return parsed.last?.info
        }

        let targetMajor = detected.majorHint ?? detected.version?.major
        let majorPool: [(info: EngineInfo, ver: SemVer)]
        if let targetMajor {
            let filtered = parsed.filter { $0.ver.major == targetMajor }
            majorPool = filtered.isEmpty ? parsed : filtered
        } else {
            majorPool = parsed
        }

        switch strategy {
        case .latest:
            return majorPool.last?.info
        case .accurate:
            guard let detVer = detected.version else {
                return majorPool.last?.info
            }
            if let exact = majorPool.first(where: { $0.ver == detVer }) {
                return exact.info
            }
            // Prefer the smallest engine in the same major >= detected minor/patch
            if let upgrade = majorPool.first(where: { $0.ver >= detVer }) {
                return upgrade.info
            }
            return majorPool.last?.info
        }
    }
}

extension Data {
    func readUInt32LE(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { dst in
            copyBytes(to: dst, from: offset..<(offset + 4))
        }
        return UInt32(littleEndian: value)
    }

    func readUInt16LE(at offset: Int) -> UInt16 {
        var value: UInt16 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { dst in
            copyBytes(to: dst, from: offset..<(offset + 2))
        }
        return UInt16(littleEndian: value)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { dst in
            copyBytes(to: dst, from: offset..<(offset + 8))
        }
        return UInt64(littleEndian: value)
    }
}
