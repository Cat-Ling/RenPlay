// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import CSMB2
import Foundation
import Testing
@testable import RenPlayCore

private func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("renplay-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func buildRPA30Archive(entries: [(name: String, content: Data)], key: UInt32 = 0x1234_5678) throws -> Data {
    var body = Data("RPA-3.0 0000000000000000 00000000\n".utf8)
    let headerLen = body.count

    var pickle = Data([0x80, 0x02, 0x7D]) // PROTO 2, EMPTY_DICT
    for item in entries {
        let off = UInt64(body.count) ^ UInt64(key)
        let len = UInt64(item.content.count) ^ UInt64(key)
        body.append(item.content)

        // Key: BINUNICODE
        let nameBytes = Data(item.name.utf8)
        pickle.append(0x58)
        pickle.appendUInt32LE(UInt32(nameBytes.count))
        pickle.append(nameBytes)

        // Value: [(off, len, b"")]
        pickle.append(0x5D) // EMPTY_LIST
        pickle.append(0x28) // MARK
        // INT/LONG off
        pickle.append(0x8A) // LONG1
        pickle.append(8)
        var offLE = off.littleEndian
        withUnsafeBytes(of: &offLE) { pickle.append(contentsOf: $0) }
        // LONG1 len
        pickle.append(0x8A)
        pickle.append(8)
        var lenLE = len.littleEndian
        withUnsafeBytes(of: &lenLE) { pickle.append(contentsOf: $0) }
        // SHORT_BINBYTES ""
        pickle.append(0x43)
        pickle.append(0)
        pickle.append(0x87) // TUPLE3
        pickle.append(0x61) // APPEND
        pickle.append(0x73) // SETITEM
    }
    pickle.append(0x2E) // STOP

    let indexOffset = UInt64(body.count)
    let compressedIndex = try ZlibCodec.deflate(pickle, rawDeflate: false)
    body.append(compressedIndex)

    let headerStr = String(format: "RPA-3.0 %016llx %08x\n", indexOffset, key)
    precondition(headerStr.utf8.count == headerLen)
    body.replaceSubrange(0..<headerLen, with: Data(headerStr.utf8))
    return body
}

@Suite("EngineDetector & EngineSelector Tests")
struct EngineDetectorTests {
    @Test("Detects vc_version.py and script_version.txt accurately")
    func detectVcVersionAndScriptVersion() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let renpyDir = dir.appendingPathComponent("renpy", isDirectory: true)
        try FileManager.default.createDirectory(at: renpyDir, withIntermediateDirectories: true)
        try "version_tuple = (8, 3, 7, 25031702)\n".write(
            to: renpyDir.appendingPathComponent("vc_version.py"),
            atomically: true,
            encoding: .utf8
        )

        let detected = RenPyVersionDetector.detectVersion(in: dir)
        #expect(detected?.version == SemVer(major: 8, minor: 3, patch: 7))
        #expect(detected?.source == .vcVersionPy)

        let dir2 = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir2) }
        try "7.8.7\n".write(
            to: dir2.appendingPathComponent("script_version.txt"),
            atomically: true,
            encoding: .utf8
        )
        let det2 = RenPyVersionDetector.detectVersion(in: dir2)
        #expect(det2?.version == SemVer(major: 7, minor: 8, patch: 7))
        #expect(det2?.source == .scriptVersionTxt)
    }

    @Test("Selects within same major for accurate and latest strategies")
    func selectEngineWithinMajor() {
        let engines = [
            EngineInfo(id: "7.8.7", version: "7.8.7", frameworkName: "renpy7_8_7", pythonVersion: "2.7", sdlVersion: "SDL2", engineArchive: "7.8.7.zip"),
            EngineInfo(id: "8.3.7", version: "8.3.7", frameworkName: "renpy8_3_7", pythonVersion: "3.9", sdlVersion: "SDL2", engineArchive: "8.3.7.zip"),
            EngineInfo(id: "8.4.1", version: "8.4.1", frameworkName: "renpy8_4_1", pythonVersion: "3.12", sdlVersion: "SDL2", engineArchive: "8.4.1.zip"),
            EngineInfo(id: "8.6.2", version: "8.6.2", frameworkName: "renpy8_6_2", pythonVersion: "3.12", sdlVersion: "SDL3", engineArchive: "8.6.2.zip"),
        ]

        let det834 = DetectedVersion(version: SemVer(major: 8, minor: 3, patch: 4), source: .vcVersionPy)
        #expect(EngineSelector.selectEngine(detected: det834, available: engines, strategy: .accurate)?.version == "8.3.7")
        #expect(EngineSelector.selectEngine(detected: det834, available: engines, strategy: .latest)?.version == "8.6.2")

        let det753 = DetectedVersion(version: SemVer(major: 7, minor: 5, patch: 3), source: .scriptVersionTxt)
        #expect(EngineSelector.selectEngine(detected: det753, available: engines, strategy: .accurate)?.version == "7.8.7")
        #expect(EngineSelector.selectEngine(detected: det753, available: engines, strategy: .latest)?.version == "7.8.7")
    }

    @Test("Detects Ren'Py 8.2+ string vc_version.py, nested RPC2 .rpyc, cache filenames, and stored labels")
    func detectModernVcVersionNestedRpycAndCache() throws {
        let dir8 = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir8) }
        let renpyDir = dir8.appendingPathComponent("renpy", isDirectory: true)
        try FileManager.default.createDirectory(at: renpyDir, withIntermediateDirectories: true)
        try """
        branch = 'fix'
        nightly = False
        official = True
        version = '8.3.7.25031702'
        version_name = 'x'
        """.write(to: renpyDir.appendingPathComponent("vc_version.py"), atomically: true, encoding: .utf8)

        let detVc = RenPyVersionDetector.detectVersion(in: dir8)
        #expect(detVc?.version == SemVer(major: 8, minor: 3, patch: 7))
        #expect(detVc?.source == .vcVersionPy)

        func buildRPC2File(pickleProto: UInt8) throws -> Data {
            let compressed = try ZlibCodec.deflate(Data([0x80, pickleProto, 0x4E, 0x2E]), rawDeflate: false)
            var out = Data("RENPY RPC2".utf8)
            let start = UInt32(out.count + 24)
            out.appendUInt32LE(1)
            out.appendUInt32LE(start)
            out.appendUInt32LE(UInt32(compressed.count))
            out.appendUInt32LE(0)
            out.appendUInt32LE(0)
            out.appendUInt32LE(0)
            out.append(compressed)
            return out
        }

        let rpyc7Dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: rpyc7Dir) }
        let nested7 = rpyc7Dir.appendingPathComponent("game/scripts/sub", isDirectory: true)
        try FileManager.default.createDirectory(at: nested7, withIntermediateDirectories: true)
        try buildRPC2File(pickleProto: 0x02).write(to: nested7.appendingPathComponent("intro.rpyc"))
        let detRpyc7 = RenPyVersionDetector.detectVersion(in: rpyc7Dir)
        #expect(detRpyc7?.majorHint == 7)
        #expect(detRpyc7?.source == .rpycHeader)

        for proto: UInt8 in [0x03, 0x04] {
            let rpyc8Dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: rpyc8Dir) }
            let nested8 = rpyc8Dir.appendingPathComponent("game/scripts/sub", isDirectory: true)
            try FileManager.default.createDirectory(at: nested8, withIntermediateDirectories: true)
            try buildRPC2File(pickleProto: proto).write(to: nested8.appendingPathComponent("intro.rpyc"))
            let detRpyc8 = RenPyVersionDetector.detectVersion(in: rpyc8Dir)
            #expect(detRpyc8?.majorHint == 8)
            #expect(detRpyc8?.source == .rpycHeader)
        }

        let cacheDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let gameCache = cacheDir.appendingPathComponent("game/cache", isDirectory: true)
        try FileManager.default.createDirectory(at: gameCache, withIntermediateDirectories: true)
        try Data().write(to: gameCache.appendingPathComponent("bytecode-311.rpyb"))
        let detCache = RenPyVersionDetector.detectVersion(in: cacheDir)
        #expect(detCache?.majorHint == 8)
        #expect(detCache?.source == .cacheFileName)

        #expect(RenPyVersionDetector.majorHint(fromRuntimeEntries: ["py3-windows-x86_64"]) == 8)
        #expect(RenPyVersionDetector.majorHint(fromRuntimeEntries: ["windows-i686"]) == 7)
        #expect(DetectedVersion(storedDescription: "8.x")?.majorHint == 8)
        #expect(DetectedVersion(storedDescription: "7.8.7")?.version == SemVer(major: 7, minor: 8, patch: 7))
    }

    @Test("Disambiguates dual-branch Ren'Py 8.0/8.1 renpy/__init__.py using script_version.txt, lib/, and SMB hints")
    func detectDualBranchRenPyInit() throws {
        let dualInit = """
        if PY2:
            version_tuple = (7, 5, 3, vc_version)
        else:
            version_tuple = (8, 0, 3, vc_version)
        """
        let oldVcVersion = "vc_version = 22090809\nofficial = True\nnightly = False\n"
        let fm = FileManager.default

        func makeBaseGame() throws -> URL {
            let root = try makeTempDirectory()
            let renpyDir = root.appendingPathComponent("renpy", isDirectory: true)
            let gameDir = root.appendingPathComponent("game", isDirectory: true)
            try fm.createDirectory(at: renpyDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: gameDir, withIntermediateDirectories: true)
            try oldVcVersion.write(to: renpyDir.appendingPathComponent("vc_version.py"), atomically: true, encoding: .utf8)
            try dualInit.write(to: renpyDir.appendingPathComponent("__init__.py"), atomically: true, encoding: .utf8)
            return root
        }

        // Case 1: dual-branch __init__.py disambiguated by game/script_version.txt (Ren'Py 8.0.3 dual-branch)
        let c1 = try makeBaseGame()
        defer { try? fm.removeItem(at: c1) }
        try "(8, 0, 3)\n".write(to: c1.appendingPathComponent("game/script_version.txt"), atomically: true, encoding: .utf8)
        let d1 = RenPyVersionDetector.detectVersion(in: c1)
        #expect(d1?.version == SemVer(major: 8, minor: 0, patch: 3))
        #expect(d1?.source == .renpyInitPy)

        // Case 2: lib/py3-* disambiguates dual-branch __init__.py to 8.0.3
        let c2 = try makeBaseGame()
        defer { try? fm.removeItem(at: c2) }
        try fm.createDirectory(at: c2.appendingPathComponent("lib/py3-windows-x86_64", isDirectory: true), withIntermediateDirectories: true)
        let d2 = RenPyVersionDetector.detectVersion(in: c2)
        #expect(d2?.version == SemVer(major: 8, minor: 0, patch: 3))
        #expect(d2?.source == .renpyInitPy)

        // Case 3: SMB .renplay_engine_hint disambiguates dual-branch __init__.py to 8.0.3
        let c3 = try makeBaseGame()
        defer { try? fm.removeItem(at: c3) }
        try "8\n".write(to: c3.appendingPathComponent(RenPyVersionDetector.remoteHintFileName), atomically: true, encoding: .utf8)
        let d3 = RenPyVersionDetector.detectVersion(in: c3)
        #expect(d3?.version == SemVer(major: 8, minor: 0, patch: 3))
        #expect(d3?.source == .renpyInitPy)

        // Case 4: Real Ren'Py 7.5.3 game with lib/py2-* stays 7.5.3
        let c4 = try makeBaseGame()
        defer { try? fm.removeItem(at: c4) }
        try fm.createDirectory(at: c4.appendingPathComponent("lib/py2-windows-x86_64", isDirectory: true), withIntermediateDirectories: true)
        let d4 = RenPyVersionDetector.detectVersion(in: c4)
        #expect(d4?.version == SemVer(major: 7, minor: 5, patch: 3))
        #expect(d4?.source == .renpyInitPy)

        // Case 5: Mixed .rpyc directory containing both protocol 2 and protocol 3 resolves to major 8
        func buildRPC2(proto: UInt8) throws -> Data {
            let compressed = try ZlibCodec.deflate(Data([0x80, proto, 0x4E, 0x2E]), rawDeflate: false)
            var out = Data("RENPY RPC2".utf8)
            let start = UInt32(out.count + 24)
            out.appendUInt32LE(1)
            out.appendUInt32LE(start)
            out.appendUInt32LE(UInt32(compressed.count))
            out.appendUInt32LE(0)
            out.appendUInt32LE(0)
            out.appendUInt32LE(0)
            out.append(compressed)
            return out
        }
        let c5 = try makeTempDirectory()
        defer { try? fm.removeItem(at: c5) }
        let g5 = c5.appendingPathComponent("game", isDirectory: true)
        try fm.createDirectory(at: g5, withIntermediateDirectories: true)
        try buildRPC2(proto: 0x02).write(to: g5.appendingPathComponent("a_old.rpyc"))
        try buildRPC2(proto: 0x03).write(to: g5.appendingPathComponent("b_new.rpyc"))
        let d5 = RenPyVersionDetector.detectVersion(in: c5)
        #expect(d5?.majorHint == 8)
        #expect(d5?.source == .rpycHeader)

        // Case 6: Stale game/script_version.txt = (7, 5, 1) with dual-branch __init__.py and lib/py3-*
        let c6 = try makeBaseGame()
        defer { try? fm.removeItem(at: c6) }
        try "(7, 5, 1)\n".write(to: c6.appendingPathComponent("game/script_version.txt"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: c6.appendingPathComponent("lib/py3-windows-x86_64", isDirectory: true), withIntermediateDirectories: true)
        let d6 = RenPyVersionDetector.detectVersion(in: c6)
        #expect(d6?.version == SemVer(major: 8, minor: 0, patch: 3))
        #expect(d6?.source == .renpyInitPy)

        // Case 7: Stale game/script_version.txt = (7, 5, 1) without __init__.py and lib/py3-* uses lib hint
        let c7 = try makeTempDirectory()
        defer { try? fm.removeItem(at: c7) }
        try fm.createDirectory(at: c7.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: c7.appendingPathComponent("lib/py3-windows-x86_64", isDirectory: true), withIntermediateDirectories: true)
        try "(7, 5, 1)\n".write(to: c7.appendingPathComponent("game/script_version.txt"), atomically: true, encoding: .utf8)
        let d7 = RenPyVersionDetector.detectVersion(in: c7)
        #expect(d7?.majorHint == 8)
        #expect(d7?.source == .runtimeLibDir)
    }

    @Test("SMBBrowserSortOption sorts by name, date, size, kind, and foldersOnTop")
    func smbBrowserSorting() {
        let tOld = Date(timeIntervalSince1970: 1_700_000_000)
        let tMid = Date(timeIntervalSince1970: 1_700_010_000)
        let tNew = Date(timeIntervalSince1970: 1_700_020_000)

        let items = [
            SMBRemoteItem(name: "Ep 10", relativePath: "Ep 10", isDirectory: true, size: 0, modifiedAt: tOld),
            SMBRemoteItem(name: "Ep 2", relativePath: "Ep 2", isDirectory: true, size: 0, modifiedAt: nil),
            SMBRemoteItem(name: "alpha.txt", relativePath: "alpha.txt", isDirectory: false, size: 500, modifiedAt: tMid),
            SMBRemoteItem(name: "beta.zip", relativePath: "beta.zip", isDirectory: false, size: 2000, modifiedAt: tNew),
            SMBRemoteItem(name: "gamma.png", relativePath: "gamma.png", isDirectory: false, size: 100, modifiedAt: nil),
        ]

        // Natural name sort with folders on top
        let byName = SMBBrowserSortOption.sort(items, by: .name, ascending: true, foldersOnTop: true).map(\.name)
        #expect(byName == ["Ep 2", "Ep 10", "alpha.txt", "beta.zip", "gamma.png"])

        // Date descending with foldersOnTop false (nil dates always last)
        let byDateDesc = SMBBrowserSortOption.sort(items, by: .date, ascending: false, foldersOnTop: false).map(\.name)
        #expect(byDateDesc == ["beta.zip", "alpha.txt", "Ep 10", "Ep 2", "gamma.png"])

        // Size descending with foldersOnTop false
        let bySizeDesc = SMBBrowserSortOption.sort(items, by: .size, ascending: false, foldersOnTop: false).map(\.name)
        #expect(bySizeDesc == ["beta.zip", "alpha.txt", "gamma.png", "Ep 2", "Ep 10"])

        // Kind ascending: folders -> archives -> other files by extension
        let byKindAsc = SMBBrowserSortOption.sort(items, by: .kind, ascending: true, foldersOnTop: false).map(\.name)
        #expect(byKindAsc == ["Ep 2", "Ep 10", "beta.zip", "gamma.png", "alpha.txt"])
    }
}

@Suite("RPAArchive Tests")
struct RPAArchiveTests {
    @Test("Reads XOR-obfuscated RPA-3.0 index and extracts entries")
    func parseAndReadRPA30() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgPayload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let txtPayload = Data("hello renpy world".utf8)
        let rpaData = try buildRPA30Archive(entries: [
            ("gui/main_menu.png", imgPayload),
            ("scripts/intro.txt", txtPayload),
        ])
        let rpaURL = dir.appendingPathComponent("archive.rpa")
        try rpaData.write(to: rpaURL)

        let archive = try RPAArchive(fileURL: rpaURL)
        #expect(archive.version == "RPA-3.0")
        #expect(archive.listEntries() == ["gui/main_menu.png", "scripts/intro.txt"])
        #expect(try archive.readEntry("gui/main_menu.png") == imgPayload)
        #expect(try archive.readEntry("scripts/intro.txt") == txtPayload)
    }

    @Test("Supports ALT-1.0, 3-field RPA-3.2, legacy RPA-4.0, and CRLF headers")
    func parseExtendedRPAFormats() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data("hello extended rpa".utf8)

        func makeArchive(headerPrefix: String, key: UInt64, crlf: Bool = false) throws -> Data {
            let nl = crlf ? "\r\n" : "\n"
            let hdrPlace = headerPrefix.replacingOccurrences(of: "{OFF}", with: String(repeating: "0", count: 16)) + nl
            var buf = Data(hdrPlace.utf8)
            let ofs = UInt64(buf.count)
            buf.append(payload)
            let idxOfs = UInt64(buf.count)

            // Minimal proto-4 pickle: { "a.txt": [(ofs ^ key, len ^ key)] }
            var pk = Data([0x80, 0x04, 0x7D, 0x8C, 0x05])
            pk.append(Data("a.txt".utf8))
            pk.append(0x5D) // EMPTY_LIST
            // LONG1 for ofs^key and len^key
            func appendLong1(_ v: UInt64) {
                var le = withUnsafeBytes(of: v.littleEndian) { Array($0) }
                le.append(0x00) // ensure positive sign bit
                pk.append(0x8A)
                pk.append(UInt8(le.count))
                pk.append(contentsOf: le)
            }
            appendLong1(ofs ^ key)
            appendLong1(UInt64(payload.count) ^ key)
            pk.append(contentsOf: [0x86, 0x61, 0x73, 0x2E]) // TUPLE2, APPEND, SETITEM, STOP

            let z = try ZlibCodec.deflate(pk, rawDeflate: false)
            buf.append(z)
            let realHdr = headerPrefix.replacingOccurrences(of: "{OFF}", with: String(format: "%016llx", idxOfs)) + nl
            buf.replaceSubrange(0..<realHdr.utf8.count, with: Data(realHdr.utf8))
            return buf
        }

        // ALT-1.0
        let rawAltKey: UInt64 = 0x12345678
        let altData = try makeArchive(headerPrefix: String(format: "ALT-1.0 %08llx {OFF}", rawAltKey), key: rawAltKey ^ 0xDABE8DF0, crlf: true)
        let altURL = dir.appendingPathComponent("alt.rpa")
        try altData.write(to: altURL)
        let altArch = try RPAArchive(fileURL: altURL)
        #expect(altArch.version == "ALT-1.0")
        #expect(try altArch.readEntry("a.txt") == payload)

        // 3-field RPA-3.2
        let k32: UInt64 = 0xCAFEBABE
        let r32Data = try makeArchive(headerPrefix: String(format: "RPA-3.2 {OFF} %08llx", k32), key: k32)
        let r32URL = dir.appendingPathComponent("r32.rpa")
        try r32Data.write(to: r32URL)
        let r32Arch = try RPAArchive(fileURL: r32URL)
        #expect(r32Arch.version == "RPA-3.2")
        #expect(try r32Arch.readEntry("a.txt") == payload)

        // Legacy RPA-4.0
        let k40: UInt64 = 0x11223344
        let r40Data = try makeArchive(headerPrefix: String(format: "RPA-4.0 {OFF} %08llx", k40), key: k40)
        let r40URL = dir.appendingPathComponent("r40.rpa")
        try r40Data.write(to: r40URL)
        let r40Arch = try RPAArchive(fileURL: r40URL)
        #expect(r40Arch.version == "RPA-4.0")
        #expect(try r40Arch.readEntry("a.txt") == payload)
    }

    @Test("Rejects malformed BINBYTES8 length without trapping")
    func rejectsMalformedPickleLength() throws {
        // PROTO 4, BINBYTES8 with UInt64.max length
        var bad = Data([0x80, 0x04, 0x8E])
        var huge = UInt64.max.littleEndian
        withUnsafeBytes(of: &huge) { bad.append(contentsOf: $0) }
        #expect(throws: RPAError.self) {
            _ = try PickleDecoder.decode(bad)
        }
    }
}

@Suite("ArchiveExtractor Tests")
struct ArchiveExtractorTests {
    @Test("Round-trips ZIP creation and extraction")
    func zipRoundTrip() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let zipURL = dir.appendingPathComponent("test.zip")
        let files = [
            ("game/script.rpy", Data("label start:\n    \"Hi\"\n".utf8)),
            ("game/gui/icon.bin", Data(repeating: 0xAB, count: 4096)),
        ]
        try ArchiveExtractor.createZip(fromFiles: files, to: zipURL)

        let outDir = dir.appendingPathComponent("out", isDirectory: true)
        try ArchiveExtractor.extractZip(at: zipURL, to: outDir)

        let script = try Data(contentsOf: outDir.appendingPathComponent("game/script.rpy"))
        #expect(script == files[0].1)
        let icon = try Data(contentsOf: outDir.appendingPathComponent("game/gui/icon.bin"))
        #expect(icon == files[1].1)
    }

    @Test("Extracts Ren'Py APK assets and strips x- prefix")
    func extractRenPyAPK() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let apkURL = dir.appendingPathComponent("game.apk")
        try ArchiveExtractor.createZip(
            fromFiles: [
                ("assets/x-game/x-script.rpyc", Data("RPYC".utf8)),
                ("assets/x-renpy/x-vc_version.py", Data("version_tuple = (8, 5, 3, 1)\n".utf8)),
                ("classes.dex", Data("DEX".utf8)),
            ],
            to: apkURL
        )

        let outDir = dir.appendingPathComponent("extracted", isDirectory: true)
        try ArchiveExtractor.extractRenPyAPK(at: apkURL, to: outDir)

        #expect(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("game/script.rpyc").path))
        #expect(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("renpy/vc_version.py").path))
        #expect(!FileManager.default.fileExists(atPath: outDir.appendingPathComponent("classes.dex").path))
    }

    @Test("Extracts Ren'Py iOS IPA bundles and skips native iOS binary/framework bloat")
    func extractRenPyIPA() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default

        // 1. Standard renios IPA layout (Payload/<App>.app/base/game/...)
        let ipaURL = dir.appendingPathComponent("MyGame-Release.ipa")
        #expect(ArchiveExtractor.isSupportedArchive(ipaURL))
        #expect(ArchiveExtractor.stripArchiveExtension(from: "MyGame-Release.ipa") == "MyGame-Release")

        try ArchiveExtractor.createZip(
            fromFiles: [
                ("Payload/MyGame.app/base/game/options.rpy", Data("define config.name = \"Starfall Chronicles\"\ndefine config.version = \"Episode-9\"\n".utf8)),
                ("Payload/MyGame.app/base/game/script.rpy", Data("label start:\n    \"Hi\"\n".utf8)),
                ("Payload/MyGame.app/base/game/script_version.txt", Data("(8, 3, 2)\n".utf8)),
                ("Payload/MyGame.app/base/renpy/vc_version.py", Data("version_tuple = (8, 3, 2, 0)\n".utf8)),
                ("Payload/MyGame.app/MyGame", Data("MACHO_BIN".utf8)),
                ("Payload/MyGame.app/Frameworks/MetalANGLE.framework/MetalANGLE", Data("FRAMEWORK".utf8)),
                ("Payload/MyGame.app/base/lib/python3.12/os.pyc", Data("PYC".utf8)),
                ("Payload/MyGame.app/base/renpy/loader.pyc", Data("PYC".utf8)),
                ("Payload/MyGame.app/Info.plist", Data("PLIST".utf8)),
                ("Payload/MyGame.app/_CodeSignature/CodeResources", Data("SIG".utf8)),
            ],
            to: ipaURL
        )

        let outDir = dir.appendingPathComponent("extracted_ipa", isDirectory: true)
        try ArchiveExtractor.extractArchive(at: ipaURL, to: outDir)

        #expect(fm.fileExists(atPath: outDir.appendingPathComponent("game/options.rpy").path))
        #expect(fm.fileExists(atPath: outDir.appendingPathComponent("game/script.rpy").path))
        #expect(fm.fileExists(atPath: outDir.appendingPathComponent("game/script_version.txt").path))
        #expect(fm.fileExists(atPath: outDir.appendingPathComponent("renpy/vc_version.py").path))
        #expect(!fm.fileExists(atPath: outDir.appendingPathComponent("MyGame").path))
        #expect(!fm.fileExists(atPath: outDir.appendingPathComponent("Frameworks").path))
        #expect(!fm.fileExists(atPath: outDir.appendingPathComponent("lib").path))
        #expect(!fm.fileExists(atPath: outDir.appendingPathComponent("renpy/loader.pyc").path))
        #expect(!fm.fileExists(atPath: outDir.appendingPathComponent("Info.plist").path))
        #expect(!fm.fileExists(atPath: outDir.appendingPathComponent("_CodeSignature").path))

        let store = LibraryStore(rootDir: dir.appendingPathComponent("store", isDirectory: true))
        let imported = try store.importGameArchive(from: ipaURL)
        #expect(imported.displayName == "Starfall Chronicles")
        #expect(imported.gameVersion == "Episode-9")
        #expect(imported.formattedVersion == "Episode 9")
        #expect(imported.detectedEngineVersion == "8.3.2")

        // 2. Direct Payload/<App>.app/game/ layout
        let directIPA = dir.appendingPathComponent("DirectApp.ipa")
        try ArchiveExtractor.createZip(
            fromFiles: [("Payload/DirectApp.app/game/script.rpyc", Data("RPYC".utf8))],
            to: directIPA
        )
        let directOut = dir.appendingPathComponent("extracted_direct", isDirectory: true)
        try ArchiveExtractor.extractArchive(at: directIPA, to: directOut)
        #expect(fm.fileExists(atPath: directOut.appendingPathComponent("game/script.rpyc").path))

        // 3. Non-Ren'Py iOS IPA is rejected
        let randomIPA = dir.appendingPathComponent("RandomApp.ipa")
        try ArchiveExtractor.createZip(
            fromFiles: [
                ("Payload/RandomApp.app/RandomApp", Data("BIN".utf8)),
                ("Payload/RandomApp.app/Info.plist", Data("PLIST".utf8)),
                ("Payload/RandomApp.app/Assets.car", Data("CAR".utf8)),
            ],
            to: randomIPA
        )
        #expect(throws: GameImportError.self) {
            _ = try store.importGameArchive(from: randomIPA)
        }
    }

    @Test("Rejects path traversal in archive entry names")
    func rejectTraversal() {
        #expect(throws: ArchiveError.self) {
            _ = try ArchiveExtractor.sanitizeRelativePath("../etc/passwd")
        }
        #expect(throws: ArchiveError.self) {
            _ = try ArchiveExtractor.sanitizeRelativePath("/abs/path")
        }
    }

    @Test("Extracts ZIP64 and Zstandard method 93 ZIP entries without full RAM buffering")
    func zip64AndZstdZip() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let zipURL = dir.appendingPathComponent("modern_z64.zip")
        let scriptText = String(repeating: "label start:\n    \"Modern ZIP64 + Zstd test payload.\"\n", count: 64)
        let rawData = Data(scriptText.utf8)
        let zstdCompressed = try ZlibCodec.zstdCompress(rawData)
        let nameData = Data("game/script.rpy".utf8)
        let crc = ZlibCodec.crc32(rawData)

        var archive = Data()
        let localOffset = UInt64(archive.count)
        // Local file header using ZIP64 sentinel sizes
        var localZ64Extra = Data()
        localZ64Extra.appendUInt16LE(0x0001)
        localZ64Extra.appendUInt16LE(16)
        localZ64Extra.appendUInt64LE(UInt64(rawData.count))
        localZ64Extra.appendUInt64LE(UInt64(zstdCompressed.count))

        archive.appendUInt32LE(0x04034B50)
        archive.appendUInt16LE(45)
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(93) // Zstandard
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(0)
        archive.appendUInt32LE(crc)
        archive.appendUInt32LE(UInt32.max)
        archive.appendUInt32LE(UInt32.max)
        archive.appendUInt16LE(UInt16(nameData.count))
        archive.appendUInt16LE(UInt16(localZ64Extra.count))
        archive.append(nameData)
        archive.append(localZ64Extra)
        archive.append(zstdCompressed)

        let cdOffset = UInt64(archive.count)
        var cdZ64Extra = Data()
        cdZ64Extra.appendUInt16LE(0x0001)
        cdZ64Extra.appendUInt16LE(24)
        cdZ64Extra.appendUInt64LE(UInt64(rawData.count))
        cdZ64Extra.appendUInt64LE(UInt64(zstdCompressed.count))
        cdZ64Extra.appendUInt64LE(localOffset)

        archive.appendUInt32LE(0x02014B50)
        archive.appendUInt16LE(45)
        archive.appendUInt16LE(45)
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(93) // Zstandard
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(0)
        archive.appendUInt32LE(crc)
        archive.appendUInt32LE(UInt32.max)
        archive.appendUInt32LE(UInt32.max)
        archive.appendUInt16LE(UInt16(nameData.count))
        archive.appendUInt16LE(UInt16(cdZ64Extra.count))
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(0)
        archive.appendUInt32LE(0)
        archive.appendUInt32LE(UInt32.max)
        archive.append(nameData)
        archive.append(cdZ64Extra)

        let cdSize = UInt64(archive.count) - cdOffset
        let zip64EOCDOffset = UInt64(archive.count)

        // ZIP64 End of Central Directory Record (56 bytes)
        archive.appendUInt32LE(0x06064B50)
        archive.appendUInt64LE(44)
        archive.appendUInt16LE(45)
        archive.appendUInt16LE(45)
        archive.appendUInt32LE(0)
        archive.appendUInt32LE(0)
        archive.appendUInt64LE(1)
        archive.appendUInt64LE(1)
        archive.appendUInt64LE(cdSize)
        archive.appendUInt64LE(cdOffset)

        // ZIP64 End of Central Directory Locator (20 bytes)
        archive.appendUInt32LE(0x07064B50)
        archive.appendUInt32LE(0)
        archive.appendUInt64LE(zip64EOCDOffset)
        archive.appendUInt32LE(1)

        // Classic EOCD (22 bytes)
        archive.appendUInt32LE(0x06054B50)
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(UInt16.max)
        archive.appendUInt16LE(UInt16.max)
        archive.appendUInt32LE(UInt32.max)
        archive.appendUInt32LE(UInt32.max)
        archive.appendUInt16LE(0)

        try archive.write(to: zipURL)

        let listed = try ArchiveExtractor.listZipEntries(at: zipURL)
        #expect(listed.count == 1)
        #expect(listed[0].compressionMethod == 93)
        #expect(listed[0].uncompressedSize == UInt64(rawData.count))
        #expect(try ArchiveExtractor.readZipEntry(named: "game/script.rpy", from: zipURL) == rawData)

        let outDir = dir.appendingPathComponent("out", isDirectory: true)
        try ArchiveExtractor.extractArchive(at: zipURL, to: outDir)
        let extracted = try Data(contentsOf: outDir.appendingPathComponent("game/script.rpy"))
        #expect(extracted == rawData)
    }

    @Test("Rejects encrypted ZIP archives cleanly")
    func rejectEncryptedZip() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let zipURL = dir.appendingPathComponent("encrypted.zip")
        try ArchiveExtractor.createZip(fromFiles: [("game/script.rpy", Data("secret".utf8))], to: zipURL)
        var bytes = try Data(contentsOf: zipURL)
        // Flip bit 0 (encrypted) in both local header flags (+6) and central directory flags.
        bytes[6] |= 0x01
        if let cdIdx = bytes.range(of: Data([0x50, 0x4B, 0x01, 0x02]))?.lowerBound {
            bytes[cdIdx + 8] |= 0x01
        }
        try bytes.write(to: zipURL)

        #expect(throws: ArchiveError.encryptedArchive) {
            try ArchiveExtractor.extractZip(at: zipURL, to: dir.appendingPathComponent("out"))
        }
    }

    @Test("Extracts modern tar variants (.tar.xz, .tar.zst, .tar.bz2) and solid LZMA2+BCJ2 .7z")
    func extractModernHeavilyCompressedArchives() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let srcRoot = dir.appendingPathComponent("src_root", isDirectory: true)
        let gameDir = srcRoot.appendingPathComponent("game", isDirectory: true)
        try FileManager.default.createDirectory(at: gameDir, withIntermediateDirectories: true)
        let expectedScript = Data(repeating: 0x41, count: 4096) + Data("\nlabel start:\n    \"Compressed\"\n".utf8)
        try expectedScript.write(to: gameDir.appendingPathComponent("script.rpy"))
        try "8.5.3\n".write(to: srcRoot.appendingPathComponent("script_version.txt"), atomically: true, encoding: .utf8)

        let tarFormats: [(ext: String, flag: String)] = [
            ("tar.xz", "-J"),
            ("tar.bz2", "-j"),
            ("tar.zst", "--zstd"),
        ]
        for fmt in tarFormats {
            let arcURL = dir.appendingPathComponent("NovelTitle.\(fmt.ext)")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            p.arguments = [fmt.flag, "-cf", arcURL.path, "-C", srcRoot.path, "."]
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0)

            let outDir = dir.appendingPathComponent("out-\(fmt.ext)", isDirectory: true)
            try ArchiveExtractor.extractArchive(at: arcURL, to: outDir)
            let actual = try Data(contentsOf: outDir.appendingPathComponent("game/script.rpy"))
            #expect(actual == expectedScript)
            #expect(ArchiveExtractor.stripArchiveExtension(from: arcURL.lastPathComponent) == "NovelTitle")
        }

        let sevenZPath = ["/usr/bin/7z", "/usr/bin/7zz", "/usr/local/bin/7z"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        if let sevenZPath {
            if let exeData = try? Data(contentsOf: URL(fileURLWithPath: "/bin/ls")) {
                try exeData.write(to: srcRoot.appendingPathComponent("Game.exe"))
            }
            let sevenZURL = dir.appendingPathComponent("Novel7z.7z")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: sevenZPath)
            p.currentDirectoryURL = srcRoot
            p.arguments = ["a", "-t7z", "-mx=9", "-ms=on", "-mf=BCJ2", sevenZURL.path, "."]
            p.standardOutput = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0)

            let outDir = dir.appendingPathComponent("out-7z", isDirectory: true)
            try ArchiveExtractor.extractArchive(at: sevenZURL, to: outDir)
            let actual = try Data(contentsOf: outDir.appendingPathComponent("game/script.rpy"))
            #expect(actual == expectedScript)
        }
    }
}

@Suite("SaveManager & LibraryStore Tests")
struct SaveAndLibraryTests {
    @Test("Parses .save slots, creates rotated backups, and installs demo game")
    func saveManagerAndDemo() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LibraryStore(rootDir: dir)
        let demo = try store.installSmokeTestGame()
        #expect(demo.displayName == "The Question")
        #expect(demo.detectedEngineVersion == "8.5.3")
        #expect(store.existingDemoGame()?.id == demo.id)
        #expect(throws: DemoInstallError.self) {
            _ = try store.installDemoGame()
        }

        let saveDir = store.saveDirectory(for: demo)
        let backupDir = store.backupDirectory(for: demo)
        try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)

        let saveFile = saveDir.appendingPathComponent("1-1.save")
        try ArchiveExtractor.createZip(
            fromFiles: [
                ("screenshot.png", Data([0x89, 0x50, 0x4E, 0x47])),
                ("extra_info", Data("Chapter 1: Arrival".utf8)),
            ],
            to: saveFile
        )
        try Data("PERSIST".utf8).write(to: saveDir.appendingPathComponent("persistent"))

        let sm = SaveManager()
        let slots = sm.listSaves(in: saveDir)
        #expect(slots.count == 2)
        let manual = slots.first { $0.filename == "1-1.save" }
        #expect(manual?.kind == .manual)
        #expect(manual?.extraInfo == "Chapter 1: Arrival")
        #expect(manual?.screenshotData == Data([0x89, 0x50, 0x4E, 0x47]))

        let backup = try sm.createBackup(of: saveDir, to: backupDir, maxBackups: 2)
        #expect(backup != nil)
        #expect(sm.listBackups(in: backupDir).count == 1)
    }

    @Test("Seeds visible Documents folder and auto-imports dropzone archives and folders")
    func dropzoneScanAndImport() throws {
        let docsDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: docsDir) }

        let store = LibraryStore(rootDir: docsDir.appendingPathComponent("RenPlay", isDirectory: true))
        store.seedVisibleDocumentsFolderIfNeeded(documentsDir: docsDir)
        #expect(FileManager.default.fileExists(atPath: docsDir.appendingPathComponent("HOW_TO_IMPORT.txt").path))
        #expect(FileManager.default.fileExists(atPath: docsDir.appendingPathComponent("Screenshots").path))

        let inboxDir = docsDir.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
        let zipDrop = inboxDir.appendingPathComponent("DropArchive.zip")
        try ArchiveExtractor.createZip(
            fromFiles: [
                ("game/script.rpy", Data("label start:\n    \"Hi\"\n".utf8)),
                ("script_version.txt", Data("8.3.7\n".utf8)),
            ],
            to: zipDrop
        )

        let folderDrop = store.importDropzoneDir.appendingPathComponent("DropFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDrop.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        try Data("label start:\n    \"Hi\"\n".utf8).write(to: folderDrop.appendingPathComponent("game/script.rpy"))
        try "8.5.3\n".write(to: folderDrop.appendingPathComponent("script_version.txt"), atomically: true, encoding: .utf8)

        let count = try store.scanAndImportDropzones(additionalDirs: [docsDir, inboxDir])
        #expect(count == 2)
        #expect(!FileManager.default.fileExists(atPath: zipDrop.path))
        #expect(!FileManager.default.fileExists(atPath: folderDrop.path))

        let games = try store.syncWithDisk()
        #expect(games.count == 2)
        #expect(games.contains(where: { $0.displayName == "DropArchive" && $0.detectedEngineVersion == "8.3.7" }))
        #expect(games.contains(where: { $0.displayName == "DropFolder" && $0.detectedEngineVersion == "8.5.3" }))
    }

    @Test("Keeps saves when removing a game with deleteSaves false and re-links them on re-import")
    func retainAndReadoptKeptSaves() throws {
        let rootDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let sourceParent = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: sourceParent) }

        let srcFolder = sourceParent.appendingPathComponent("KeepVN", isDirectory: true)
        let srcGameDir = srcFolder.appendingPathComponent("game", isDirectory: true)
        try FileManager.default.createDirectory(at: srcGameDir, withIntermediateDirectories: true)
        try """
        define config.save_directory = "KeepVN-1700000000"
        """.write(to: srcGameDir.appendingPathComponent("options.rpy"), atomically: true, encoding: .utf8)
        try "label start:\n    \"Hi\"\n".write(to: srcGameDir.appendingPathComponent("script.rpy"), atomically: true, encoding: .utf8)

        let store = LibraryStore(rootDir: rootDir)
        let first = try store.importGameFolder(from: srcFolder)
        let originalSaveDir = store.saveDirectory(for: first)
        try FileManager.default.createDirectory(at: originalSaveDir, withIntermediateDirectories: true)
        try ArchiveExtractor.createZip(
            fromFiles: [("extra_info", Data("Chapter 1".utf8))],
            to: originalSaveDir.appendingPathComponent("1-1.save")
        )

        try store.deleteGame(first, deleteSaves: false)
        #expect(FileManager.default.fileExists(atPath: originalSaveDir.path))

        let orphans = store.listOrphanedSaveGroups()
        #expect(orphans.count == 1)
        #expect(orphans[0].displayName == "KeepVN")
        #expect(orphans[0].slotCount == 1)

        let reimported = try store.importGameFolder(from: srcFolder)
        #expect(store.saveDirectory(for: reimported) == originalSaveDir)
        #expect(SaveManager().listSaves(in: store.saveDirectory(for: reimported)).count == 1)
        #expect(store.listOrphanedSaveGroups().isEmpty)

        try store.deleteGame(reimported, deleteSaves: true)
        #expect(!FileManager.default.fileExists(atPath: originalSaveDir.path))
        #expect(!FileManager.default.fileExists(atPath: store.backupDirectory(for: reimported).path))
        #expect(store.listOrphanedSaveGroups().isEmpty)
    }

    @Test("Decodes legacy library.json and settings.json schemas with new field defaults")
    func legacyCodableCompatibility() throws {
        let legacyGamesJSON = """
        [
          {
            "id": "11111111-1111-1111-1111-111111111111",
            "displayName": "Legacy Novel",
            "folderName": "LegacyNovel",
            "importedAt": "2026-01-01T00:00:00Z",
            "playTimeSeconds": 600,
            "settings": {
              "orientation": "landscape",
              "allowNetwork": false,
              "developerMode": true,
              "forceRollback": true,
              "forceSkip": true,
              "lowMemoryMode": false,
              "engineMode": { "auto": {} }
            }
          }
        ]
        """
        let legacySettingsJSON = """
        {
          "defaultEngineStrategy": "accurate",
          "autoBackupCount": 3,
          "showOverlayByDefault": true,
          "overlayOpacity": 0.9,
          "globalAllowNetwork": false
        }
        """

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedGames = try decoder.decode([GameEntry].self, from: Data(legacyGamesJSON.utf8))
        #expect(decodedGames.count == 1)
        #expect(decodedGames[0].settings.useGlobalSettings == true)
        #expect(decodedGames[0].settings.developerMode == true)
        #expect(decodedGames[0].category == nil)

        let decodedSettings = try decoder.decode(AppSettings.self, from: Data(legacySettingsJSON.utf8))
        #expect(decodedSettings.libraryLayoutMode == .list)
        #expect(decodedSettings.renpyMasterVolume == 1.0)
        #expect(decodedSettings.autoBackupCount == 3)
    }

    @Test("Extracts options.rpy version, assigns readable save folders, relinks, renames, backs up all, and reconciles stats")
    func metadataFoldersRelinkAndStats() throws {
        let rootDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let srcParent = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: srcParent) }

        let src = srcParent.appendingPathComponent("MyNovel", isDirectory: true)
        let gameDir = src.appendingPathComponent("game", isDirectory: true)
        try FileManager.default.createDirectory(at: gameDir, withIntermediateDirectories: true)
        try """
        define config.version = "2.4.1"
        define config.save_directory = "MyNovel-1700000000"
        """.write(to: gameDir.appendingPathComponent("options.rpy"), atomically: true, encoding: .utf8)
        try "label start:\n    \"Hi\"\n".write(to: gameDir.appendingPathComponent("script.rpy"), atomically: true, encoding: .utf8)

        let store = LibraryStore(rootDir: rootDir)
        let entry = try store.importGameFolder(from: src)
        #expect(entry.gameVersion == "2.4.1")
        #expect(entry.saveIdentifier == "MyNovel")
        #expect((entry.sizeBytes ?? 0) > 0)

        let customID = try store.createSaveFolder(named: "CustomSlot")
        try ArchiveExtractor.createZip(
            fromFiles: [("extra_info", Data("Act 2".utf8))],
            to: store.saveDirectory(forIdentifier: customID).appendingPathComponent("1-1.save")
        )
        let relinked = try store.linkGame(entry.id, toSaveFolder: customID)
        #expect(relinked.saveIdentifier == "CustomSlot")

        let renamedID = try store.renameSaveFolder(from: customID, to: "RenamedSlot")
        #expect(renamedID == "RenamedSlot")
        #expect(store.loadGames().first?.saveIdentifier == "RenamedSlot")
        _ = try SaveManager().createBackup(
            of: store.saveDirectory(forIdentifier: renamedID),
            to: store.backupDirectory(forIdentifier: renamedID),
            maxBackups: 3
        )
        let folderSummaries = store.listAllSaveFolders()
        #expect(folderSummaries.first(where: { $0.id == "RenamedSlot" })?.backupCount == 1)

        let mpSource = srcParent.appendingPathComponent("AGMPV")
        try Data("MP".utf8).write(to: mpSource)
        try store.importSharedPersistentFile(from: mpSource)
        #expect(store.listSharedPersistentItems().count == 1)

        let bulkZip = rootDir.appendingPathComponent("Exports/all.zip")
        let archivedCount = try store.backupAllSavesZip(to: bulkZip)
        #expect(archivedCount == 2)
        let entries = try ArchiveExtractor.listZipEntries(at: bulkZip).map(\.name)
        #expect(entries.contains("RenamedSlot/1-1.save"))
        #expect(entries.contains("_multipersistent/AGMPV"))

        let statsPayload = """
        {"sessionId":"s1","elapsedSeconds":125.0,"seenBlocks":330,"totalBlocks":500}
        """
        try statsPayload.write(
            to: store.saveDirectory(forIdentifier: "RenamedSlot").appendingPathComponent(".renplay_stats.json"),
            atomically: true,
            encoding: .utf8
        )
        let afterFirstSync = try store.syncWithDisk()
        #expect(afterFirstSync.first?.playTimeSeconds == 125.0)
        #expect(afterFirstSync.first?.dialogueSeenCount == 330)
        #expect(afterFirstSync.first?.dialogueTotalCount == 500)
        #expect(afterFirstSync.first?.dialogueProgressFraction == 0.66)

        // Second sync with the same sessionId/elapsedSeconds must be idempotent.
        let afterSecondSync = try store.syncWithDisk()
        #expect(afterSecondSync.first?.playTimeSeconds == 125.0)
    }
}

@Suite("SMB Streaming & Manifest Tests")
struct SMBStreamingTests {
    @Test("Parses RPA index using header and trailer byte ranges without reading body")
    func remoteRPAByteRangeIndexSkipsBody() throws {
        let largeBody = Data(repeating: 0x5A, count: 2 * 1024 * 1024)
        let smallIcon = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let rpaData = try buildRPA30Archive(entries: [
            ("movies/intro.webm", largeBody),
            ("gui/main_menu.png", smallIcon),
        ])

        var reads: [(offset: UInt64, count: Int)] = []
        let parsed = try RPAArchive.parseIndex(fileSize: UInt64(rpaData.count)) { off, cnt in
            reads.append((off, cnt))
            let start = Int(off)
            let end = min(rpaData.count, start + cnt)
            return rpaData.subdata(in: start..<end)
        }

        #expect(parsed.version == "RPA-3.0")
        #expect(reads.count == 2)
        #expect(reads[0].offset == 0)
        #expect(reads[0].count == Int(RPAArchive.maxHeaderBytes))
        #expect(reads[1].offset > UInt64(largeBody.count))

        let totalBytesRead = reads.reduce(0) { $0 + $1.count }
        #expect(totalBytesRead < 4096)

        let iconSegments = try #require(parsed.entries["gui/main_menu.png"])
        let assembledIcon = try RPAArchive.assembleEntry(segments: iconSegments, fileSize: UInt64(rpaData.count)) { off, cnt in
            let start = Int(off)
            let end = min(rpaData.count, start + cnt)
            return rpaData.subdata(in: start..<end)
        }
        #expect(assembledIcon == smallIcon)
    }

    @Test("Round-trips .renplay_smb_index.tsv manifest for loose and multi-segment RPA entries")
    func smbIndexManifestRoundTrip() {
        let manifest = SMBIndexManifest(entries: [
            SMBIndexEntry(
                logicalPath: "images/bg room.png",
                backing: .loose(smbRelPath: "game/images/bg room.png", size: 987_654)
            ),
            SMBIndexEntry(
                logicalPath: "audio/theme.ogg",
                backing: .rpa(
                    rpaRelPath: "game/audio.rpa",
                    segments: [
                        RPAIndexEntry(offset: 4096, length: 1_048_576, prefix: Data([0x4F, 0x67, 0x67, 0x53])),
                        RPAIndexEntry(offset: 2_000_000, length: 512, prefix: Data()),
                    ]
                )
            ),
        ])

        let serialized = manifest.serialize()
        let reparsed = SMBIndexManifest.parse(serialized)
        #expect(reparsed == manifest)
        #expect(reparsed.entries[1].totalSize == 1_049_088)
    }

    @Test("Persists SMB server profiles, credentials, remote game source, and CSMB2 unmount state")
    func smbServerPersistenceAndMountSmoke() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LibraryStore(rootDir: dir)
        let fixedDate = Date(timeIntervalSince1970: 1_764_200_000)
        let server = SMBServerProfile(
            displayName: "Home NAS",
            host: "192.168.1.40",
            port: 445,
            username: "renpy",
            domain: "WORKGROUP",
            isGuest: false,
            createdAt: fixedDate
        )
        let saved = try store.upsertSMBServer(server, password: "s3cret-password")
        #expect(saved.count == 1)
        #expect(store.loadSMBServers() == [server])
        #expect(store.smbPassword(for: server.id) == "s3cret-password")

        let folderName = "StreamedVN"
        let gameDir = store.gamesDir.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: gameDir.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        let remoteSource = SMBGameSource(
            serverID: server.id,
            host: server.host,
            port: server.port,
            share: "Games",
            remotePath: "VisualNovels/StreamedVN",
            username: server.username,
            domain: server.domain,
            isGuest: false,
            lastSyncedAt: fixedDate
        )
        let game = GameEntry(
            displayName: "Streamed VN",
            folderName: folderName,
            detectedEngineVersion: "8.5.3",
            remoteSource: remoteSource
        )
        try store.saveGames([game])

        let synced = try store.syncWithDisk()
        #expect(synced.count == 1)
        #expect(synced[0].remoteSource == remoteSource)

        _ = try store.deleteSMBServer(server)
        #expect(store.loadSMBServers().isEmpty)
        #expect(store.smbPassword(for: server.id).isEmpty)

        csmb_mount_clear()
        #expect(csmb_mount_is_active() == 0)
        var buf = [UInt8](repeating: 0, count: 64)
        let rc = buf.withUnsafeMutableBytes { raw in
            "game/test.png".withCString { cPath in
                csmb_mount_pread(cPath, 0, raw.baseAddress, 64)
            }
        }
        #expect(rc < 0)
    }

    @Test("SMB server edits propagate only to linked non-customized games and favorites round-trip")
    func smbServerPropagationAndFavorites() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LibraryStore(rootDir: dir)
        let serverA = SMBServerProfile(
            displayName: "Server A",
            host: "192.168.1.10",
            port: 445,
            username: "userA",
            domain: "WORKGROUP",
            isGuest: false
        )
        let serverB = SMBServerProfile(
            displayName: "Server B",
            host: "192.168.1.20",
            port: 445,
            username: "userB",
            domain: "HOME",
            isGuest: false
        )
        _ = try store.upsertSMBServer(serverA, password: "pwA")
        _ = try store.upsertSMBServer(serverB, password: "pwB")

        let gLinked = GameEntry(
            displayName: "Game A Linked",
            folderName: "GameALinked",
            remoteSource: SMBGameSource(
                serverID: serverA.id,
                host: serverA.host,
                port: serverA.port,
                share: "ShareA",
                remotePath: "VNs/GameA",
                username: serverA.username,
                domain: serverA.domain,
                isGuest: false,
                hasCustomAddress: false
            )
        )
        let gCustom = GameEntry(
            displayName: "Game A Custom",
            folderName: "GameACustom",
            remoteSource: SMBGameSource(
                serverID: serverA.id,
                host: "10.0.0.99",
                port: 1445,
                share: "ShareA",
                remotePath: "VNs/Custom",
                username: "customUser",
                domain: "CUSTOM",
                isGuest: false,
                hasCustomAddress: true
            )
        )
        let gOtherServer = GameEntry(
            displayName: "Game B",
            folderName: "GameB",
            remoteSource: SMBGameSource(
                serverID: serverB.id,
                host: serverB.host,
                port: serverB.port,
                share: "ShareB",
                remotePath: "VNs/GameB",
                username: serverB.username,
                domain: serverB.domain,
                isGuest: false,
                hasCustomAddress: false
            )
        )
        try store.saveGames([gLinked, gCustom, gOtherServer])

        var editedA = serverA
        editedA.host = "192.168.1.55"
        editedA.port = 10445
        editedA.username = "userA2"
        _ = try store.upsertSMBServer(editedA, password: "pwA2")

        let afterServerEdit = store.loadGames()
        let updatedLinked = try #require(afterServerEdit.first(where: { $0.id == gLinked.id })?.remoteSource)
        #expect(updatedLinked.host == "192.168.1.55")
        #expect(updatedLinked.port == 10445)
        #expect(updatedLinked.username == "userA2")
        #expect(store.smbPassword(for: updatedLinked) == "pwA2")

        let untouchedCustom = try #require(afterServerEdit.first(where: { $0.id == gCustom.id })?.remoteSource)
        #expect(untouchedCustom.host == "10.0.0.99")
        #expect(untouchedCustom.port == 1445)
        #expect(untouchedCustom.hasCustomAddress == true)

        let untouchedOther = try #require(afterServerEdit.first(where: { $0.id == gOtherServer.id })?.remoteSource)
        #expect(untouchedOther.host == "192.168.1.20")
        #expect(untouchedOther.port == 445)
        #expect(store.smbPassword(for: untouchedOther) == "pwB")

        // Edit individual game's path + custom credentials without modifying Server A.
        var editedGameSrc = updatedLinked
        editedGameSrc.host = "192.168.2.80"
        editedGameSrc.remotePath = "/NewFolder/GameA/"
        editedGameSrc.hasCustomAddress = true
        editedGameSrc.username = "overrideUser"
        let afterGameEdit = try store.updateGameSMBSource(gLinked.id, source: editedGameSrc, customPassword: "gameSecret")
        let finalLinked = try #require(afterGameEdit.first(where: { $0.id == gLinked.id })?.remoteSource)
        #expect(finalLinked.host == "192.168.2.80")
        #expect(finalLinked.remotePath == "NewFolder/GameA")
        #expect(finalLinked.hasCustomAddress == true)
        #expect(finalLinked.credentialID != nil)
        #expect(store.smbPassword(for: finalLinked) == "gameSecret")
        #expect(store.smbPassword(for: editedA.id) == "pwA2")

        // Favorites & legacy SMBGameSource decoding defaults.
        var settings = AppSettings()
        settings.smbFavoriteFolders = [
            SMBFavoriteFolder(serverID: editedA.id, share: "ShareA", path: "VNs", displayName: "VNs")
        ]
        try store.saveSettings(settings)
        #expect(store.loadSettings().smbFavoriteFolders.count == 1)

        let legacySourceJSON = Data(#"{"serverID":"\#(serverA.id.uuidString)","host":"1.2.3.4","share":"S","remotePath":"P"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(SMBGameSource.self, from: legacySourceJSON)
        #expect(decodedLegacy.hasCustomAddress == false)
        #expect(decodedLegacy.credentialID == nil)
        #expect(decodedLegacy.port == 445)
    }

    @Test("SaveSlot.renpySlotName strips .save suffix and AppSettings defaults quick bar hidden")
    func slotNameAndQuickBarDefaults() throws {
        let now = Date()
        let manual = SaveSlot(filename: "1-1.save", kind: .manual, slotLabel: "Page 1 • 1", modifiedAt: now, fileSize: 100)
        let manualLT1 = SaveSlot(filename: "1-1-LT1.save", kind: .manual, slotLabel: "1-1", modifiedAt: now, fileSize: 100)
        let auto = SaveSlot(filename: "auto-2.save", kind: .auto, slotLabel: "Auto 2", modifiedAt: now, fileSize: 100)
        let autoLT1 = SaveSlot(filename: "auto-2-LT1.save", kind: .auto, slotLabel: "Auto 2", modifiedAt: now, fileSize: 100)
        let quick = SaveSlot(filename: "quick-1.save", kind: .quick, slotLabel: "Quick 1", modifiedAt: now, fileSize: 100)
        let quickLT1 = SaveSlot(filename: "quick-1-LT1.save", kind: .quick, slotLabel: "Quick 1", modifiedAt: now, fileSize: 100)
        let persist = SaveSlot(filename: "persistent", kind: .persistent, slotLabel: "Persistent", modifiedAt: now, fileSize: 100)

        #expect(manual.renpySlotName == "1-1")
        #expect(manualLT1.renpySlotName == "1-1")
        #expect(auto.renpySlotName == "auto-2")
        #expect(autoLT1.renpySlotName == "auto-2")
        #expect(quick.renpySlotName == "quick-1")
        #expect(quickLT1.renpySlotName == "quick-1")
        #expect(persist.renpySlotName == nil)

        var settings = AppSettings()
        #expect(settings.showQuickBar == false)
        #expect(settings.screenshotDestination == .documents)
        settings.showQuickBar = true
        settings.screenshotDestination = .photos
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: encoded)
        #expect(decoded.showQuickBar == true)
        #expect(decoded.screenshotDestination == .photos)
        #expect(decoded.gestures == GestureProfile())
    }

    @Test("GestureProfile defaults and GestureAction bridgeCommand round-trip")
    func gestureDefaultsAndRoundTrip() throws {
        let defaults = GestureProfile()
        #expect(defaults.isEnabled == true)
        #expect(defaults.twoFingerTap == .saveMenu)
        #expect(defaults.threeFingerTap == .hideUI)
        #expect(defaults.twoFingerSwipeLeft == .rollback)
        #expect(defaults.twoFingerSwipeRight == .toggleSkip)
        #expect(defaults.twoFingerSwipeUp == .historyMenu)
        #expect(defaults.twoFingerSwipeDown == .gameMenu)

        for action in GestureAction.allCases {
            #expect(GestureAction(bridgeCommand: action.bridgeCommand) == action)
        }

        var settings = AppSettings()
        settings.gestures.twoFingerTap = .loadMenu
        settings.gestures.twoFingerSwipeDown = .toggleHUD
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: encoded)
        #expect(decoded.gestures.twoFingerTap == .loadMenu)
        #expect(decoded.gestures.twoFingerSwipeDown == .toggleHUD)
    }

    @Test("SaveManager excludes mobile reload snapshots and normalizes uppercase save extensions")
    func saveManagerExcludesReloadSlotsAndNormalizesCase() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let saveDir = dir.appendingPathComponent("saves", isDirectory: true)
        let backupDir = dir.appendingPathComponent("backups", isDirectory: true)
        let importSrc = dir.appendingPathComponent("import", isDirectory: true)
        try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: importSrc, withIntermediateDirectories: true)

        try Data("reload".utf8).write(to: saveDir.appendingPathComponent("_reload-1.save"))
        try Data("reload".utf8).write(to: saveDir.appendingPathComponent("_reload-2.save"))
        try Data("reload".utf8).write(to: saveDir.appendingPathComponent("_reload-1-LT1.save"))
        try Data("persist".utf8).write(to: saveDir.appendingPathComponent("persistent"))

        let lt1Manual = saveDir.appendingPathComponent("1-2-LT1.save")
        try ArchiveExtractor.createZip(fromFiles: [("extra_info", Data("Act 1".utf8))], to: lt1Manual)
        let lt1Quick = saveDir.appendingPathComponent("quick-1-LT1.save")
        try ArchiveExtractor.createZip(fromFiles: [("extra_info", Data("Quick".utf8))], to: lt1Quick)
        let lt1Auto = saveDir.appendingPathComponent("auto-2-LT1.save")
        try ArchiveExtractor.createZip(fromFiles: [("extra_info", Data("Auto".utf8))], to: lt1Auto)

        let srcUpper = importSrc.appendingPathComponent("2-3.SAVE")
        try ArchiveExtractor.createZip(
            fromFiles: [("extra_info", Data("Imported".utf8))],
            to: srcUpper
        )

        let sm = SaveManager()
        let importedCount = try sm.importSaves(from: srcUpper, into: saveDir, backupDir: backupDir)
        #expect(importedCount == 1)
        #expect(FileManager.default.fileExists(atPath: saveDir.appendingPathComponent("2-3.save").path))

        let slots = sm.listSaves(in: saveDir)
        #expect(slots.map(\.filename).sorted() == ["1-2-LT1.save", "2-3.save", "auto-2-LT1.save", "persistent", "quick-1-LT1.save"])
        #expect(slots.first(where: { $0.filename == "2-3.save" })?.renpySlotName == "2-3")
        #expect(slots.first(where: { $0.filename == "1-2-LT1.save" })?.renpySlotName == "1-2")
        #expect(slots.first(where: { $0.filename == "1-2-LT1.save" })?.slotLabel == "1-2")
        #expect(slots.first(where: { $0.filename == "quick-1-LT1.save" })?.renpySlotName == "quick-1")
        #expect(slots.first(where: { $0.filename == "quick-1-LT1.save" })?.slotLabel == "Quick 1")
        #expect(slots.first(where: { $0.filename == "auto-2-LT1.save" })?.renpySlotName == "auto-2")
        #expect(slots.first(where: { $0.filename == "auto-2-LT1.save" })?.slotLabel == "Auto 2")

        let reloadSlot = SaveSlot(
            filename: "_reload-1.save",
            kind: .manual,
            slotLabel: "_reload-1",
            modifiedAt: Date(),
            fileSize: 64
        )
        #expect(reloadSlot.renpySlotName == nil)
        let reloadLT1Slot = SaveSlot(
            filename: "_reload-1-LT1.save",
            kind: .manual,
            slotLabel: "_reload-1",
            modifiedAt: Date(),
            fileSize: 64
        )
        #expect(reloadLT1Slot.renpySlotName == nil)
    }

    @Test("DiagnosticScrubber redacts container UUIDs, user home folders, and SMB details")
    func diagnosticScrubberRedactsPathsAndSMB() {
        let smb = SMBGameSource(
            serverID: UUID(),
            host: "nas.example.lan",
            port: 445,
            share: "VisualNovels",
            remotePath: "Stories/Demo",
            username: "player_one",
            domain: "WORKGROUP",
            isGuest: false
        )
        let raw = """
        Game dir: /private/var/mobile/Containers/Data/Application/12345678-1234-1234-1234-1234567890AB/Documents/RenPlay/Games/Demo
        Bundle: /var/mobile/Containers/Bundle/Application/ABCDEFAB-1234-5678-90AB-ABCDEFABCDEF/RenPlay.app
        SMB: smb://player_one@nas.example.lan/VisualNovels/Stories/Demo domain=WORKGROUP
        Traceback in /Users/exampleuser/Projects/Demo/game/script.rpy:12
        """
        let scrubbed = DiagnosticScrubber.scrub(
            raw,
            containerRoot: "/private/var/mobile/Containers/Data/Application/12345678-1234-1234-1234-1234567890AB",
            bundlePath: "/var/mobile/Containers/Bundle/Application/ABCDEFAB-1234-5678-90AB-ABCDEFABCDEF/RenPlay.app",
            smbSource: smb
        )

        #expect(!scrubbed.contains("12345678-1234-1234-1234-1234567890AB"))
        #expect(!scrubbed.contains("ABCDEFAB-1234-5678-90AB-ABCDEFABCDEF"))
        #expect(!scrubbed.contains("nas.example.lan"))
        #expect(!scrubbed.contains("VisualNovels"))
        #expect(!scrubbed.contains("player_one"))
        #expect(!scrubbed.contains("WORKGROUP"))
        #expect(!scrubbed.contains("exampleuser"))
        #expect(scrubbed.contains("<AppContainer>"))
        #expect(scrubbed.contains("<AppBundle>"))
        #expect(scrubbed.contains("/Users/<User>/Projects/Demo/game/script.rpy:12"))
    }

    @Test("DiagnosticScrubber preserves words when SMB share/user tokens are short and handles /private paths")
    func diagnosticScrubberShortSMBTokensAndPrivatePrefix() {
        let smb = SMBGameSource(
            serverID: UUID(),
            host: "192.168.1.5",
            port: 445,
            share: "d",
            remotePath: "RenPy/Game",
            username: "al",
            domain: "w",
            isGuest: false
        )
        let raw = """
        Foundation Loading dlopen already Wed Dec 30
        App: /private/var/mobile/Containers/Data/Application/12345678-1234-1234-1234-1234567890AB/Library
        URL: smb://al@192.168.1.5/d/RenPy/Game
        Error: SMB share 'd' not found, user=al, domain=w
        """
        let scrubbed = DiagnosticScrubber.scrub(
            raw,
            containerRoot: "/var/mobile/Containers/Data/Application/12345678-1234-1234-1234-1234567890AB",
            smbSource: smb
        )

        #expect(scrubbed.contains("Foundation Loading dlopen already Wed Dec 30"))
        #expect(!scrubbed.contains("/private<AppContainer>"))
        #expect(scrubbed.contains("App: <AppContainer>/Library"))
        #expect(scrubbed.contains("smb://<SMBHost>/<SMBShare>/RenPy/Game"))
        #expect(scrubbed.contains("SMB share '<SMBShare>' not found"))
        #expect(scrubbed.contains("user=<SMBUser>"))
        #expect(scrubbed.contains("domain=<SMBDomain>"))
    }

    @Test("RPAArchive.readRange reads prefix, body, cross-boundary, multi-segment, and clamped ranges")
    func rpaArchiveReadRange() throws {
        let seg1Prefix = Data("HDR".utf8)
        let seg1Body = Data("0123456".utf8)
        let seg2Prefix = Data("MID".utf8)
        let seg2Body = Data("abcdef".utf8)
        let backing = seg1Body + seg2Body // offsets 0..6 and 7..12
        let full = seg1Prefix + seg1Body + seg2Prefix + seg2Body // "HDR0123456MIDabcdef" (19 bytes)
        let segments = [
            RPAIndexEntry(offset: 0, length: UInt64(seg1Prefix.count + seg1Body.count), prefix: seg1Prefix),
            RPAIndexEntry(offset: UInt64(seg1Body.count), length: UInt64(seg2Prefix.count + seg2Body.count), prefix: seg2Prefix),
        ]
        let readSlice: (UInt64, Int) throws -> Data = { off, len in
            let s = Int(off)
            let e = min(backing.count, s + len)
            return s < e ? backing.subdata(in: s..<e) : Data()
        }

        // Prefix only
        #expect(try RPAArchive.readRange(segments: segments, offset: 0, count: 2, readSlice: readSlice) == Data("HD".utf8))
        // Cross prefix -> body
        #expect(try RPAArchive.readRange(segments: segments, offset: 2, count: 4, readSlice: readSlice) == Data("R012".utf8))
        // Cross segment boundary
        #expect(try RPAArchive.readRange(segments: segments, offset: 8, count: 7, readSlice: readSlice) == Data("56MIDab".utf8))
        // Clamped past end
        #expect(try RPAArchive.readRange(segments: segments, offset: 15, count: 20, readSlice: readSlice) == Data("cdef".utf8))
        // Full range
        #expect(try RPAArchive.readRange(segments: segments, offset: 0, count: full.count, readSlice: readSlice) == full)
        // Zero / past EOF
        #expect(try RPAArchive.readRange(segments: segments, offset: 0, count: 0, readSlice: readSlice).isEmpty)
        #expect(try RPAArchive.readRange(segments: segments, offset: 100, count: 5, readSlice: readSlice).isEmpty)
    }

    @Test("GalleryAssetClassifier separates Ren'Py UI chrome, logos, and extreme-aspect strips from artwork")
    func galleryAssetClassifierSeparatesUIAndArtwork() {
        #expect(GalleryAssetClassifier.classify(relativePath: "gui/button/choice_idle_background.png") == .uiElement)
        #expect(GalleryAssetClassifier.classify(relativePath: "gui/scrollbar/vertical_idle_bar.png") == .uiElement)
        #expect(GalleryAssetClassifier.classify(relativePath: "gui/window_icon.png") == .uiElement)
        #expect(GalleryAssetClassifier.classify(relativePath: "images/ui/hp_bar.png") == .uiElement)
        #expect(GalleryAssetClassifier.classify(relativePath: "images/title_logo@2.png") == .uiElement)
        #expect(GalleryAssetClassifier.classify(relativePath: "images/menu_btn_hover.png") == .uiElement)

        // Dimension-based classification catches sneaky UI strips & tiny icons outside gui/
        #expect(GalleryAssetClassifier.classify(relativePath: "images/divider_line.png", pixelWidth: 1920, pixelHeight: 24) == .uiElement)
        #expect(GalleryAssetClassifier.classify(relativePath: "images/dot.png", pixelWidth: 48, pixelHeight: 48) == .uiElement)
        #expect(GalleryAssetClassifier.classify(relativePath: "images/banner.png", pixelWidth: 1600, pixelHeight: 200) == .uiElement)

        // Standard CGs, ultrawide backgrounds, tall character sprites, and screenshots remain artwork
        #expect(GalleryAssetClassifier.classify(relativePath: "images/cg/beach_sunset.png", pixelWidth: 1920, pixelHeight: 1080) == .artwork)
        #expect(GalleryAssetClassifier.classify(relativePath: "images/bg/hallway_wide.jpg", pixelWidth: 2560, pixelHeight: 1080) == .artwork)
        #expect(GalleryAssetClassifier.classify(relativePath: "images/sprites/eileen_happy.png", pixelWidth: 600, pixelHeight: 1600) == .artwork)
        #expect(GalleryAssetClassifier.classify(relativePath: "Screenshots/screenshot0001.png", pixelWidth: 1920, pixelHeight: 1080) == .artwork)
    }

    @Test("GalleryAssetSearch matches multi-token queries across filename, subfolders, and camelCase")
    func galleryAssetSearchRanksAndCombinesPathTokens() {
        let paths = [
            "images/characters/alice/AliceHappy.png",
            "images/bg/chapter2/beach_sunset_night.jpg",
            "images/cg/chapter2/alice_beach_kiss.png",
            "images/bg/school_hallway.png",
        ]

        let beachAlice = GalleryAssetSearch.filterAndRank(items: paths, query: "beach alice", relativePath: { $0 })
        #expect(beachAlice == ["images/cg/chapter2/alice_beach_kiss.png"])

        let ch2Sunset = GalleryAssetSearch.filterAndRank(items: paths, query: "chapter2 sunset", relativePath: { $0 })
        #expect(ch2Sunset == ["images/bg/chapter2/beach_sunset_night.jpg"])

        let camel = GalleryAssetSearch.filterAndRank(items: paths, query: "happy alice", relativePath: { $0 })
        #expect(camel == ["images/characters/alice/AliceHappy.png"])

        let exactRank = GalleryAssetSearch.filterAndRank(items: paths, query: "alice", relativePath: { $0 })
        #expect(exactRank.count == 2)
        #expect(exactRank.first == "images/characters/alice/AliceHappy.png")
    }

    private func makeTestPNG(width: Int, height: Int, colorType: UInt8 = 6, pixelAt: (Int, Int) -> [UInt8]) throws -> Data {
        func appendU32BE(_ v: UInt32, to data: inout Data) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
        }
        func makeChunk(_ type: String, _ body: Data) -> Data {
            var chunk = Data()
            appendU32BE(UInt32(body.count), to: &chunk)
            chunk.append(Data(type.utf8))
            chunk.append(body)
            appendU32BE(0, to: &chunk) // CRC unused by header/IDAT parser
            return chunk
        }

        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var ihdr = Data()
        appendU32BE(UInt32(width), to: &ihdr)
        appendU32BE(UInt32(height), to: &ihdr)
        ihdr.append(contentsOf: [8, colorType, 0, 0, 0]) // 8-bit, non-interlaced
        png.append(makeChunk("IHDR", ihdr))

        var scanlines = Data()
        for y in 0..<height {
            scanlines.append(0) // filter None
            for x in 0..<width {
                scanlines.append(contentsOf: pixelAt(x, y))
            }
        }
        let idat = try ZlibCodec.deflate(scanlines, rawDeflate: false)
        png.append(makeChunk("IDAT", idat))
        png.append(makeChunk("IEND", Data()))
        return png
    }

    @Test("ArtworkInspector parses PNG, JPEG, WebP headers and rejects corrupt data")
    func artworkInspectorParsesHeaders() throws {
        // Corrupt / empty / truncated
        #expect(ArtworkInspector.inspectImageData(Data()) == nil)
        #expect(ArtworkInspector.inspectImageData(Data("not an image at all!!!!!!".utf8)) == nil)

        // PNG
        let png = try makeTestPNG(width: 200, height: 100) { x, _ in x < 100 ? [255, 0, 0, 255] : [0, 0, 255, 255] }
        #expect(ArtworkInspector.inspectImageData(png) == ImageHeaderInfo(format: .png, width: 200, height: 100))

        // Minimal JPEG with SOF0 (320x180)
        var jpeg = Data([0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 0x08])
        jpeg.append(contentsOf: [0x00, 0xB4]) // height 180
        jpeg.append(contentsOf: [0x01, 0x40]) // width 320
        jpeg.append(contentsOf: [0x03, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1, 0xFF, 0xD9, 0x00, 0x00])
        #expect(ArtworkInspector.inspectImageData(jpeg) == ImageHeaderInfo(format: .jpeg, width: 320, height: 180))

        // WebP VP8X (1280x720)
        var vp8x = Data("RIFF".utf8)
        vp8x.append(contentsOf: [0x22, 0, 0, 0])
        vp8x.append(Data("WEBPVP8X".utf8))
        vp8x.append(contentsOf: [10, 0, 0, 0, 0, 0, 0, 0])
        vp8x.append(contentsOf: [0xFF, 0x04, 0x00]) // 1279 -> 1280
        vp8x.append(contentsOf: [0xCF, 0x02, 0x00]) // 719 -> 720
        #expect(ArtworkInspector.inspectImageData(vp8x) == ImageHeaderInfo(format: .webp, width: 1280, height: 720))

        // WebP VP8L (640x480)
        let bits: UInt32 = (639) | (479 << 14)
        var vp8l = Data("RIFF".utf8)
        vp8l.append(contentsOf: [0x22, 0, 0, 0])
        vp8l.append(Data("WEBPVP8L".utf8))
        vp8l.append(contentsOf: [10, 0, 0, 0, 0x2F])
        var bLE = bits.littleEndian
        withUnsafeBytes(of: &bLE) { vp8l.append(contentsOf: $0) }
        vp8l.append(contentsOf: [0, 0, 0, 0, 0, 0])
        #expect(ArtworkInspector.inspectImageData(vp8l) == ImageHeaderInfo(format: .webp, width: 640, height: 480))

        // WebP VP8 lossy (800x600)
        var vp8 = Data("RIFF".utf8)
        vp8.append(contentsOf: [0x22, 0, 0, 0])
        vp8.append(Data("WEBPVP8 ".utf8))
        vp8.append(contentsOf: [10, 0, 0, 0, 0, 0, 0, 0x9D, 0x01, 0x2A])
        vp8.append(contentsOf: [0x20, 0x03]) // 800
        vp8.append(contentsOf: [0x58, 0x02]) // 600
        #expect(ArtworkInspector.inspectImageData(vp8) == ImageHeaderInfo(format: .webp, width: 800, height: 600))
    }

    @Test("ArtworkInspector rejects blank transparent and solid-color PNGs while accepting real art")
    func artworkInspectorRejectsBlankAndSolidPNGs() throws {
        let transparent = try makeTestPNG(width: 200, height: 120) { _, _ in [0, 0, 0, 0] }
        #expect(ArtworkInspector.isBlankOrTransparentPNG(transparent) == true)
        #expect(ArtworkInspector.isUsableArtwork(transparent) == false)

        let solidBlack = try makeTestPNG(width: 200, height: 120) { _, _ in [0, 0, 0, 255] }
        #expect(ArtworkInspector.isBlankOrTransparentPNG(solidBlack) == true)
        #expect(ArtworkInspector.isUsableArtwork(solidBlack) == false)

        let gradient = try makeTestPNG(width: 200, height: 120) { x, y in
            [UInt8(x % 256), UInt8((y * 2) % 256), 180, 255]
        }
        #expect(ArtworkInspector.isBlankOrTransparentPNG(gradient) == false)
        #expect(ArtworkInspector.isUsableArtwork(gradient) == true)
    }

    @Test("LibraryStore skips blank main_menu.png, falls back to presplash, and rejects invalid custom art")
    func libraryStoreArtworkFallbackAndValidation() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LibraryStore(rootDir: dir)
        let gameRoot = store.gamesDir.appendingPathComponent("CoverTest", isDirectory: true)
        let guiDir = gameRoot.appendingPathComponent("game/gui", isDirectory: true)
        try FileManager.default.createDirectory(at: guiDir, withIntermediateDirectories: true)

        let blankMenu = try makeTestPNG(width: 200, height: 120) { _, _ in [0, 0, 0, 0] }
        let validSplash = try makeTestPNG(width: 200, height: 120) { x, y in
            [UInt8(x % 256), UInt8((y * 2) % 256), 120, 255]
        }
        try blankMenu.write(to: guiDir.appendingPathComponent("main_menu.png"))
        try validSplash.write(to: gameRoot.appendingPathComponent("game/presplash.png"))

        let picked = store.extractCoverIfNeeded(in: gameRoot)
        #expect(picked == "game/presplash.png")

        let entry = GameEntry(displayName: "Cover Test", folderName: "CoverTest")
        try store.saveGames([entry])
        #expect(throws: ArtworkError.self) {
            _ = try store.setCustomArtwork(data: Data("not-an-image-bytes-at-all".utf8), kind: .cover, for: entry)
        }
    }

    @Test("SMBClient.sampleBackingPaths prioritizes RPA archives and deduplicates entries")
    func smbSampleBackingPathsPrioritizesRPA() {
        let seg = RPAIndexEntry(offset: 100, length: 50, prefix: Data())
        let manifest = SMBIndexManifest(entries: [
            SMBIndexEntry(logicalPath: "images/a.png", backing: .loose(smbRelPath: "game/images/a.png", size: 10)),
            SMBIndexEntry(logicalPath: "images/b.png", backing: .rpa(rpaRelPath: "game/archive.rpa", segments: [seg])),
            SMBIndexEntry(logicalPath: "images/c.png", backing: .rpa(rpaRelPath: "game/archive.rpa", segments: [seg])),
            SMBIndexEntry(logicalPath: "images/d.png", backing: .rpa(rpaRelPath: "game/patch.rpa", segments: [seg])),
            SMBIndexEntry(logicalPath: "audio/theme.ogg", backing: .loose(smbRelPath: "game/audio/theme.ogg", size: 100)),
        ])
        let sampled = SMBClient.sampleBackingPaths(from: manifest, limit: 3)
        #expect(sampled == ["game/archive.rpa", "game/patch.rpa", "game/images/a.png"])
    }

    @Test("syncWithDisk keeps SMB game listings when local cache is missing and backs up corrupt library.json")
    func syncWithDiskPreservesSMBAndCorruptBackups() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LibraryStore(rootDir: dir)
        let localRemoved = GameEntry(displayName: "Local Gone", folderName: "LocalGone")
        let smbKept = GameEntry(
            displayName: "SMB Kept",
            folderName: "SMBKeptMissingFolder",
            remoteSource: SMBGameSource(serverID: UUID(), host: "192.0.2.1", share: "Games", remotePath: "VN/Kept")
        )
        try store.saveGames([localRemoved, smbKept])

        let synced = try store.syncWithDisk()
        #expect(synced.map(\.id) == [smbKept.id])

        // Verify corrupt library.json is preserved as library.json.corrupt before returning empty list.
        let libFile = dir.appendingPathComponent("library.json")
        let brokenJSON = Data("{ not valid json".utf8)
        try brokenJSON.write(to: libFile)
        #expect(store.loadGames().isEmpty)
        let backupURL = dir.appendingPathComponent("library.json.corrupt")
        #expect(try Data(contentsOf: backupURL) == brokenJSON)
    }

    @Test("csmb_mount_configure fails cleanly on empty config without activating mount")
    func csmbMountRejectsEmptyConfig() {
        var errBuf = [CChar](repeating: 0, count: 256)
        let rc: Int32 = "".withCString { empty in
            var creds = csmb_credentials_t(
                host: empty,
                port: 445,
                username: empty,
                password: empty,
                domain: empty,
                is_guest: 1
            )
            return csmb_mount_configure(&creds, empty, empty, &errBuf, errBuf.count)
        }
        #expect(rc < 0)
        #expect(csmb_mount_is_active() == 0)
        let msg = String(decoding: errBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #expect(!msg.isEmpty)
    }

    @Test("SaveManager deduplicates unchanged backups, enforces size budget, and LibraryStore clears backups")
    func saveBackupDeduplicationAndSizeCap() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LibraryStore(rootDir: dir)
        let saveDir = store.saveDirectory(forIdentifier: "BackupCapTest")
        let backupDir = store.backupDirectory(forIdentifier: "BackupCapTest")
        try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)

        let saveFile = saveDir.appendingPathComponent("1-1-LT1.save")
        // Use pseudo-random bytes so ZIP size stays predictable (incompressible).
        func pseudoBytes(seed: UInt32, count: Int) -> Data {
            var x = seed
            var out = Data(capacity: count)
            for _ in 0..<count {
                x = x &* 1664525 &+ 1013904223
                out.append(UInt8(truncatingIfNeeded: x >> 24))
            }
            return out
        }

        let sm = SaveManager()
        try pseudoBytes(seed: 1, count: 8000).write(to: saveFile)
        let first = try sm.createBackup(of: saveDir, to: backupDir, maxBackups: 5, skipIfUnchanged: true)
        #expect(first != nil)
        #expect(sm.listBackups(in: backupDir).count == 1)

        // Second call with identical saves must skip creating a duplicate backup.
        let duplicate = try sm.createBackup(of: saveDir, to: backupDir, maxBackups: 5, skipIfUnchanged: true)
        #expect(duplicate == nil)
        #expect(sm.listBackups(in: backupDir).count == 1)

        // Changing save content produces a second distinct backup.
        try pseudoBytes(seed: 2, count: 8000).write(to: saveFile)
        let second = try sm.createBackup(of: saveDir, to: backupDir, maxBackups: 5, skipIfUnchanged: true)
        #expect(second != nil)
        #expect(sm.listBackups(in: backupDir).count == 2)

        // Enforcing a size budget smaller than 2 backups prunes older ones while keeping the newest.
        try pseudoBytes(seed: 3, count: 8000).write(to: saveFile)
        let third = try sm.createBackup(of: saveDir, to: backupDir, maxBackups: 10, maxTotalBytes: 10_000, skipIfUnchanged: false)
        #expect(third != nil)
        let remaining = sm.listBackups(in: backupDir)
        #expect(remaining.count == 1)
        #expect(remaining[0].url == third)

        // clearAllBackups removes backup folders cleanly without throwing.
        try store.clearAllBackups()
        #expect(sm.listBackups(in: backupDir).isEmpty)
    }

    @Test("SettingsSearchCatalog finds settings by hidden keywords, multi-token queries, and has unique IDs")
    func settingsSearchCatalogMatchesKeywordsAndTitles() {
        let items = SettingsSearchCatalog.allItems
        #expect(!items.isEmpty)
        let uniqueIDs = Set(items.map(\.id))
        #expect(uniqueIDs.count == items.count)

        #expect(SettingsSearchCatalog.search("").count == items.count)
        #expect(SettingsSearchCatalog.search("jetsam").contains { $0.id == "less-memory" })
        #expect(SettingsSearchCatalog.search("camera roll").contains { $0.id == "screenshot-destination" })
        #expect(SettingsSearchCatalog.search("nas").contains { $0.id == "smb-shares" })
        #expect(SettingsSearchCatalog.search("shift+o").contains { $0.id == "enable-console" })
        #expect(SettingsSearchCatalog.search("cut off").contains { $0.id == "override-variant" })
        #expect(SettingsSearchCatalog.search("rewind").contains { $0.id == "force-rollback" })
        #expect(SettingsSearchCatalog.search("rewind").contains { $0.id == "touch-gestures" })

        #expect(SettingsSearchCatalog.search("less memory").first?.id == "less-memory")
        #expect(SettingsSearchCatalog.search("fps counter").first?.id == "fps-counter")
        #expect(SettingsSearchCatalog.search("clear cache").first?.id == "storage-manager")
        #expect(SettingsSearchCatalog.search("backlog").contains { $0.id == "categories" })
        #expect(SettingsSearchCatalog.search("tags").contains { $0.id == "categories" })
        #expect(SettingsSearchCatalog.search("nonexistent-xyzzy-12345").isEmpty)
    }

    @Test("Custom categories decode from legacy schemas and preserve empty list after deletion")
    func customCategoriesLegacyAndEmptyRoundTrip() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let legacyGameJSON = """
        {"id":"00000000-0000-0000-0000-000000000001","displayName":"Legacy","folderName":"Legacy","category":"red"}
        """
        let decodedGame = try decoder.decode(GameEntry.self, from: Data(legacyGameJSON.utf8))
        #expect(decodedGame.category == .red)
        #expect(decodedGame.effectiveCategoryID == "red")

        let legacySettingsJSON = "{}"
        let decodedDefaults = try decoder.decode(AppSettings.self, from: Data(legacySettingsJSON.utf8))
        #expect(decodedDefaults.categories.count == CustomGameCategory.defaultCategories.count)

        var empty = AppSettings()
        empty.categories = []
        let redecoded = try decoder.decode(AppSettings.self, from: try encoder.encode(empty))
        #expect(redecoded.categories.isEmpty)
    }

    @Test("ArtworkInspector extracts script-declared main menu, splashscreen, image tag, ATL, and icon covers")
    func artworkInspectorExtractsScriptCovers() {
        let guiRpy = """
        # Commented define gui.main_menu_background = "ignored/comment.png"
        define gui.main_menu_background = Transform("custom/Title_BG.png", zoom=1.0)
        define config.window_icon = "custom/app_icon.png"
        image splash_card = im.Scale("art/splash_banner.webp", 1280, 720)
        image title_atl:
            "art/atl_title.jpg"
            pause 1.0
        """
        let screensRpy = """
        screen main_menu():
            add Solid("#000000")
            add Movie(play="video/bg.webm")
            add "gui/button/start_idle.png"
            background "custom/menu_frame.png"
            add "custom/menu_art.png"
            add "gui/overlay/menu_dim.png"
        """
        let scriptRpy = """
        label splashscreen:
            scene black with fade
            scene splash_card with dissolve
            show title_atl at truecenter
            return
        """
        let found = ArtworkInspector.extractScriptCoverCandidates(from: [
            ("gui.rpy", guiRpy),
            ("screens.rpy", screensRpy),
            ("script.rpy", scriptRpy),
        ])
        #expect(found.primaryPaths.first == "custom/Title_BG.png")
        #expect(found.primaryPaths.contains("art/splash_banner.webp"))
        #expect(found.primaryPaths.contains("art/atl_title.jpg"))
        #expect(found.primaryPaths.contains("custom/menu_art.png"))
        #expect(!found.primaryPaths.contains("ignored/comment.png"))
        #expect(!found.primaryPaths.contains("gui/button/start_idle.png"))
        #expect(!found.primaryPaths.contains("video/bg.webm"))
        #expect(found.iconPaths == ["custom/app_icon.png"])
        #expect(found.imageTags.contains("splash_card"))
        #expect(found.imageTags.contains("title_atl"))

        // Priority: non-overlay screen art before overlay art.
        if let artIdx = found.primaryPaths.firstIndex(of: "custom/menu_art.png"),
           let overlayIdx = found.primaryPaths.firstIndex(of: "gui/overlay/menu_dim.png") {
            #expect(artIdx < overlayIdx)
        } else {
            Issue.record("Expected both custom/menu_art.png and gui/overlay/menu_dim.png in primaryPaths")
        }

        // Auto-image matching for Ren'Py images/ folder conventions.
        let autoMatched = ArtworkInspector.autoImageMatches(
            forTags: ["bg title"],
            availablePaths: ["images/bg/title.png", "images/other.png"]
        )
        #expect(autoMatched == ["images/bg/title.png"])
    }

    @Test("LibraryStore resolves custom script-declared covers with case mismatch and RPA-packed scripts/artwork")
    func libraryStoreScriptAndRPACoverResolution() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LibraryStore(rootDir: dir)
        let realArt = try makeTestPNG(width: 240, height: 140) { x, y in
            [UInt8((x * 3) % 256), UInt8((y * 2) % 256), 190, 255]
        }

        // Case 1: Loose gui.rpy references image tag with different filename casing.
        let looseGame = store.gamesDir.appendingPathComponent("ScriptCoverGame", isDirectory: true)
        let looseArtDir = looseGame.appendingPathComponent("game/CustomArt", isDirectory: true)
        try FileManager.default.createDirectory(at: looseArtDir, withIntermediateDirectories: true)
        try """
        image menu_hero = "customart/hero_banner.png"
        define gui.main_menu_background = "menu_hero"
        """.write(to: looseGame.appendingPathComponent("game/gui.rpy"), atomically: true, encoding: .utf8)
        try realArt.write(to: looseArtDir.appendingPathComponent("Hero_Banner.png"))

        #expect(store.extractCoverIfNeeded(in: looseGame) == "game/CustomArt/Hero_Banner.png")

        // Case 2: Both script.rpy (splashscreen) and artwork live inside an .rpa archive.
        let rpaSplashGame = store.gamesDir.appendingPathComponent("RPASplashGame", isDirectory: true)
        let rpaSplashGameDir = rpaSplashGame.appendingPathComponent("game", isDirectory: true)
        try FileManager.default.createDirectory(at: rpaSplashGameDir, withIntermediateDirectories: true)
        let splashScript = Data("""
        label splashscreen:
            scene opening_card with fade
            return
        """.utf8)
        let splashRPA = try buildRPA30Archive(entries: [
            ("script.rpy", splashScript),
            ("images/opening_card.png", realArt),
            ("gui/button/start_idle.png", realArt),
        ])
        try splashRPA.write(to: rpaSplashGameDir.appendingPathComponent("archive.rpa"))
        #expect(store.extractCoverIfNeeded(in: rpaSplashGame) == ".renplay_cover.png")

        // Case 3: No script references and no standard main_menu.png — falls back to RPA-packed title art.
        let rpaFallbackGame = store.gamesDir.appendingPathComponent("RPAFallbackGame", isDirectory: true)
        let rpaFallbackGameDir = rpaFallbackGame.appendingPathComponent("game", isDirectory: true)
        try FileManager.default.createDirectory(at: rpaFallbackGameDir, withIntermediateDirectories: true)
        let fallbackRPA = try buildRPA30Archive(entries: [
            ("gui/button/hover_button.png", realArt),
            ("art/game_title_screen.png", realArt),
        ])
        try fallbackRPA.write(to: rpaFallbackGameDir.appendingPathComponent("data.rpa"))
        #expect(store.extractCoverIfNeeded(in: rpaFallbackGame) == ".renplay_cover.png")
    }

    @Test("Extracts ZipCrypto password-protected ZIPs and rejects missing or wrong passwords")
    func encryptedZipPasswordHandling() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Standard PKWARE ZipCrypto 3-key CRC32 cipher.
        func makeZipCryptoArchive(entryName: String, plaintext: Data, password: String) -> Data {
            var k0: UInt32 = 305419896
            var k1: UInt32 = 591751049
            var k2: UInt32 = 878082192

            func crc32Byte(_ crc: UInt32, _ byte: UInt8) -> UInt32 {
                var c = crc ^ UInt32(byte)
                for _ in 0..<8 {
                    if (c & 1) != 0 {
                        c = (c >> 1) ^ 0xEDB88320
                    } else {
                        c >>= 1
                    }
                }
                return c
            }

            func updateKeys(_ b: UInt8) {
                k0 = crc32Byte(k0, b)
                k1 = (k1 &+ (k0 & 0xFF)) &* 134775813 &+ 1
                k2 = crc32Byte(k2, UInt8(truncatingIfNeeded: k1 >> 24))
            }

            func decryptByte() -> UInt8 {
                let temp: UInt16 = UInt16(truncatingIfNeeded: k2 | 2)
                return UInt8(truncatingIfNeeded: (UInt32(temp &* (temp ^ 1)) >> 8))
            }

            for b in password.utf8 {
                updateKeys(b)
            }

            let crc = ZlibCodec.crc32(plaintext)
            let checkByte = UInt8(truncatingIfNeeded: crc >> 24)
            var encHeader = Data((0..<11).map { UInt8(($0 * 17 + 3) & 0xFF) })
            encHeader.append(checkByte)

            var ciphertext = Data(capacity: 12 + plaintext.count)
            for b in encHeader {
                let kb = decryptByte()
                updateKeys(b)
                ciphertext.append(b ^ kb)
            }
            for b in plaintext {
                let kb = decryptByte()
                updateKeys(b)
                ciphertext.append(b ^ kb)
            }

            let nameData = Data(entryName.utf8)
            var archive = Data()
            var centralDir = Data()

            // Local file header (flag bit 0 = encrypted, method = 0 stored).
            archive.appendUInt32LE(0x04034B50)
            archive.appendUInt16LE(20)
            archive.appendUInt16LE(0x0001)
            archive.appendUInt16LE(0)
            archive.appendUInt16LE(0)
            archive.appendUInt16LE(0)
            archive.appendUInt32LE(crc)
            archive.appendUInt32LE(UInt32(ciphertext.count))
            archive.appendUInt32LE(UInt32(plaintext.count))
            archive.appendUInt16LE(UInt16(nameData.count))
            archive.appendUInt16LE(0)
            archive.append(nameData)
            archive.append(ciphertext)

            // Central directory header.
            centralDir.appendUInt32LE(0x02014B50)
            centralDir.appendUInt16LE(20)
            centralDir.appendUInt16LE(20)
            centralDir.appendUInt16LE(0x0001)
            centralDir.appendUInt16LE(0)
            centralDir.appendUInt16LE(0)
            centralDir.appendUInt16LE(0)
            centralDir.appendUInt32LE(crc)
            centralDir.appendUInt32LE(UInt32(ciphertext.count))
            centralDir.appendUInt32LE(UInt32(plaintext.count))
            centralDir.appendUInt16LE(UInt16(nameData.count))
            centralDir.appendUInt16LE(0)
            centralDir.appendUInt16LE(0)
            centralDir.appendUInt16LE(0)
            centralDir.appendUInt16LE(0)
            centralDir.appendUInt32LE(0)
            centralDir.appendUInt32LE(0)
            centralDir.append(nameData)

            let cdOffset = UInt32(archive.count)
            archive.append(centralDir)
            archive.appendUInt32LE(0x06054B50)
            archive.appendUInt16LE(0)
            archive.appendUInt16LE(0)
            archive.appendUInt16LE(1)
            archive.appendUInt16LE(1)
            archive.appendUInt32LE(UInt32(centralDir.count))
            archive.appendUInt32LE(cdOffset)
            archive.appendUInt16LE(0)
            return archive
        }

        let payload = Data("label start:\n    \"Unlocked secret Ren'Py script!\"\n".utf8)
        let zipURL = dir.appendingPathComponent("secret.zip")
        try makeZipCryptoArchive(entryName: "game/script.rpy", plaintext: payload, password: "renplay-secret").write(to: zipURL)

        #expect(throws: ArchiveError.encryptedArchive) {
            try ArchiveExtractor.extractZip(at: zipURL, to: dir.appendingPathComponent("out_none"))
        }
        #expect(throws: ArchiveError.wrongArchivePassword) {
            try ArchiveExtractor.extractZip(at: zipURL, to: dir.appendingPathComponent("out_wrong"), password: "wrong-password")
        }

        let outGood = dir.appendingPathComponent("out_good", isDirectory: true)
        try ArchiveExtractor.extractZip(at: zipURL, to: outGood, password: "renplay-secret")
        let extracted = try Data(contentsOf: outGood.appendingPathComponent("game/script.rpy"))
        #expect(extracted == payload)
    }

    @Test("LibraryStore validates Ren'Py game structure on folder and archive import")
    func libraryStoreValidatesRenPyStructure() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LibraryStore(rootDir: dir.appendingPathComponent("store", isDirectory: true))
        let fm = FileManager.default

        let emptyFolder = dir.appendingPathComponent("EmptyDir", isDirectory: true)
        try fm.createDirectory(at: emptyFolder, withIntermediateDirectories: true)
        #expect(LibraryStore.isValidRenPyGame(at: emptyFolder) == false)

        let randomFolder = dir.appendingPathComponent("RandomPhotos", isDirectory: true)
        try fm.createDirectory(at: randomFolder, withIntermediateDirectories: true)
        try Data("just notes".utf8).write(to: randomFolder.appendingPathComponent("readme.txt"))
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: randomFolder.appendingPathComponent("photo.png"))
        #expect(LibraryStore.isValidRenPyGame(at: randomFolder) == false)

        let emptyGameSubdir = dir.appendingPathComponent("FakeGame", isDirectory: true)
        try fm.createDirectory(at: emptyGameSubdir.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        #expect(LibraryStore.isValidRenPyGame(at: emptyGameSubdir) == false)

        let validScriptGame = dir.appendingPathComponent("RealGame", isDirectory: true)
        try fm.createDirectory(at: validScriptGame.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        try Data("label start:\n    pass\n".utf8).write(to: validScriptGame.appendingPathComponent("game/script.rpy"))
        #expect(LibraryStore.isValidRenPyGame(at: validScriptGame) == true)

        let validRPAGame = dir.appendingPathComponent("RPAGame", isDirectory: true)
        try fm.createDirectory(at: validRPAGame.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        try Data("RPA-3.0".utf8).write(to: validRPAGame.appendingPathComponent("game/archive.rpa"))
        #expect(LibraryStore.isValidRenPyGame(at: validRPAGame) == true)

        let directRpycDir = dir.appendingPathComponent("DirectRpyc", isDirectory: true)
        try fm.createDirectory(at: directRpycDir, withIntermediateDirectories: true)
        try Data("RENPY RPC2".utf8).write(to: directRpycDir.appendingPathComponent("script.rpyc"))
        #expect(LibraryStore.isValidRenPyGame(at: directRpycDir) == true)

        #expect(throws: GameImportError.notARenPyGame("RandomPhotos")) {
            _ = try store.importGameFolder(from: randomFolder)
        }

        let junkZip = dir.appendingPathComponent("junk.zip")
        try ArchiveExtractor.createZip(fromFiles: [("notes.txt", Data("not a game".utf8))], to: junkZip)
        #expect(throws: GameImportError.notARenPyGame("junk.zip")) {
            _ = try store.importGameArchive(from: junkZip)
        }

        #expect(store.loadGames().isEmpty)
        let gamesContents = (try? fm.contentsOfDirectory(atPath: store.gamesDir.path)) ?? []
        #expect(gamesContents.isEmpty)
    }

    @Test("GalleryIndexCache round-trips, updates dimensions, and GallerySearchEntry matches camelCase frames")
    func galleryIndexCacheAndCamelCaseSearch() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let gameDir = dir.appendingPathComponent("SampleVN", isDirectory: true)
        let imagesDir = gameDir.appendingPathComponent("game/images/animations/episode5_D2HeroScene2", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)

        let relPath = "images/animations/episode5_D2HeroScene2/episode5_D2HeroScene2_00005.webp"
        let searchEntry = GallerySearchEntry(relativePath: relPath)
        #expect(GalleryAssetSearch.score(queryLower: "hero", queryTokens: GalleryAssetSearch.tokenize("hero"), entry: searchEntry) != nil)
        #expect(GalleryAssetSearch.score(queryLower: "hero", queryTokens: GalleryAssetSearch.tokenize("Hero"), entry: searchEntry) != nil)
        #expect(GalleryAssetSearch.score(query: "hero", relativePath: relPath) != nil)
        #expect(GalleryAssetSearch.score(query: "Hero", relativePath: relPath) != nil)

        let fp = GalleryIndexCache.computeFingerprint(gameDir: gameDir, screenshotsDir: nil)
        let records = [
            GalleryIndexRecord(
                relativePath: relPath,
                kind: .image,
                source: .loose,
                byteCount: 440_414,
                assetClass: .artwork
            ),
            GalleryIndexRecord(
                relativePath: "movies/intro.mp4",
                kind: .video,
                source: .loose,
                byteCount: 2_048_000,
                assetClass: .artwork
            ),
        ]
        GalleryIndexCache.save(GalleryAssetIndex(fingerprint: fp, records: records), for: gameDir)

        let loaded = GalleryIndexCache.load(for: gameDir)
        #expect(loaded?.fingerprint == fp)
        #expect(loaded?.records == records)

        GalleryIndexCache.updateDimensions([relPath.lowercased(): (width: 1920, height: 1080)], for: gameDir)
        let updated = GalleryIndexCache.load(for: gameDir)
        #expect(updated?.records.first?.pixelWidth == 1920)
        #expect(updated?.records.first?.pixelHeight == 1080)
        #expect(updated?.records.first?.assetClass == .artwork)

        // Updating dimensions to an extreme strip reclassifies it as uiElement.
        GalleryIndexCache.updateDimensions([relPath.lowercased(): (width: 1920, height: 40)], for: gameDir)
        #expect(GalleryIndexCache.load(for: gameDir)?.records.first?.assetClass == .uiElement)

        GalleryIndexCache.invalidate(for: gameDir)
        #expect(GalleryIndexCache.load(for: gameDir) == nil)
    }

    @Test("RenPyVersionDetector extracts save_directory from RPA-packed options.rpy and compiled options.rpyc")
    func detectsSaveDirectoryFromRPAAndRpyc() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. RPA-packed options.rpy
        let rpaGame = dir.appendingPathComponent("RPASaveDirGame", isDirectory: true)
        try FileManager.default.createDirectory(at: rpaGame.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        let optionsData = Data("define config.save_directory = \"PackedVN-1700000000\"\n".utf8)
        let rpa = try buildRPA30Archive(entries: [("options.rpy", optionsData)])
        try rpa.write(to: rpaGame.appendingPathComponent("game/scripts.rpa"))
        #expect(RenPyVersionDetector.parseConfiguredSaveDirName(in: rpaGame) == "PackedVN-1700000000")

        // 2. Compiled-only options.rpyc (RENPY RPC2 slot 1)
        let rpycGame = dir.appendingPathComponent("RpycSaveDirGame", isDirectory: true)
        try FileManager.default.createDirectory(at: rpycGame.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        let fakePickle = Data("..save_directory\0\0\"SampleVNR\"\0..".utf8)
        let deflated = try ZlibCodec.deflate(fakePickle, rawDeflate: false)
        var rpc2 = Data("RENPY RPC2".utf8)
        let dataOffset: UInt32 = 10 + 12 + 12
        rpc2.appendUInt32LE(1) // slot 1
        rpc2.appendUInt32LE(dataOffset)
        rpc2.appendUInt32LE(UInt32(deflated.count))
        rpc2.appendUInt32LE(0) // end slot
        rpc2.appendUInt32LE(0)
        rpc2.appendUInt32LE(0)
        rpc2.append(deflated)
        try rpc2.write(to: rpycGame.appendingPathComponent("game/options.rpyc"))
        #expect(RenPyVersionDetector.parseConfiguredSaveDirName(in: rpycGame) == "SampleVNR")
    }

    @Test("Save correlation survives timestamp changes, episode upgrades, and SMB-to-Local switches")
    func saveCorrelationAcrossUpgradesAndSources() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LibraryStore(rootDir: dir.appendingPathComponent("store", isDirectory: true))
        let fm = FileManager.default

        // Case 1: Regenerated config.save_directory timestamp
        let v1Dir = dir.appendingPathComponent("NovelV1", isDirectory: true)
        try fm.createDirectory(at: v1Dir.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        try "define config.save_directory = \"MyNovel-1700000001\"\n".write(
            to: v1Dir.appendingPathComponent("game/options.rpy"),
            atomically: true,
            encoding: .utf8
        )
        let first = try store.importGameFolder(from: v1Dir)
        let firstSaveDir = store.saveDirectory(for: first)
        try fm.createDirectory(at: firstSaveDir, withIntermediateDirectories: true)
        try Data("slot".utf8).write(to: firstSaveDir.appendingPathComponent("1-1-LT1.save"))
        try store.deleteGame(first, deleteSaves: false)

        let v2Dir = dir.appendingPathComponent("NovelV2", isDirectory: true)
        try fm.createDirectory(at: v2Dir.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        try "define config.save_directory = \"MyNovel-1800000099\"\n".write(
            to: v2Dir.appendingPathComponent("game/options.rpy"),
            atomically: true,
            encoding: .utf8
        )
        let second = try store.importGameFolder(from: v2Dir)
        #expect(store.saveDirectory(for: second) == firstSaveDir)
        try store.deleteGame(second, deleteSaves: true)

        // Case 2: No config.save_directory, SMB Episode 8 -> Local Episode 9
        let smbFolder = store.gamesDir.appendingPathComponent("SampleVN-Episode-8-pc", isDirectory: true)
        try fm.createDirectory(at: smbFolder.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        try "label start:\n    pass\n".write(
            to: smbFolder.appendingPathComponent("game/script.rpy"),
            atomically: true,
            encoding: .utf8
        )
        let smbGame = GameEntry(
            displayName: "SampleVN-Episode-8-pc",
            folderName: "SampleVN-Episode-8-pc",
            remoteSource: SMBGameSource(serverID: UUID(), host: "192.0.2.10", share: "Games", remotePath: "SampleVN-Episode-8-pc"),
            saveIdentifier: "SampleVNEp8"
        )
        try store.saveGames([smbGame])
        let smbSaveDir = store.saveDirectory(for: smbGame)
        try fm.createDirectory(at: smbSaveDir, withIntermediateDirectories: true)
        try Data("ep8save".utf8).write(to: smbSaveDir.appendingPathComponent("1-2-LT1.save"))
        try store.deleteGame(smbGame, deleteSaves: false)

        let localEp9 = dir.appendingPathComponent("SampleVN-Episode-9-pc", isDirectory: true)
        try fm.createDirectory(at: localEp9.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        try "label start:\n    pass\n".write(
            to: localEp9.appendingPathComponent("game/script.rpy"),
            atomically: true,
            encoding: .utf8
        )
        let reimportedEp9 = try store.importGameFolder(from: localEp9)
        #expect(store.saveDirectory(for: reimportedEp9) == smbSaveDir)
    }

    @Test("refreshAllArtwork re-detects script covers while keeping custom covers, and SettingsSearch finds splash")
    func refreshAllArtworkAndSettingsSearch() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LibraryStore(rootDir: dir)
        let fm = FileManager.default
        let realArt = try makeTestPNG(width: 240, height: 140) { x, y in
            [UInt8((x * 5) % 256), UInt8((y * 3) % 256), 210, 255]
        }

        let gDir = store.gamesDir.appendingPathComponent("RefreshArtGame", isDirectory: true)
        let artDir = gDir.appendingPathComponent("game/art", isDirectory: true)
        try fm.createDirectory(at: artDir, withIntermediateDirectories: true)
        try "define gui.main_menu_background = \"art/new_menu.png\"\n".write(
            to: gDir.appendingPathComponent("game/gui.rpy"),
            atomically: true,
            encoding: .utf8
        )
        try realArt.write(to: artDir.appendingPathComponent("new_menu.png"))

        let game = GameEntry(
            displayName: "Refresh Art Game",
            folderName: "RefreshArtGame",
            coverRelativePath: nil,
            customCoverPath: ".renplay_custom_cover.png"
        )
        try store.saveGames([game])

        let summary = store.refreshAllArtwork()
        #expect(summary.totalGames == 1)
        #expect(summary.updatedCount == 1)
        #expect(summary.smbOfflineCount == 0)

        let reloaded = store.loadGames().first
        #expect(reloaded?.coverRelativePath == "game/art/new_menu.png")
        #expect(reloaded?.customCoverPath == ".renplay_custom_cover.png")

        #expect(SettingsSearchCatalog.search("splash").contains { $0.id == "refresh-artwork" })
    }

    @Test("RenPyVersionDetector.parseGameName reads config.name, build.name, RPA-packed options, and ignores placeholders")
    func detectsGameNameFromOptions() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LibraryStore(rootDir: dir.appendingPathComponent("store", isDirectory: true))
        let fm = FileManager.default

        let looseGame = dir.appendingPathComponent("SampleVN-Episode-9-pc", isDirectory: true)
        try fm.createDirectory(at: looseGame.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        try """
        define config.name = _("Sample VN")
        define build.name = "SampleVN"
        """.write(to: looseGame.appendingPathComponent("game/options.rpy"), atomically: true, encoding: .utf8)
        #expect(RenPyVersionDetector.parseGameName(in: looseGame) == "Sample VN")

        let imported = try store.importGameFolder(from: looseGame)
        #expect(imported.displayName == "Sample VN")

        let buildNameGame = dir.appendingPathComponent("BuildFallback-1.0-pc", isDirectory: true)
        try fm.createDirectory(at: buildNameGame.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        try """
        define config.name = _("A Ren'Py Game")
        define build.name = "Skyward Chronicles"
        """.write(to: buildNameGame.appendingPathComponent("game/options.rpy"), atomically: true, encoding: .utf8)
        #expect(RenPyVersionDetector.parseGameName(in: buildNameGame) == "Skyward Chronicles")

        let rpaGame = dir.appendingPathComponent("PackedTitle-pc", isDirectory: true)
        try fm.createDirectory(at: rpaGame.appendingPathComponent("game", isDirectory: true), withIntermediateDirectories: true)
        let rpa = try buildRPA30Archive(entries: [
            ("options.rpy", Data("define config.name = \"Midnight Arcade\"\n".utf8)),
        ])
        try rpa.write(to: rpaGame.appendingPathComponent("game/scripts.rpa"))
        #expect(RenPyVersionDetector.parseGameName(in: rpaGame) == "Midnight Arcade")
    }

    @Test("RpycInspector extracts metadata and cover definitions from compiled-only .rpyc files")
    func rpycInspectorExtractsCompiledMetadataAndCovers() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        func packRPC2(_ pickle: Data) throws -> Data {
            let deflated = try ZlibCodec.deflate(pickle, rawDeflate: false)
            var out = Data("RENPY RPC2".utf8)
            let dataOffset: UInt32 = 10 + 12 + 12
            out.appendUInt32LE(1)
            out.appendUInt32LE(dataOffset)
            out.appendUInt32LE(UInt32(deflated.count))
            out.appendUInt32LE(0)
            out.appendUInt32LE(0)
            out.appendUInt32LE(0)
            out.append(deflated)
            return out
        }

        func appendShortUnicode(_ pk: inout Data, _ s: String) {
            let utf8 = Array(s.utf8)
            pk.append(0x8C) // SHORT_BINUNICODE
            pk.append(UInt8(utf8.count))
            pk.append(contentsOf: utf8)
        }

        func appendDefineNode(_ pk: inout Data, store: String, varname: String, codeExpr: String) {
            appendShortUnicode(&pk, "renpy.ast")
            appendShortUnicode(&pk, "Define")
            pk.append(0x93) // STACK_GLOBAL
            pk.append(0x29) // EMPTY_TUPLE
            pk.append(0x81) // NEWOBJ
            pk.append(0x4E) // NONE
            pk.append(0x7D) // EMPTY_DICT
            appendShortUnicode(&pk, "store")
            appendShortUnicode(&pk, store)
            pk.append(0x73) // SETITEM
            appendShortUnicode(&pk, "varname")
            appendShortUnicode(&pk, varname)
            pk.append(0x73) // SETITEM
            appendShortUnicode(&pk, "code")
            appendShortUnicode(&pk, "renpy.ast")
            appendShortUnicode(&pk, "PyCode")
            pk.append(0x93) // STACK_GLOBAL
            pk.append(0x29) // EMPTY_TUPLE
            pk.append(0x81) // NEWOBJ
            pk.append(0x4B); pk.append(1) // BININT1(1)
            appendShortUnicode(&pk, codeExpr)
            pk.append(0x86) // TUPLE2
            pk.append(0x62) // BUILD PyCode
            pk.append(0x73) // SETITEM
            pk.append(0x86) // TUPLE2 (None, dict)
            pk.append(0x62) // BUILD Define
        }

        // Build options.rpyc with Define nodes for config.name, config.version, config.save_directory
        var optPk = Data([0x80, 0x04, 0x5D]) // PROTO 4, EMPTY_LIST
        appendDefineNode(&optPk, store: "store.config", varname: "name", codeExpr: "_(\"Starlight VN\")")
        optPk.append(0x61) // APPEND
        appendDefineNode(&optPk, store: "store.config", varname: "version", codeExpr: "\"2.5\"")
        optPk.append(0x61)
        appendDefineNode(&optPk, store: "store.config", varname: "save_directory", codeExpr: "\"StarlightVN-1700000000\"")
        optPk.append(0x61)
        optPk.append(0x2E) // STOP

        // Build gui.rpyc with Define node for gui.main_menu_background
        var guiPk = Data([0x80, 0x04, 0x5D])
        appendDefineNode(&guiPk, store: "store.gui", varname: "main_menu_background", codeExpr: "\"custom/menu_rpyc.png\"")
        guiPk.append(0x61)
        guiPk.append(0x2E)

        let store = LibraryStore(rootDir: dir.appendingPathComponent("store", isDirectory: true))
        let gameDir = store.gamesDir.appendingPathComponent("Starlight-v2.5-pc", isDirectory: true)
        let gameSub = gameDir.appendingPathComponent("game", isDirectory: true)
        try FileManager.default.createDirectory(at: gameSub, withIntermediateDirectories: true)

        let optRpycData = try packRPC2(optPk)
        try optRpycData.write(to: gameSub.appendingPathComponent("options.rpyc"))
        try packRPC2(guiPk).write(to: gameSub.appendingPathComponent("gui.rpyc"))

        let synthetic = RpycInspector.extractSyntheticScript(from: optRpycData)
        #expect(synthetic?.contains("define config.name = _(\"Starlight VN\")") == true)
        #expect(RenPyVersionDetector.parseGameName(in: gameDir) == "Starlight VN")
        #expect(RenPyVersionDetector.parseGameVersion(in: gameDir) == "2.5")
        #expect(RenPyVersionDetector.parseConfiguredSaveDirName(in: gameDir) == "StarlightVN-1700000000")

        let coverCands = ArtworkInspector.discoverScriptCoverCandidates(inGameDir: gameSub)
        #expect(coverCands.primaryPaths.contains("custom/menu_rpyc.png"))

        let entry = GameEntry(displayName: "Starlight-v2.5-pc", folderName: "Starlight-v2.5-pc")
        try store.saveGames([entry])
        let summary = store.refreshAllMetadata(updateTitles: true)
        #expect(summary.totalGames == 1)
        #expect(summary.titlesUpdated == 1)
        #expect(summary.versionsUpdated == 1)

        let reloaded = store.loadGames().first
        #expect(reloaded?.displayName == "Starlight VN")
        #expect(reloaded?.gameVersion == "2.5")
        #expect(SettingsSearchCatalog.search("metadata").contains { $0.id == "refresh-metadata" })
        #expect(SettingsSearchCatalog.search("rpyc").contains { $0.id == "refresh-metadata" })
    }

    @Test("GameVersionFormatter normalizes numeric and episodic versions without bogus v prefixes")
    func gameVersionFormattingAndExtraction() throws {
        // Numeric and already-prefixed versions
        #expect(GameVersionFormatter.displayLabel(for: "1.0") == "v1.0")
        #expect(GameVersionFormatter.displayLabel(for: "0.9.5") == "v0.9.5")
        #expect(GameVersionFormatter.displayLabel(for: "0.5a") == "v0.5a")
        #expect(GameVersionFormatter.displayLabel(for: "0.8.2-beta") == "v0.8.2-beta")
        #expect(GameVersionFormatter.displayLabel(for: "0.12 (Public)") == "v0.12 (Public)")
        #expect(GameVersionFormatter.displayLabel(for: "v1.2") == "v1.2")
        #expect(GameVersionFormatter.displayLabel(for: "vv1.2") == "v1.2")
        #expect(GameVersionFormatter.displayLabel(for: "V0.9") == "v0.9")
        #expect(GameVersionFormatter.displayLabel(for: "v 1.0") == "v1.0")
        #expect(GameVersionFormatter.displayLabel(for: "ver. 2.1") == "v2.1")
        #expect(GameVersionFormatter.displayLabel(for: "Version 1.3") == "v1.3")

        // Episodic / chapter / volume / stage versions (no bogus v prefix)
        #expect(GameVersionFormatter.displayLabel(for: "chapter9") == "Chapter 9")
        #expect(GameVersionFormatter.displayLabel(for: "chapter-9") == "Chapter 9")
        #expect(GameVersionFormatter.displayLabel(for: "Chapter 9") == "Chapter 9")
        #expect(GameVersionFormatter.displayLabel(for: "ch-9") == "Ch 9")
        #expect(GameVersionFormatter.displayLabel(for: "vol9") == "Vol 9")
        #expect(GameVersionFormatter.displayLabel(for: "volume9") == "Volume 9")
        #expect(GameVersionFormatter.displayLabel(for: "ep9") == "Ep 9")
        #expect(GameVersionFormatter.displayLabel(for: "episode2.1") == "Episode 2.1")
        #expect(GameVersionFormatter.displayLabel(for: "ep-2") == "Ep 2")
        #expect(GameVersionFormatter.displayLabel(for: "season-2-ep-3") == "Season 2 Ep 3")
        #expect(GameVersionFormatter.displayLabel(for: "s2e3") == "S2E3")
        #expect(GameVersionFormatter.displayLabel(for: "part-3") == "Part 3")
        #expect(GameVersionFormatter.displayLabel(for: "act2") == "Act 2")
        #expect(GameVersionFormatter.displayLabel(for: "build-42") == "Build 42")
        #expect(GameVersionFormatter.displayLabel(for: "beta-2") == "Beta 2")
        #expect(GameVersionFormatter.displayLabel(for: "demo") == "Demo")
        #expect(GameVersionFormatter.displayLabel(for: "final") == "Final")
        #expect(GameVersionFormatter.displayLabel(for: "chapter-9-v1.1") == "Chapter 9 v1.1")

        // Passthrough non-numeric & empty
        #expect(GameVersionFormatter.displayLabel(for: "Director's Cut") == "Director's Cut")
        #expect(GameVersionFormatter.displayLabel(for: "2nd Edition") == "2nd Edition")
        #expect(GameVersionFormatter.displayLabel(for: "Chapter 9: Awakening") == "Chapter 9: Awakening")
        #expect(GameVersionFormatter.displayLabel(for: "   ") == nil)

        // Folder / archive fallback extraction
        #expect(GameVersionFormatter.extractVersion(fromName: "SampleVN-Episode-9-pc") == "Episode 9")
        #expect(GameVersionFormatter.extractVersion(fromName: "MyVN-chapter-9-win") == "Chapter 9")
        #expect(GameVersionFormatter.extractVersion(fromName: "Story_vol9-mac") == "Vol 9")
        #expect(GameVersionFormatter.extractVersion(fromName: "Title-ep2.1-pc") == "Ep 2.1")
        #expect(GameVersionFormatter.extractVersion(fromName: "Game-v0.8.2-pc") == "v0.8.2")
        #expect(GameVersionFormatter.extractVersion(fromName: "Game-0.12.1-linux") == "0.12.1")
        #expect(GameVersionFormatter.extractVersion(fromName: "Game-S2E4-pc") == "S2E4")
        #expect(GameVersionFormatter.extractVersion(fromName: "Cyberpunk-2077-pc") == nil)
        #expect(GameVersionFormatter.extractVersion(fromName: "Agent-47-win") == nil)

        // GameEntry.formattedVersion & parseGameVersion enhancements
        let entry = GameEntry(displayName: "Story", folderName: "Story", gameVersion: "episode2.1")
        #expect(entry.formattedVersion == "Episode 2.1")

        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gameSub = dir.appendingPathComponent("game", isDirectory: true)
        try FileManager.default.createDirectory(at: gameSub, withIntermediateDirectories: true)

        try "define config.version = 0.5\n".write(
            to: gameSub.appendingPathComponent("options.rpy"),
            atomically: true,
            encoding: .utf8
        )
        #expect(RenPyVersionDetector.parseGameVersion(in: dir) == "0.5")

        try "define build.version = \"chapter-9\"\n".write(
            to: gameSub.appendingPathComponent("options.rpy"),
            atomically: true,
            encoding: .utf8
        )
        #expect(RenPyVersionDetector.parseGameVersion(in: dir) == "chapter-9")

        try "define config.name = \"NoVersion\"\n".write(
            to: gameSub.appendingPathComponent("options.rpy"),
            atomically: true,
            encoding: .utf8
        )
        #expect(RenPyVersionDetector.parseGameVersion(in: dir, fallbackName: "NoVersion-vol9-pc") == "Vol 9")
    }

    @Test("SMBPooledReader trips offline circuit breaker on invalid config and resets cleanly")
    func testSMBPooledReaderCircuitBreaker() {
        let source = SMBGameSource(
            serverID: UUID(),
            host: "   ",
            port: 445,
            share: "",
            remotePath: "",
            username: "",
            domain: "",
            isGuest: true
        )
        let reader = SMBPooledReader(source: source, password: "", offlineCooldown: 60)
        #expect(reader.currentOfflineMessage == nil)

        let entry = SMBIndexEntry(logicalPath: "images/a.png", backing: .loose(smbRelPath: "game/images/a.png", size: 10))
        #expect(throws: SMBError.self) {
            _ = try reader.readManifestEntry(entry)
        }
        #expect(reader.currentOfflineMessage != nil)

        reader.resetOfflineState()
        #expect(reader.currentOfflineMessage == nil)

        reader.tripOffline(reason: "Remote drive unmounted")
        #expect(reader.currentOfflineMessage == "Remote drive unmounted")
        reader.close()
    }
}
