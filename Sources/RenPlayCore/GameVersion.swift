// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum GameVersionFormatter {
    private static let explicitVPrefixRegex = try! NSRegularExpression(
        pattern: #"^(?i)(?:version|ver\.?|v+\.?)[\s._\-]*(\d.*)$"#
    )
    private static let bareNumericRegex = try! NSRegularExpression(
        pattern: #"^\d+(?:\.\d+)*(?:[a-zA-Z]\d?)?(?:$|[\s\-_+(])"#
    )
    private static let ordinalRegex = try! NSRegularExpression(
        pattern: #"^(?i)\d+(?:st|nd|rd|th)\b"#
    )
    private static let percentRegex = try! NSRegularExpression(
        pattern: #"^\d+%"#
    )
    private static let seasonEpisodeRegex = try! NSRegularExpression(
        pattern: #"^(?i)s(\d+)[\s._\-]*e(\d+(?:\.\d+)?[a-z]?)(?=$|[\s._\-(\[])"#
    )
    private static let unitNumberRegex = try! NSRegularExpression(
        pattern: #"^(?i)(chapter|ch\.?|episode|ep\.?|volume|vol\.?|season|part|pt\.?|act|book|issue|arc|day|update|build|release|rev\.?|alpha|beta|rc|demo)[\s._\-]*(\d+(?:\.\d+)*[a-z]?)(?=$|[\s._\-(\[])"#
    )
    private static let stageKeywordRegex = try! NSRegularExpression(
        pattern: #"^(?i)(demo|alpha|beta|final|complete|full|public|patreon|prologue|epilogue|redux|remastered|extended|preview|hotfix|fix)(?=$|[\s._\-(\[])"#
    )
    private static let embeddedVNumberRegex = try! NSRegularExpression(
        pattern: #"^(?i)(?:version|ver\.?|v+\.?)[\s._\-]*(\d+(?:\.\d+)*[a-z]?)(?=$|[\s._\-(\[])"#
    )
    private static let parenTagRegex = try! NSRegularExpression(
        pattern: #"^\([^)\n]+\)$"#
    )
    private static let platformSuffixRegex = try! NSRegularExpression(
        pattern: #"(?i)[\s._\-(\[]+(?:pc|win(?:32|64|dows)?|mac(?:os)?|osx|linux|android|ios|market|steam|itch|gog|compressed|repack)[\s._\-)\]]*$"#
    )
    private static let suffixTokenRegex = try! NSRegularExpression(
        pattern: #"(?i)[\s._\-(\[]+(?:(?:s\d+[\s._\-]*e\d+(?:\.\d+)?[a-z]?)|(?:(?:chapter|ch\.?|episode|ep\.?|volume|vol\.?|season|part|pt\.?|act|book|issue|arc|day|update|build|release|rev\.?|alpha|beta|rc|demo)[\s._\-]*\d+(?:\.\d+)*[a-z]?)|(?:(?:version|ver\.?|v\.?)[\s._\-]*\d+(?:\.\d+)*[a-z]?)|(?:\d+\.\d+(?:\.\d+)*[a-z]?)|(?:demo|prologue))[\s._\-)\]]*$"#
    )
    private static let dottedNumericOnlyRegex = try! NSRegularExpression(
        pattern: #"(?i)^\d+\.\d+(?:\.\d+)*[a-z]?$"#
    )

    public static func displayLabel(for raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Explicit v/ver/version prefix followed by a digit (avoids matching vol/volume).
        if let match = firstMatch(explicitVPrefixRegex, in: trimmed),
           let rest = capture(1, from: match, in: trimmed) {
            return "v\(rest)"
        }

        // 2. Bare numeric/semver version, excluding ordinals (2nd Edition) and percentages (50%).
        if firstMatch(ordinalRegex, in: trimmed) == nil,
           firstMatch(percentRegex, in: trimmed) == nil,
           firstMatch(bareNumericRegex, in: trimmed) != nil {
            return "v\(trimmed)"
        }

        // 3. Structured episodic/release token sequence consuming the entire string.
        if let formatted = parseStructuredTokens(trimmed) {
            return formatted
        }

        // 4. Passthrough verbatim with no "v" prefix.
        return trimmed
    }

    public static func extractVersion(fromName rawName: String) -> String? {
        var working = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return nil }

        // Strip trailing platform/store/packaging suffixes repeatedly.
        for _ in 0..<4 {
            let next = platformSuffixRegex.stringByReplacingMatches(
                in: working,
                range: NSRange(working.startIndex..., in: working),
                withTemplate: ""
            ).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-_.()[]")))
            if next == working { break }
            working = next
        }
        guard working.count >= 4 else { return nil }

        // Collect one or more consecutive version/episodic tokens from the end.
        var collected: [String] = []
        var cursor = working
        for _ in 0..<4 {
            guard let match = firstMatch(suffixTokenRegex, in: cursor),
                  let matchRange = Range(match.range, in: cursor) else {
                break
            }
            let prefix = String(cursor[..<matchRange.lowerBound])
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-_.()[]")))
            guard prefix.count >= 2 else { break }

            let rawToken = String(cursor[matchRange])
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-_.()[]")))
            guard !rawToken.isEmpty else { break }

            collected.append(rawToken)
            cursor = prefix
        }

        guard !collected.isEmpty else { return nil }
        let combined = collected.reversed().joined(separator: " ")
        if collected.count == 1,
           firstMatch(dottedNumericOnlyRegex, in: combined) != nil {
            return combined
        }
        return displayLabel(for: combined)
    }

    private static func parseStructuredTokens(_ input: String) -> String? {
        var idx = input.startIndex
        var tokens: [String] = []

        while idx < input.endIndex {
            // Consume separator between tokens.
            if !tokens.isEmpty {
                let beforeSep = idx
                while idx < input.endIndex {
                    let ch = input[idx]
                    if ch.isWhitespace || ch == "." || ch == "_" || ch == "-" {
                        idx = input.index(after: idx)
                    } else {
                        break
                    }
                }
                if idx == input.endIndex { break }
                if idx == beforeSep && input[idx] != "(" {
                    return nil
                }
            }

            let remainder = String(input[idx...])

            if let match = firstMatch(seasonEpisodeRegex, in: remainder),
               let season = capture(1, from: match, in: remainder),
               let episode = capture(2, from: match, in: remainder),
               let fullRange = Range(match.range, in: remainder) {
                tokens.append("S\(season)E\(episode)")
                idx = input.index(idx, offsetBy: remainder.distance(from: remainder.startIndex, to: fullRange.upperBound))
                continue
            }

            if let match = firstMatch(unitNumberRegex, in: remainder),
               let unit = capture(1, from: match, in: remainder),
               let num = capture(2, from: match, in: remainder),
               let fullRange = Range(match.range, in: remainder) {
                tokens.append("\(canonicalUnit(unit)) \(num)")
                idx = input.index(idx, offsetBy: remainder.distance(from: remainder.startIndex, to: fullRange.upperBound))
                continue
            }

            if !tokens.isEmpty,
               let match = firstMatch(embeddedVNumberRegex, in: remainder),
               let num = capture(1, from: match, in: remainder),
               let fullRange = Range(match.range, in: remainder) {
                tokens.append("v\(num)")
                idx = input.index(idx, offsetBy: remainder.distance(from: remainder.startIndex, to: fullRange.upperBound))
                continue
            }

            if let match = firstMatch(stageKeywordRegex, in: remainder),
               let word = capture(1, from: match, in: remainder),
               let fullRange = Range(match.range, in: remainder) {
                tokens.append(word.prefix(1).uppercased() + word.dropFirst().lowercased())
                idx = input.index(idx, offsetBy: remainder.distance(from: remainder.startIndex, to: fullRange.upperBound))
                continue
            }

            if !tokens.isEmpty,
               let match = firstMatch(parenTagRegex, in: remainder),
               let fullRange = Range(match.range, in: remainder) {
                tokens.append(String(remainder[fullRange]))
                idx = input.index(idx, offsetBy: remainder.distance(from: remainder.startIndex, to: fullRange.upperBound))
                continue
            }

            return nil
        }

        return tokens.isEmpty ? nil : tokens.joined(separator: " ")
    }

    private static func canonicalUnit(_ raw: String) -> String {
        switch raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) {
        case "chapter": return "Chapter"
        case "ch": return "Ch"
        case "episode": return "Episode"
        case "ep": return "Ep"
        case "volume": return "Volume"
        case "vol": return "Vol"
        case "season": return "Season"
        case "part": return "Part"
        case "pt": return "Pt"
        case "act": return "Act"
        case "book": return "Book"
        case "issue": return "Issue"
        case "arc": return "Arc"
        case "day": return "Day"
        case "update": return "Update"
        case "build": return "Build"
        case "release": return "Release"
        case "rev": return "Rev"
        case "alpha": return "Alpha"
        case "beta": return "Beta"
        case "rc": return "RC"
        case "demo": return "Demo"
        default: return raw.prefix(1).uppercased() + raw.dropFirst().lowercased()
        }
    }

    private static func firstMatch(_ regex: NSRegularExpression, in text: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func capture(_ group: Int, from match: NSTextCheckingResult, in text: String) -> String? {
        guard group < match.numberOfRanges,
              let range = Range(match.range(at: group), in: text) else {
            return nil
        }
        return String(text[range])
    }
}
