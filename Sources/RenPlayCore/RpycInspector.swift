// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Decodes compiled Ren'Py `.rpyc` AST files (both `RENPY RPC2` slot 1 and
/// legacy raw-zlib pickles) in pure Swift so titles, versions, save directories,
/// and splash/main-menu artwork can be detected without `.rpy` source files or Python.
public enum RpycInspector {
    private static let maxInflatedBytes = 8 * 1024 * 1024
    private static let maxScriptChars = 512 * 1024

    public static func inflateSlot1(_ data: Data) -> Data? {
        let rpc2Magic = Data("RENPY RPC2".utf8)
        if data.count >= 22 && data.starts(with: rpc2Magic) {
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
                return try? ZlibCodec.inflate(compressed, rawDeflate: false, maxOutputBytes: maxInflatedBytes)
            }
            return nil
        }

        // Legacy Ren'Py 6 `.rpyc` without an RPC2 header: raw zlib stream starting with 0x78.
        if let first = data.first, first == 0x78 {
            return try? ZlibCodec.inflate(data, rawDeflate: false, maxOutputBytes: maxInflatedBytes)
        }
        return nil
    }

    public static func extractSyntheticScript(from data: Data) -> String? {
        guard let pickleData = inflateSlot1(data),
              let root = try? RpycPickleDecoder.decode(pickleData) else {
            return nil
        }

        var lines: [String] = []
        var visitedObjects = Set<ObjectIdentifier>()

        func emit(_ line: String) {
            guard lines.count < 8_000 else { return }
            lines.append(line)
        }

        func walk(_ value: RpycPickleValue, insideBlock: Bool = false) {
            switch value {
            case .object(let obj):
                let oid = ObjectIdentifier(obj)
                guard visitedObjects.insert(oid).inserted else { return }
                let cls = obj.className
                let dict = stateDict(of: obj)

                if cls == "renpy.ast.Define" || cls == "renpy.ast.Default" {
                    let keyword = cls == "renpy.ast.Default" ? "default" : "define"
                    let rawStore = stringValue(dict["store"]) ?? "store"
                    let varname = stringValue(dict["varname"]) ?? ""
                    if !varname.isEmpty, let expr = dict["code"].flatMap(extractPyCodeSource) {
                        let cleanStore: String
                        if rawStore == "store" {
                            cleanStore = ""
                        } else if rawStore.hasPrefix("store.") {
                            cleanStore = String(rawStore.dropFirst("store.".count))
                        } else {
                            cleanStore = rawStore
                        }
                        if cleanStore == "config" || cleanStore == "gui" || cleanStore == "build" {
                            emit("\(keyword) \(cleanStore).\(varname) = \(expr)")
                        } else if cleanStore.isEmpty {
                            emit("\(keyword) \(varname) = \(expr)")
                        }
                    }
                    return
                }

                if cls == "renpy.ast.Python" {
                    if let source = dict["code"].flatMap(extractPyCodeSource),
                       source.contains("config.") || source.contains("build.") || source.contains("gui.") ||
                        source.contains("style.mm_root") || source.contains("style.gm_root") {
                        for line in source.components(separatedBy: .newlines) {
                            let trimmed = line.trimmingCharacters(in: .whitespaces)
                            if !trimmed.isEmpty {
                                emit(trimmed)
                            }
                        }
                    }
                    return
                }

                if cls == "renpy.ast.Image" {
                    if let tag = joinStringSequence(dict["imgname"]), !tag.isEmpty {
                        if let expr = dict["code"].flatMap(extractPyCodeSource) {
                            emit("image \(tag) = \(expr)")
                        } else if let atl = dict["atl"], let atlExpr = findFirstATLImageExpr(atl) {
                            emit("image \(tag):")
                            emit("    \(atlExpr)")
                        }
                    }
                    return
                }

                if cls == "renpy.ast.Label" {
                    let labelName = stringValue(dict["name"]) ?? ""
                    if labelName == "splashscreen" || labelName == "before_main_menu" {
                        emit("label \(labelName):")
                        if let block = dict["block"] {
                            collectSplashStatements(from: block, emit: emit)
                        }
                        return
                    }
                }

                if cls == "renpy.sl2.slast.SLScreen" {
                    let screenName = stringValue(dict["name"]) ?? ""
                    if screenName == "main_menu" {
                        emit("screen main_menu():")
                        if let children = dict["children"] {
                            collectMainMenuScreenNodes(from: children, emit: emit)
                        }
                        return
                    }
                }

                if !insideBlock {
                    for arg in obj.args { walk(arg) }
                    if let st = obj.state { walk(st) }
                    for (k, v) in obj.dictItems {
                        walk(k)
                        walk(v)
                    }
                    for item in obj.listItems { walk(item) }
                }

            case .list(let items):
                for item in items { walk(item, insideBlock: insideBlock) }
            case .dict(let pairs):
                for (_, v) in pairs { walk(v, insideBlock: insideBlock) }
            default:
                break
            }
        }

        walk(root)
        guard !lines.isEmpty else { return nil }
        let joined = lines.joined(separator: "\n")
        return joined.count <= maxScriptChars ? joined : String(joined.prefix(maxScriptChars))
    }

    private static func collectSplashStatements(from value: RpycPickleValue, emit: (String) -> Void) {
        var visited = Set<ObjectIdentifier>()

        func visit(_ node: RpycPickleValue) {
            switch node {
            case .object(let obj):
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
                let dict = stateDict(of: obj)
                if obj.className == "renpy.ast.Scene" || obj.className == "renpy.ast.Show" {
                    let kw = obj.className == "renpy.ast.Scene" ? "scene" : "show"
                    if let imspec = dict["imspec"], case .list(let parts) = imspec, !parts.isEmpty {
                        if parts.count > 1, let exprStr = stringValue(parts[1]), !exprStr.isEmpty {
                            emit("    \(kw) expression \(exprStr)")
                        } else if let tag = joinStringSequence(parts[0]), !tag.isEmpty {
                            emit("    \(kw) \(tag)")
                        }
                    }
                    return
                }
                if let block = dict["block"] { visit(block) }
                if let entries = dict["entries"] { visit(entries) }
            case .list(let items):
                for item in items { visit(item) }
            default:
                break
            }
        }

        visit(value)
    }

    private static func collectMainMenuScreenNodes(from value: RpycPickleValue, emit: (String) -> Void) {
        var visited = Set<ObjectIdentifier>()

        func visit(_ node: RpycPickleValue) {
            switch node {
            case .object(let obj):
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
                let dict = stateDict(of: obj)
                if obj.className == "renpy.sl2.slast.SLDisplayable" {
                    let dispName = stringValue(dict["name"]) ?? ""
                    if dispName == "add", let posVal = dict["positional"], case .list(let posItems) = posVal,
                       let first = posItems.first, let expr = extractExprString(from: first) {
                        emit("    add \(expr)")
                    }
                    if let kwVal = dict["keyword"], case .list(let kwPairs) = kwVal {
                        for pair in kwPairs {
                            if case .list(let kv) = pair, kv.count >= 2,
                               stringValue(kv[0]) == "background",
                               let expr = extractExprString(from: kv[1]) {
                                emit("    background \(expr)")
                            }
                        }
                    }
                }
                if let children = dict["children"] { visit(children) }
                if let entries = dict["entries"] { visit(entries) }
                if let block = dict["block"] { visit(block) }
            case .list(let items):
                for item in items { visit(item) }
            default:
                break
            }
        }

        visit(value)
    }

    private static func findFirstATLImageExpr(_ value: RpycPickleValue) -> String? {
        var visited = Set<ObjectIdentifier>()

        func visit(_ node: RpycPickleValue) -> String? {
            switch node {
            case .object(let obj):
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return nil }
                let dict = stateDict(of: obj)
                if obj.className == "renpy.atl.RawMultipurpose",
                   let exprs = dict["expressions"], case .list(let list) = exprs {
                    for entry in list {
                        if case .list(let pair) = entry, let first = pair.first,
                           let expr = extractExprString(from: first),
                           expr.contains("\"") || expr.contains("'") {
                            return expr
                        }
                        if let expr = extractExprString(from: entry),
                           expr.contains("\"") || expr.contains("'") {
                            return expr
                        }
                    }
                }
                for key in ["statements", "blocks", "children", "block"] {
                    if let sub = dict[key], let hit = visit(sub) {
                        return hit
                    }
                }
                for item in obj.listItems {
                    if let hit = visit(item) { return hit }
                }
            case .list(let items):
                for item in items {
                    if let hit = visit(item) { return hit }
                }
            default:
                break
            }
            return nil
        }

        return visit(value)
    }

    private static func stateDict(of obj: RpycObject) -> [String: RpycPickleValue] {
        var result: [String: RpycPickleValue] = [:]
        func absorb(_ val: RpycPickleValue) {
            if case .dict(let pairs) = val {
                for (k, v) in pairs {
                    if let ks = stringValue(k) {
                        result[ks] = v
                    }
                }
            }
        }
        if let st = obj.state {
            absorb(st)
            if case .list(let tuple) = st {
                for item in tuple {
                    absorb(item)
                }
            }
        }
        for (k, v) in obj.dictItems {
            if let ks = stringValue(k) {
                result[ks] = v
            }
        }
        return result
    }

    private static func extractPyCodeSource(from value: RpycPickleValue) -> String? {
        switch value {
        case .string(let s):
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        case .object(let obj):
            if obj.className == "renpy.ast.PyExpr" {
                return obj.args.first.flatMap(stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if obj.className == "renpy.ast.PyCode" {
                if let st = obj.state, case .list(let tuple) = st, tuple.count >= 2 {
                    if let expr = extractExprString(from: tuple[1]) {
                        return expr
                    }
                }
                let dict = stateDict(of: obj)
                if let src = dict["source"], let expr = extractExprString(from: src) {
                    return expr
                }
            }
            return obj.args.first.flatMap(stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines)
        default:
            return nil
        }
    }

    private static func extractExprString(from value: RpycPickleValue) -> String? {
        switch value {
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .object(let obj):
            if obj.className == "renpy.ast.PyExpr" || obj.className == "builtins.str" || obj.className == "unicode" {
                return obj.args.first.flatMap(stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return extractPyCodeSource(from: value)
        default:
            return nil
        }
    }

    private static func stringValue(_ value: RpycPickleValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case .string(let s):
            return s
        case .bytes(let d):
            return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
        case .object(let obj):
            if obj.className == "renpy.ast.PyExpr" {
                return obj.args.first.flatMap(stringValue)
            }
            return nil
        default:
            return nil
        }
    }

    private static func joinStringSequence(_ value: RpycPickleValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case .string(let s):
            return s
        case .list(let items):
            let parts = items.compactMap { stringValue($0) }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        default:
            return nil
        }
    }
}

// MARK: - AST-Capable Python Pickle Decoder (Protocols 0-5)

private final class RpycObject: @unchecked Sendable {
    let className: String
    var args: [RpycPickleValue]
    var state: RpycPickleValue?
    var dictItems: [(RpycPickleValue, RpycPickleValue)] = []
    var listItems: [RpycPickleValue] = []

    init(className: String, args: [RpycPickleValue] = []) {
        self.className = className
        self.args = args
    }
}

private enum RpycPickleValue: @unchecked Sendable {
    case none
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case bytes(Data)
    case list([RpycPickleValue])
    case dict([(RpycPickleValue, RpycPickleValue)])
    case object(RpycObject)

    var asString: String? {
        switch self {
        case .string(let s): return s
        case .bytes(let d): return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
        case .object(let o): return o.className
        default: return nil
        }
    }
}

private enum RpycPickleDecoder {
    private static let maxOps = 2_000_000
    private static let maxStackDepth = 50_000
    private static let maxLineBytes = 128 * 1024
    private static let maxScalarBytes = 4 * 1024 * 1024

    static func decode(_ data: Data) throws -> RpycPickleValue {
        var pos = 0
        var ops = 0
        var stack: [RpycPickleValue] = []
        var markPositions: [Int] = []
        var memo: [Int: RpycPickleValue] = [:]

        func need(_ count: Int) throws {
            guard count >= 0, count <= data.count - pos else { throw RPAError.corruptIndex }
        }

        func readByte() throws -> UInt8 {
            try need(1)
            let b = data[data.startIndex + pos]
            pos += 1
            return b
        }

        func readBytes(_ count: Int) throws -> Data {
            guard count >= 0, count <= maxScalarBytes else { throw RPAError.corruptIndex }
            try need(count)
            let start = data.startIndex + pos
            pos += count
            return data.subdata(in: start..<(start + count))
        }

        func readBoundedLength(_ raw: UInt64) throws -> Int {
            guard raw <= UInt64(maxScalarBytes), raw <= UInt64(data.count - pos) else {
                throw RPAError.corruptIndex
            }
            return Int(raw)
        }

        func readLine() throws -> String {
            let absPos = data.startIndex + pos
            let limit = min(data.endIndex, absPos + maxLineBytes)
            guard let nl = data[absPos..<limit].firstIndex(of: 0x0A) else {
                throw RPAError.corruptIndex
            }
            var slice = data[absPos..<nl]
            if slice.last == 0x0D {
                slice = slice.dropLast()
            }
            pos += (nl - absPos) + 1
            return String(decoding: slice, as: UTF8.self)
        }

        func readUInt16LE() throws -> UInt16 {
            let d = try readBytes(2)
            return d.readUInt16LE(at: 0)
        }

        func readUInt32LE() throws -> UInt32 {
            let d = try readBytes(4)
            return d.readUInt32LE(at: 0)
        }

        func readInt32LE() throws -> Int32 {
            Int32(bitPattern: try readUInt32LE())
        }

        func readUInt64LE() throws -> UInt64 {
            let d = try readBytes(8)
            return d.readUInt64LE(at: 0)
        }

        func push(_ val: RpycPickleValue) throws {
            guard stack.count < maxStackDepth else { throw RPAError.corruptIndex }
            stack.append(val)
        }

        func popMarkItems() throws -> [RpycPickleValue] {
            guard let m = markPositions.popLast(), m <= stack.count else {
                throw RPAError.corruptIndex
            }
            let items = Array(stack[m...])
            stack.removeSubrange(m...)
            return items
        }

        func decodeSignedLong(_ bytes: Data) -> Int64 {
            if bytes.isEmpty { return 0 }
            var result: Int64 = 0
            let isNeg = (bytes[bytes.startIndex + bytes.count - 1] & 0x80) != 0
            let limit = min(bytes.count, 8)
            for i in 0..<limit {
                result |= Int64(bytes[bytes.startIndex + i]) << (8 * i)
            }
            if isNeg && limit < 8 {
                for i in limit..<8 {
                    result |= Int64(0xFF) << (8 * i)
                }
            }
            return result
        }

        func unescapePythonString(_ raw: String) -> String {
            var s = raw
            if s.count >= 2 && ((s.hasPrefix("'") && s.hasSuffix("'")) || (s.hasPrefix("\"") && s.hasSuffix("\""))) {
                s = String(s.dropFirst().dropLast())
            }
            guard s.contains("\\") else { return s }
            var out = ""
            out.reserveCapacity(s.count)
            var idx = s.startIndex
            while idx < s.endIndex {
                let ch = s[idx]
                if ch == "\\", s.index(after: idx) < s.endIndex {
                    let next = s.index(after: idx)
                    switch s[next] {
                    case "\\": out.append("\\"); idx = s.index(after: next)
                    case "'": out.append("'"); idx = s.index(after: next)
                    case "\"": out.append("\""); idx = s.index(after: next)
                    case "n": out.append("\n"); idx = s.index(after: next)
                    case "r": out.append("\r"); idx = s.index(after: next)
                    case "t": out.append("\t"); idx = s.index(after: next)
                    case "x":
                        let hStart = s.index(after: next)
                        if let hEnd = s.index(hStart, offsetBy: 2, limitedBy: s.endIndex),
                           let v = UInt32(s[hStart..<hEnd], radix: 16),
                           let scalar = UnicodeScalar(v) {
                            out.append(Character(scalar))
                            idx = hEnd
                        } else {
                            out.append(ch); idx = next
                        }
                    case "u":
                        let hStart = s.index(after: next)
                        if let hEnd = s.index(hStart, offsetBy: 4, limitedBy: s.endIndex),
                           let v = UInt32(s[hStart..<hEnd], radix: 16),
                           let scalar = UnicodeScalar(v) {
                            out.append(Character(scalar))
                            idx = hEnd
                        } else {
                            out.append(ch); idx = next
                        }
                    default:
                        out.append(s[next]); idx = s.index(after: next)
                    }
                } else {
                    out.append(ch)
                    idx = s.index(after: idx)
                }
            }
            return out
        }

        while pos < data.count {
            ops += 1
            guard ops <= maxOps else { throw RPAError.corruptIndex }

            let op = try readByte()
            switch op {
            case 0x80: // PROTO
                _ = try readByte()
            case 0x95: // FRAME
                _ = try readUInt64LE()
            case 0x2E: // STOP
                guard let top = stack.last else { throw RPAError.corruptIndex }
                return top
            case 0x28: // MARK
                markPositions.append(stack.count)
            case 0x4E: // NONE
                try push(.none)
            case 0x88: // NEWTRUE
                try push(.bool(true))
            case 0x89: // NEWFALSE
                try push(.bool(false))
            case 0x4B: // BININT1
                try push(.int(Int64(try readByte())))
            case 0x4D: // BININT2
                try push(.int(Int64(try readUInt16LE())))
            case 0x4A: // BININT
                try push(.int(Int64(try readInt32LE())))
            case 0x8A: // LONG1
                let len = Int(try readByte())
                try push(.int(decodeSignedLong(try readBytes(len))))
            case 0x8B: // LONG4
                let rawLen = try readInt32LE()
                guard rawLen >= 0 else { throw RPAError.corruptIndex }
                try push(.int(decodeSignedLong(try readBytes(try readBoundedLength(UInt64(rawLen))))))
            case 0x49: // INT
                let line = try readLine()
                if line == "01" { try push(.bool(true)) }
                else if line == "00" { try push(.bool(false)) }
                else { try push(.int(Int64(line) ?? 0)) }
            case 0x4C: // LONG
                var line = try readLine()
                if line.hasSuffix("L") { line.removeLast() }
                try push(.int(Int64(line) ?? 0))
            case 0x47: // BINFLOAT (big-endian IEEE 754)
                let d = try readBytes(8)
                var bits: UInt64 = 0
                for b in d { bits = (bits << 8) | UInt64(b) }
                try push(.double(Double(bitPattern: bits)))
            case 0x46: // FLOAT
                try push(.double(Double(try readLine()) ?? 0))
            case 0x58: // BINUNICODE
                let len = try readBoundedLength(UInt64(try readUInt32LE()))
                try push(.string(String(decoding: try readBytes(len), as: UTF8.self)))
            case 0x8C: // SHORT_BINUNICODE
                let len = Int(try readByte())
                try push(.string(String(decoding: try readBytes(len), as: UTF8.self)))
            case 0x8D: // BINUNICODE8
                let len = try readBoundedLength(try readUInt64LE())
                try push(.string(String(decoding: try readBytes(len), as: UTF8.self)))
            case 0x54: // BINSTRING
                let rawLen = try readInt32LE()
                guard rawLen >= 0 else { throw RPAError.corruptIndex }
                try push(.bytes(try readBytes(try readBoundedLength(UInt64(rawLen)))))
            case 0x55: // SHORT_BINSTRING
                try push(.bytes(try readBytes(Int(try readByte()))))
            case 0x42: // BINBYTES
                try push(.bytes(try readBytes(try readBoundedLength(UInt64(try readUInt32LE())))))
            case 0x43: // SHORT_BINBYTES
                try push(.bytes(try readBytes(Int(try readByte()))))
            case 0x8E, 0x96: // BINBYTES8, BYTEARRAY8
                try push(.bytes(try readBytes(try readBoundedLength(try readUInt64LE()))))
            case 0x53: // STRING
                try push(.string(unescapePythonString(try readLine())))
            case 0x56: // UNICODE
                try push(.string(unescapePythonString(try readLine())))
            case 0x7D: // EMPTY_DICT
                try push(.dict([]))
            case 0x64: // DICT
                let items = try popMarkItems()
                guard items.count % 2 == 0 else { throw RPAError.corruptIndex }
                var pairs: [(RpycPickleValue, RpycPickleValue)] = []
                pairs.reserveCapacity(items.count / 2)
                for idx in stride(from: 0, to: items.count, by: 2) {
                    pairs.append((items[idx], items[idx + 1]))
                }
                try push(.dict(pairs))
            case 0x73: // SETITEM
                guard stack.count >= 3 else { throw RPAError.corruptIndex }
                let val = stack.removeLast()
                let key = stack.removeLast()
                let target = stack.removeLast()
                switch target {
                case .dict(var pairs):
                    pairs.append((key, val))
                    try push(.dict(pairs))
                case .object(let obj):
                    obj.dictItems.append((key, val))
                    try push(.object(obj))
                default:
                    try push(target)
                }
            case 0x75: // SETITEMS
                let items = try popMarkItems()
                guard items.count % 2 == 0, !stack.isEmpty else { throw RPAError.corruptIndex }
                let target = stack.removeLast()
                switch target {
                case .dict(var pairs):
                    for idx in stride(from: 0, to: items.count, by: 2) {
                        pairs.append((items[idx], items[idx + 1]))
                    }
                    try push(.dict(pairs))
                case .object(let obj):
                    for idx in stride(from: 0, to: items.count, by: 2) {
                        obj.dictItems.append((items[idx], items[idx + 1]))
                    }
                    try push(.object(obj))
                default:
                    try push(target)
                }
            case 0x5D, 0x29: // EMPTY_LIST, EMPTY_TUPLE
                try push(.list([]))
            case 0x8F: // EMPTY_SET
                try push(.list([]))
            case 0x90: // ADDITEMS
                let items = try popMarkItems()
                guard !stack.isEmpty else { throw RPAError.corruptIndex }
                let target = stack.removeLast()
                if case .list(var arr) = target {
                    arr.append(contentsOf: items)
                    try push(.list(arr))
                } else {
                    try push(target)
                }
            case 0x91: // FROZENSET
                try push(.list(try popMarkItems()))
            case 0x85: // TUPLE1
                guard let a = stack.popLast() else { throw RPAError.corruptIndex }
                try push(.list([a]))
            case 0x86: // TUPLE2
                guard stack.count >= 2 else { throw RPAError.corruptIndex }
                let b = stack.removeLast()
                let a = stack.removeLast()
                try push(.list([a, b]))
            case 0x87: // TUPLE3
                guard stack.count >= 3 else { throw RPAError.corruptIndex }
                let c = stack.removeLast()
                let b = stack.removeLast()
                let a = stack.removeLast()
                try push(.list([a, b, c]))
            case 0x74, 0x6C: // TUPLE, LIST
                try push(.list(try popMarkItems()))
            case 0x61: // APPEND
                guard stack.count >= 2 else { throw RPAError.corruptIndex }
                let item = stack.removeLast()
                let target = stack.removeLast()
                switch target {
                case .list(var arr):
                    arr.append(item)
                    try push(.list(arr))
                case .object(let obj):
                    obj.listItems.append(item)
                    try push(.object(obj))
                default:
                    try push(target)
                }
            case 0x65: // APPENDS
                let items = try popMarkItems()
                guard !stack.isEmpty else { throw RPAError.corruptIndex }
                let target = stack.removeLast()
                switch target {
                case .list(var arr):
                    arr.append(contentsOf: items)
                    try push(.list(arr))
                case .object(let obj):
                    obj.listItems.append(contentsOf: items)
                    try push(.object(obj))
                default:
                    try push(target)
                }
            case 0x63: // GLOBAL
                let mod = try readLine()
                let name = try readLine()
                try push(.object(RpycObject(className: "\(mod).\(name)")))
            case 0x93: // STACK_GLOBAL
                guard stack.count >= 2 else { throw RPAError.corruptIndex }
                let name = stack.removeLast().asString ?? ""
                let mod = stack.removeLast().asString ?? ""
                try push(.object(RpycObject(className: "\(mod).\(name)")))
            case 0x81: // NEWOBJ
                guard stack.count >= 2 else { throw RPAError.corruptIndex }
                let argsVal = stack.removeLast()
                let clsVal = stack.removeLast()
                let args: [RpycPickleValue]
                if case .list(let a) = argsVal { args = a } else { args = [argsVal] }
                try push(.object(RpycObject(className: clsVal.asString ?? "", args: args)))
            case 0x92: // NEWOBJ_EX
                guard stack.count >= 3 else { throw RPAError.corruptIndex }
                _ = stack.removeLast() // kwargs
                let argsVal = stack.removeLast()
                let clsVal = stack.removeLast()
                let args: [RpycPickleValue]
                if case .list(let a) = argsVal { args = a } else { args = [argsVal] }
                try push(.object(RpycObject(className: clsVal.asString ?? "", args: args)))
            case 0x52: // REDUCE
                guard stack.count >= 2 else { throw RPAError.corruptIndex }
                let argsVal = stack.removeLast()
                let funcVal = stack.removeLast()
                let args: [RpycPickleValue]
                if case .list(let a) = argsVal { args = a } else { args = [argsVal] }
                try push(.object(RpycObject(className: funcVal.asString ?? "", args: args)))
            case 0x62: // BUILD
                guard stack.count >= 2 else { throw RPAError.corruptIndex }
                let st = stack.removeLast()
                let inst = stack.last!
                if case .object(let obj) = inst {
                    obj.state = st
                }
            case 0x69: // INST
                let mod = try readLine()
                let name = try readLine()
                let args = try popMarkItems()
                try push(.object(RpycObject(className: "\(mod).\(name)", args: args)))
            case 0x6F: // OBJ
                let items = try popMarkItems()
                let clsName = items.first?.asString ?? ""
                let args = items.count > 1 ? Array(items.dropFirst()) : []
                try push(.object(RpycObject(className: clsName, args: args)))
            case 0x82: // EXT1
                let code = try readByte()
                try push(.object(RpycObject(className: "ext:\(code)")))
            case 0x83: // EXT2
                let code = try readUInt16LE()
                try push(.object(RpycObject(className: "ext:\(code)")))
            case 0x84: // EXT4
                let code = try readInt32LE()
                try push(.object(RpycObject(className: "ext:\(code)")))
            case 0x50: // PERSID
                _ = try readLine()
                try push(.none)
            case 0x51: // BINPERSID
                guard !stack.isEmpty else { throw RPAError.corruptIndex }
                _ = stack.removeLast()
                try push(.none)
            case 0x71: // BINPUT
                let idx = Int(try readByte())
                if let top = stack.last { memo[idx] = top }
            case 0x72: // LONG_BINPUT
                let idx = Int(try readUInt32LE())
                if let top = stack.last { memo[idx] = top }
            case 0x94: // MEMOIZE
                if let top = stack.last { memo[memo.count] = top }
            case 0x68: // BINGET
                let idx = Int(try readByte())
                try push(memo[idx] ?? .none)
            case 0x6A: // LONG_BINGET
                let idx = Int(try readUInt32LE())
                try push(memo[idx] ?? .none)
            case 0x70: // PUT
                if let idx = Int(try readLine()), let top = stack.last { memo[idx] = top }
            case 0x67: // GET
                let idx = Int(try readLine()) ?? -1
                try push(memo[idx] ?? .none)
            case 0x30: // POP
                _ = stack.popLast()
            case 0x31: // POP_MARK
                _ = try popMarkItems()
            case 0x32: // DUP
                guard let top = stack.last else { throw RPAError.corruptIndex }
                try push(top)
            default:
                throw RPAError.corruptIndex
            }
        }
        throw RPAError.corruptIndex
    }
}
