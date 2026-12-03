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
            EngineInfo(id: "8.6.1", version: "8.6.1", frameworkName: "renpy8_6_1", pythonVersion: "3.12", sdlVersion: "SDL3", engineArchive: "8.6.1.zip"),
        ]

        let det834 = DetectedVersion(version: SemVer(major: 8, minor: 3, patch: 4), source: .vcVersionPy)
        #expect(EngineSelector.selectEngine(detected: det834, available: engines, strategy: .accurate)?.version == "8.3.7")
        #expect(EngineSelector.selectEngine(detected: det834, available: engines, strategy: .latest)?.version == "8.6.1")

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
        #expect(demo.displayName == "RenPlay Demo")
        #expect(demo.detectedEngineVersion == "8.5.3")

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
        #expect(reads[0].count == 128)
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
}
