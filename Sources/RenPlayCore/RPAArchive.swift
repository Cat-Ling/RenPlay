// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum RPAError: Error, LocalizedError, Sendable {
    case invalidHeader
    case unsupportedVersion(String)
    case corruptIndex
    case entryNotFound(String)
    case readOutOfBounds

    public var errorDescription: String? {
        switch self {
        case .invalidHeader:
            return "Invalid RPA archive header"
        case .unsupportedVersion(let ver):
            return "Unsupported RPA archive version: \(ver)"
        case .corruptIndex:
            return "Failed to parse RPA archive index"
        case .entryNotFound(let path):
            return "Entry not found in RPA archive: \(path)"
        case .readOutOfBounds:
            return "RPA entry offset exceeds file length"
        }
    }
}

public struct RPAIndexEntry: Sendable, Equatable, Hashable {
    public let offset: UInt64
    public let length: UInt64
    public let prefix: Data

    public init(offset: UInt64, length: UInt64, prefix: Data = Data()) {
        self.offset = offset
        self.length = length
        self.prefix = prefix
    }
}

public final class RPAArchive: @unchecked Sendable {
    public static let maxHeaderBytes: UInt64 = 1024
    public static let maxIndexBytes: Int = 256 * 1024 * 1024
    public static let maxFileCount: Int = 500_000
    public static let maxTotalChunks: Int = 1_000_000
    public static let maxPrefixBytes: Int = 64 * 1024 * 1024
    private static let alt1ExtraKey: UInt64 = 0xDABE8DF0

    public let fileURL: URL
    public let fileSize: UInt64
    public let version: String
    public let entries: [String: [RPAIndexEntry]]

    public init(fileURL: URL) throws {
        self.fileURL = fileURL
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        let endOffset = try handle.seekToEnd()
        self.fileSize = endOffset

        let parsed = try Self.parseIndex(fileSize: endOffset) { offset, count in
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: count) ?? Data()
        }
        self.version = parsed.version
        self.entries = parsed.entries
    }

    private static func parseHexUInt64(_ token: Substring) -> UInt64? {
        var s = token
        if s.hasPrefix("0x") || s.hasPrefix("0X") {
            s = s.dropFirst(2)
        }
        guard !s.isEmpty else { return nil }
        return UInt64(s, radix: 16)
    }

    private static func parseXORKeys(_ tokens: ArraySlice<Substring>) -> UInt64? {
        guard !tokens.isEmpty else { return nil }
        var key: UInt64 = 0
        for tok in tokens {
            guard let part = parseHexUInt64(tok) else { return nil }
            key ^= part
        }
        return key
    }

    public static func parseIndex(
        fileSize: UInt64,
        readSlice: (UInt64, Int) throws -> Data
    ) throws -> (version: String, entries: [String: [RPAIndexEntry]]) {
        guard fileSize >= 16 else {
            throw RPAError.invalidHeader
        }
        let headerCount = Int(min(maxHeaderBytes, fileSize))
        let headerData = try readSlice(0, headerCount)

        // Distinguish binary sealed RPA-4.0 headers (no newline in 24-byte header) cleanly.
        if headerData.count >= 24,
           headerData.starts(with: Data("RPA-4.0 ".utf8)),
           headerData.firstIndex(of: 0x0A) == nil {
            throw RPAError.unsupportedVersion("RPA-4.0-sealed")
        }

        guard let newlineIdx = headerData.firstIndex(of: 0x0A) else {
            throw RPAError.invalidHeader
        }
        let headerLen = UInt64(newlineIdx + 1)
        var lineSlice = headerData.prefix(upTo: newlineIdx)
        if lineSlice.last == 0x0D {
            lineSlice = lineSlice.dropLast()
        }
        guard let headerLine = String(data: lineSlice, encoding: .utf8) else {
            throw RPAError.invalidHeader
        }

        let parts = headerLine.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard !parts.isEmpty else {
            throw RPAError.invalidHeader
        }

        let ver = String(parts[0])
        let indexOffset: UInt64
        let key: UInt64

        switch ver {
        case "RPA-2.0":
            guard parts.count >= 2,
                  let off = parseHexUInt64(parts[1]) else {
                throw RPAError.invalidHeader
            }
            indexOffset = off
            key = 0
        case "RPA-3.0", "RPA-4.0":
            guard parts.count >= 3,
                  let off = parseHexUInt64(parts[1]),
                  let k = parseXORKeys(parts[2...]) else {
                throw RPAError.invalidHeader
            }
            indexOffset = off
            key = k
        case "RPA-3.2":
            // 3-field RPA-3.2 (unrpa format) stores key in parts[2]; 4+-field stores keys in parts[3...].
            guard parts.count >= 3,
                  let off = parseHexUInt64(parts[1]) else {
                throw RPAError.invalidHeader
            }
            let keySlice = parts.count >= 4 ? parts[3...] : parts[2...]
            guard let k = parseXORKeys(keySlice) else {
                throw RPAError.invalidHeader
            }
            indexOffset = off
            key = k
        case "ALT-1.0":
            guard parts.count == 3,
                  let rawKey = parseHexUInt64(parts[1]),
                  let off = parseHexUInt64(parts[2]) else {
                throw RPAError.invalidHeader
            }
            key = rawKey ^ alt1ExtraKey
            indexOffset = off
        default:
            throw RPAError.unsupportedVersion(ver)
        }

        guard indexOffset >= headerLen, indexOffset < fileSize else {
            throw RPAError.corruptIndex
        }
        let indexByteCount = fileSize - indexOffset
        guard indexByteCount > 0, indexByteCount <= UInt64(maxIndexBytes) else {
            throw RPAError.corruptIndex
        }
        let compressedIndex = try readSlice(indexOffset, Int(indexByteCount))
        guard !compressedIndex.isEmpty else {
            throw RPAError.corruptIndex
        }

        let rawPickle = try ZlibCodec.inflate(compressedIndex, rawDeflate: false, maxOutputBytes: maxIndexBytes)
        let decoded = try PickleDecoder.decode(rawPickle)
        guard case .dict(let pairs) = decoded, pairs.count <= maxFileCount else {
            throw RPAError.corruptIndex
        }

        var map: [String: [RPAIndexEntry]] = [:]
        map.reserveCapacity(pairs.count)
        var totalChunks = 0

        for (kVal, vVal) in pairs {
            guard let name = kVal.asString,
                  case .list(let segments) = vVal else {
                continue
            }
            var parsedSegments: [RPAIndexEntry] = []
            parsedSegments.reserveCapacity(segments.count)
            for seg in segments {
                totalChunks += 1
                guard totalChunks <= maxTotalChunks else {
                    throw RPAError.corruptIndex
                }
                guard case .list(let fields) = seg, fields.count >= 2,
                      let rawOff = fields[0].asUInt64,
                      let rawLen = fields[1].asUInt64 else {
                    continue
                }
                let prefixData: Data
                if fields.count >= 3 {
                    prefixData = fields[2].asData ?? Data()
                } else {
                    prefixData = Data()
                }
                guard prefixData.count <= maxPrefixBytes else {
                    throw RPAError.corruptIndex
                }
                let decOff = rawOff ^ key
                let decLen = rawLen ^ key
                guard UInt64(prefixData.count) <= decLen else {
                    throw RPAError.corruptIndex
                }
                let bodyLen = decLen - UInt64(prefixData.count)
                if bodyLen > 0 {
                    guard decOff <= fileSize, bodyLen <= fileSize - decOff else {
                        throw RPAError.readOutOfBounds
                    }
                }
                parsedSegments.append(
                    RPAIndexEntry(
                        offset: decOff,
                        length: decLen,
                        prefix: prefixData
                    )
                )
            }
            if !parsedSegments.isEmpty {
                map[name] = parsedSegments
            }
        }
        return (ver, map)
    }

    public static func assembleEntry(
        segments: [RPAIndexEntry],
        fileSize: UInt64,
        readSlice: (UInt64, Int) throws -> Data
    ) throws -> Data {
        var output = Data()
        for seg in segments {
            guard UInt64(seg.prefix.count) <= seg.length else {
                throw RPAError.corruptIndex
            }
            output.append(seg.prefix)
            let bodyLen = seg.length - UInt64(seg.prefix.count)
            if bodyLen > 0 {
                guard bodyLen <= UInt64(Int.max),
                      seg.offset <= fileSize,
                      bodyLen <= fileSize - seg.offset else {
                    throw RPAError.readOutOfBounds
                }
                let chunk = try readSlice(seg.offset, Int(bodyLen))
                guard UInt64(chunk.count) == bodyLen else {
                    throw RPAError.readOutOfBounds
                }
                output.append(chunk)
            }
        }
        return output
    }

    public func listEntries() -> [String] {
        entries.keys.sorted()
    }

    public func entryTotalSize(_ path: String) -> UInt64? {
        guard let segments = entries[path] else { return nil }
        var total: UInt64 = 0
        for seg in segments {
            let (sum, ovf) = total.addingReportingOverflow(seg.length)
            total = ovf ? UInt64.max : sum
        }
        return total
    }

    public static func readRange(
        segments: [RPAIndexEntry],
        offset: UInt64,
        count: Int,
        readSlice: (UInt64, Int) throws -> Data
    ) throws -> Data {
        guard count > 0 else { return Data() }
        let targetStart = offset
        let (rawEnd, ovf) = offset.addingReportingOverflow(UInt64(count))
        let targetEnd = ovf ? UInt64.max : rawEnd

        var output = Data()
        output.reserveCapacity(min(count, 256 * 1024))
        var curVirtualOffset: UInt64 = 0

        for seg in segments {
            guard UInt64(seg.prefix.count) <= seg.length else {
                throw RPAError.corruptIndex
            }
            let prefixLen = UInt64(seg.prefix.count)
            if prefixLen > 0 {
                let pStart = curVirtualOffset
                let (pEndRaw, pOvf) = pStart.addingReportingOverflow(prefixLen)
                let pEnd = pOvf ? UInt64.max : pEndRaw
                let ovStart = max(pStart, targetStart)
                let ovEnd = min(pEnd, targetEnd)
                if ovEnd > ovStart {
                    let sIdx = Int(ovStart - pStart)
                    let eIdx = Int(ovEnd - pStart)
                    output.append(seg.prefix.subdata(in: sIdx..<eIdx))
                }
                curVirtualOffset = pEnd
            }

            let bodyLen = seg.length - prefixLen
            if bodyLen > 0 {
                let bStart = curVirtualOffset
                let (bEndRaw, bOvf) = bStart.addingReportingOverflow(bodyLen)
                let bEnd = bOvf ? UInt64.max : bEndRaw
                let ovStart = max(bStart, targetStart)
                let ovEnd = min(bEnd, targetEnd)
                if ovEnd > ovStart {
                    let readOff = seg.offset + (ovStart - bStart)
                    let want = Int(ovEnd - ovStart)
                    let chunk = try readSlice(readOff, want)
                    output.append(chunk)
                    if chunk.count < want {
                        break
                    }
                }
                curVirtualOffset = bEnd
            }

            if curVirtualOffset >= targetEnd {
                break
            }
        }
        return output
    }

    public func readEntryRange(_ path: String, offset: UInt64, count: Int) throws -> Data {
        guard let segments = entries[path] else {
            throw RPAError.entryNotFound(path)
        }
        guard count > 0 else { return Data() }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        return try Self.readRange(segments: segments, offset: offset, count: count) { sliceOffset, sliceCount in
            try handle.seek(toOffset: sliceOffset)
            return try handle.read(upToCount: sliceCount) ?? Data()
        }
    }

    public func readEntry(_ path: String) throws -> Data {
        guard let segments = entries[path] else {
            throw RPAError.entryNotFound(path)
        }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        let fileEnd = try handle.seekToEnd()
        return try Self.assembleEntry(segments: segments, fileSize: fileEnd) { offset, count in
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: count) ?? Data()
        }
    }
}

// Focused Python Pickle decoder (protocols 0-5) covering RPA archive indexes.
enum PickleValue: Sendable {
    case none
    case bool(Bool)
    case int(Int64)
    case string(String)
    case bytes(Data)
    case list([PickleValue])
    case dict([(PickleValue, PickleValue)])

    var asString: String? {
        switch self {
        case .string(let s): return s
        case .bytes(let d): return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
        default: return nil
        }
    }

    var asUInt64: UInt64? {
        if case .int(let v) = self, v >= 0 {
            return UInt64(v)
        }
        return nil
    }

    var asData: Data? {
        switch self {
        case .bytes(let d): return d
        case .string(let s): return Data(s.utf8)
        default: return nil
        }
    }
}

enum PickleDecoder {
    private static let maxOps = 20_000_000
    private static let maxStackDepth = 100_000
    private static let maxLineBytes = 64 * 1024
    private static let maxScalarBytes = RPAArchive.maxPrefixBytes

    static func decode(_ data: Data) throws -> PickleValue {
        var pos = 0
        var ops = 0
        var stack: [PickleValue] = []
        var markPositions: [Int] = []
        var memo: [Int: PickleValue] = [:]

        func need(_ count: Int) throws {
            guard count >= 0, count <= data.count - pos else { throw RPAError.corruptIndex }
        }

        func readByte() throws -> UInt8 {
            try need(1)
            let b = data[pos]
            pos += 1
            return b
        }

        func readBytes(_ count: Int) throws -> Data {
            guard count >= 0, count <= maxScalarBytes else { throw RPAError.corruptIndex }
            try need(count)
            let sub = data.subdata(in: pos..<(pos + count))
            pos += count
            return sub
        }

        func readBoundedLength(_ raw: UInt64) throws -> Int {
            guard raw <= UInt64(maxScalarBytes), raw <= UInt64(data.count - pos) else {
                throw RPAError.corruptIndex
            }
            return Int(raw)
        }

        func readLine() throws -> String {
            let limit = min(data.count, pos + maxLineBytes)
            guard let nl = data[pos..<limit].firstIndex(of: 0x0A) else {
                throw RPAError.corruptIndex
            }
            var slice = data[pos..<nl]
            if slice.last == 0x0D {
                slice = slice.dropLast()
            }
            pos = nl + 1
            return String(data: slice, encoding: .utf8) ?? String(decoding: slice, as: UTF8.self)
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

        func push(_ val: PickleValue) throws {
            guard stack.count < maxStackDepth else { throw RPAError.corruptIndex }
            stack.append(val)
        }

        func popMarkItems() throws -> [PickleValue] {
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
            let isNeg = (bytes[bytes.count - 1] & 0x80) != 0
            let limit = min(bytes.count, 8)
            for i in 0..<limit {
                result |= Int64(bytes[i]) << (8 * i)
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
            if (s.hasPrefix("'") && s.hasSuffix("'")) || (s.hasPrefix("\"") && s.hasSuffix("\"")) {
                if s.count >= 2 {
                    s = String(s.dropFirst().dropLast())
                }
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
            case 0x2E: // STOP '.'
                guard let top = stack.last else { throw RPAError.corruptIndex }
                return top
            case 0x28: // MARK '('
                markPositions.append(stack.count)
            case 0x4E: // NONE 'N'
                try push(.none)
            case 0x88: // NEWTRUE
                try push(.bool(true))
            case 0x89: // NEWFALSE
                try push(.bool(false))
            case 0x4B: // BININT1 'K'
                try push(.int(Int64(try readByte())))
            case 0x4D: // BININT2 'M'
                let d = try readBytes(2)
                try push(.int(Int64(d.readUInt16LE(at: 0))))
            case 0x4A: // BININT 'J'
                try push(.int(Int64(try readInt32LE())))
            case 0x8A: // LONG1
                let len = Int(try readByte())
                try push(.int(decodeSignedLong(try readBytes(len))))
            case 0x8B: // LONG4
                let rawLen = try readInt32LE()
                guard rawLen >= 0 else { throw RPAError.corruptIndex }
                let len = try readBoundedLength(UInt64(rawLen))
                try push(.int(decodeSignedLong(try readBytes(len))))
            case 0x49: // INT 'I'
                let line = try readLine()
                if line == "01" { try push(.bool(true)) }
                else if line == "00" { try push(.bool(false)) }
                else if let v = Int64(line) { try push(.int(v)) }
                else { throw RPAError.corruptIndex }
            case 0x4C: // LONG 'L'
                var line = try readLine()
                if line.hasSuffix("L") { line.removeLast() }
                guard let v = Int64(line) else { throw RPAError.corruptIndex }
                try push(.int(v))
            case 0x58: // BINUNICODE 'X'
                let len = try readBoundedLength(UInt64(try readUInt32LE()))
                let d = try readBytes(len)
                try push(.string(String(decoding: d, as: UTF8.self)))
            case 0x8C: // SHORT_BINUNICODE
                let len = Int(try readByte())
                let d = try readBytes(len)
                try push(.string(String(decoding: d, as: UTF8.self)))
            case 0x8D: // BINUNICODE8
                let len = try readBoundedLength(try readUInt64LE())
                let d = try readBytes(len)
                try push(.string(String(decoding: d, as: UTF8.self)))
            case 0x54: // BINSTRING 'T'
                let rawLen = try readInt32LE()
                guard rawLen >= 0 else { throw RPAError.corruptIndex }
                let len = try readBoundedLength(UInt64(rawLen))
                try push(.bytes(try readBytes(len)))
            case 0x55: // SHORT_BINSTRING 'U'
                let len = Int(try readByte())
                try push(.bytes(try readBytes(len)))
            case 0x42: // BINBYTES 'B'
                let len = try readBoundedLength(UInt64(try readUInt32LE()))
                try push(.bytes(try readBytes(len)))
            case 0x43: // SHORT_BINBYTES 'C'
                let len = Int(try readByte())
                try push(.bytes(try readBytes(len)))
            case 0x8E, 0x96: // BINBYTES8, BYTEARRAY8 (proto 5)
                let len = try readBoundedLength(try readUInt64LE())
                try push(.bytes(try readBytes(len)))
            case 0x53: // STRING 'S'
                try push(.string(unescapePythonString(try readLine())))
            case 0x56: // UNICODE 'V'
                try push(.string(unescapePythonString(try readLine())))
            case 0x7D: // EMPTY_DICT '}'
                try push(.dict([]))
            case 0x64: // DICT 'd'
                let items = try popMarkItems()
                guard items.count % 2 == 0 else { throw RPAError.corruptIndex }
                var pairs: [(PickleValue, PickleValue)] = []
                pairs.reserveCapacity(items.count / 2)
                for idx in stride(from: 0, to: items.count, by: 2) {
                    pairs.append((items[idx], items[idx + 1]))
                }
                try push(.dict(pairs))
            case 0x73: // SETITEM 's'
                guard stack.count >= 3 else { throw RPAError.corruptIndex }
                let val = stack.removeLast()
                let key = stack.removeLast()
                guard case .dict(var pairs) = stack.removeLast() else { throw RPAError.corruptIndex }
                pairs.append((key, val))
                try push(.dict(pairs))
            case 0x75: // SETITEMS 'u'
                let items = try popMarkItems()
                guard items.count % 2 == 0, !stack.isEmpty,
                      case .dict(var pairs) = stack.removeLast() else {
                    throw RPAError.corruptIndex
                }
                for idx in stride(from: 0, to: items.count, by: 2) {
                    pairs.append((items[idx], items[idx + 1]))
                }
                try push(.dict(pairs))
            case 0x5D: // EMPTY_LIST ']'
                try push(.list([]))
            case 0x29: // EMPTY_TUPLE ')'
                try push(.list([]))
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
            case 0x74, 0x6C: // TUPLE 't' / LIST 'l'
                let items = try popMarkItems()
                try push(.list(items))
            case 0x61: // APPEND 'a'
                guard stack.count >= 2 else { throw RPAError.corruptIndex }
                let item = stack.removeLast()
                guard case .list(var arr) = stack.removeLast() else { throw RPAError.corruptIndex }
                arr.append(item)
                try push(.list(arr))
            case 0x65: // APPENDS 'e'
                let items = try popMarkItems()
                guard !stack.isEmpty, case .list(var arr) = stack.removeLast() else {
                    throw RPAError.corruptIndex
                }
                arr.append(contentsOf: items)
                try push(.list(arr))
            case 0x71: // BINPUT 'q'
                let idx = Int(try readByte())
                if let top = stack.last { memo[idx] = top }
            case 0x72: // LONG_BINPUT 'r'
                let idx = Int(try readUInt32LE())
                if let top = stack.last { memo[idx] = top }
            case 0x94: // MEMOIZE
                if let top = stack.last { memo[memo.count] = top }
            case 0x68: // BINGET 'h'
                let idx = Int(try readByte())
                guard let val = memo[idx] else { throw RPAError.corruptIndex }
                try push(val)
            case 0x6A: // LONG_BINGET 'j'
                let idx = Int(try readUInt32LE())
                guard let val = memo[idx] else { throw RPAError.corruptIndex }
                try push(val)
            case 0x70: // PUT 'p'
                let idx = Int(try readLine()) ?? -1
                if idx >= 0, let top = stack.last { memo[idx] = top }
            case 0x67: // GET 'g'
                guard let idx = Int(try readLine()), let val = memo[idx] else { throw RPAError.corruptIndex }
                try push(val)
            case 0x30: // POP '0'
                _ = stack.popLast()
            case 0x32: // DUP '2'
                guard let top = stack.last else { throw RPAError.corruptIndex }
                try push(top)
            default:
                throw RPAError.corruptIndex
            }
        }
        throw RPAError.corruptIndex
    }
}
