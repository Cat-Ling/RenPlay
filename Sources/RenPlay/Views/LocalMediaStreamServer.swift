// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(Network)
import Foundation
import Network
import RenPlayCore

/// Lightweight loopback HTTP/1.1 byte-range server (`127.0.0.1:<ephemeral>`) so
/// AVPlayer and MobileVLCKit stream RPA-packed and SMB-hosted video/audio on demand
/// without downloading entire files first.
final class LocalMediaStreamServer: @unchecked Sendable {
    static let shared = LocalMediaStreamServer()

    private static let chunkSize = 512 * 1024
    private static let maxHeaderBytes = 16 * 1024

    private struct StreamEntry: Sendable {
        let sessionID: UUID
        let totalSize: UInt64
        let contentType: String
        let readChunk: @Sendable (UInt64, Int) throws -> Data
    }

    private struct SMBReaderKey: Hashable {
        let sessionID: UUID
        let serverID: UUID
        let share: String
        let remotePath: String
    }

    private let listenerQueue = DispatchQueue(label: "com.catling.renplay.mediastream.listener", qos: .userInitiated)
    private let streamQueue = DispatchQueue(label: "com.catling.renplay.mediastream.io", qos: .userInitiated, attributes: .concurrent)

    private let lock = NSLock()
    private var listener: NWListener?
    private var port: UInt16?
    private var startWaiters: [DispatchSemaphore] = []
    private var isStarting = false

    private var entries: [String: StreamEntry] = [:]
    private var activeConnections: [UUID: [ObjectIdentifier: NWConnection]] = [:]
    private var smbReaders: [SMBReaderKey: SMBPooledReader] = [:]

    private init() {}

    func streamURL(for item: AssetItem, sessionID: UUID) -> (url: URL, isProxied: Bool)? {
        switch item.source {
        case .loose(let url):
            return (url, false)

        case .rpa(let archiveURL, let entryPath):
            guard let archive = RPAArchiveCache.shared.archive(for: archiveURL),
                  let totalSize = archive.entryTotalSize(entryPath),
                  totalSize > 0 else {
                return nil
            }
            guard let activePort = ensureStarted() else {
                return nil
            }
            let entry = StreamEntry(
                sessionID: sessionID,
                totalSize: totalSize,
                contentType: Self.mimeType(forExtension: item.fileExtensionLower),
                readChunk: { offset, count in
                    guard let liveArchive = RPAArchiveCache.shared.archive(for: archiveURL) else {
                        throw NSError(
                            domain: "RenPlayStream",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "Archive is no longer available."]
                        )
                    }
                    return try liveArchive.readEntryRange(entryPath, offset: offset, count: count)
                }
            )
            return register(entry: entry, fileName: item.displayName, port: activePort)

        case .smb(let smbEntry, let source, let password):
            let totalSize = smbEntry.totalSize
            guard totalSize > 0 else { return nil }
            guard let activePort = ensureStarted() else {
                return nil
            }
            let reader = smbReader(for: sessionID, source: source, password: password)
            let entry = StreamEntry(
                sessionID: sessionID,
                totalSize: totalSize,
                contentType: Self.mimeType(forExtension: item.fileExtensionLower),
                readChunk: { offset, count in
                    try reader.readManifestEntryRange(smbEntry, offset: offset, count: count)
                }
            )
            return register(entry: entry, fileName: item.displayName, port: activePort)
        }
    }

    func releaseSession(_ sessionID: UUID) {
        lock.lock()
        entries = entries.filter { $0.value.sessionID != sessionID }
        let conns = activeConnections.removeValue(forKey: sessionID)
        var collectedReaders: [SMBPooledReader] = []
        let keysToRemove = smbReaders.keys.filter { $0.sessionID == sessionID }
        for key in keysToRemove {
            if let r = smbReaders.removeValue(forKey: key) {
                collectedReaders.append(r)
            }
        }
        let readersToClose = collectedReaders
        lock.unlock()

        if let conns {
            for conn in conns.values {
                conn.cancel()
            }
        }
        if !readersToClose.isEmpty {
            streamQueue.async {
                for r in readersToClose {
                    r.close()
                }
            }
        }
    }

    private func smbReader(for sessionID: UUID, source: SMBGameSource, password: String) -> SMBPooledReader {
        let key = SMBReaderKey(
            sessionID: sessionID,
            serverID: source.serverID,
            share: source.share,
            remotePath: source.remotePath
        )
        lock.lock()
        defer { lock.unlock() }
        if let existing = smbReaders[key] {
            return existing
        }
        let created = SMBPooledReader(source: source, password: password, offlineCooldown: 4)
        smbReaders[key] = created
        return created
    }

    private func register(entry: StreamEntry, fileName: String, port: UInt16) -> (url: URL, isProxied: Bool)? {
        let token = UUID().uuidString
        lock.lock()
        entries[token] = entry
        lock.unlock()

        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))
        let encodedName = fileName.addingPercentEncoding(withAllowedCharacters: allowed) ?? "media"
        guard let url = URL(string: "http://127.0.0.1:\(port)/media/\(token)/\(encodedName)") else {
            lock.lock()
            entries.removeValue(forKey: token)
            lock.unlock()
            return nil
        }
        return (url, true)
    }

    private func ensureStarted() -> UInt16? {
        lock.lock()
        if let port, listener != nil {
            lock.unlock()
            return port
        }
        let waiter = DispatchSemaphore(value: 0)
        startWaiters.append(waiter)
        let shouldStart = !isStarting
        if shouldStart {
            isStarting = true
        }
        lock.unlock()

        if shouldStart {
            do {
                let params = NWParameters.tcp
                params.requiredLocalEndpoint = NWEndpoint.hostPort(
                    host: .ipv4(.loopback),
                    port: .any
                )
                params.allowLocalEndpointReuse = true
                let newListener = try NWListener(using: params)
                newListener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        let boundPort = newListener.port?.rawValue
                        self.finishStart(listener: newListener, port: boundPort)
                    case .failed, .cancelled:
                        self.finishStart(listener: nil, port: nil)
                    default:
                        break
                    }
                }
                newListener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn)
                }
                newListener.start(queue: listenerQueue)
            } catch {
                finishStart(listener: nil, port: nil)
            }
        }

        _ = waiter.wait(timeout: .now() + 2.0)
        lock.lock()
        let resolvedPort = port
        lock.unlock()
        return resolvedPort
    }

    private func finishStart(listener newListener: NWListener?, port newPort: UInt16?) {
        lock.lock()
        if let newListener, let newPort, newPort > 0 {
            self.listener = newListener
            self.port = newPort
        } else if newListener == nil {
            self.listener = nil
            self.port = nil
        }
        self.isStarting = false
        let waiters = self.startWaiters
        self.startWaiters.removeAll()
        lock.unlock()
        for sem in waiters {
            sem.signal()
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: streamQueue)
        receiveHeaders(on: connection, buffer: Data())
    }

    private func receiveHeaders(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            var accum = buffer
            if let data, !data.isEmpty {
                accum.append(data)
            }
            let delimiter = Data("\r\n\r\n".utf8)
            if let range = accum.range(of: delimiter) {
                let headerData = accum.subdata(in: 0..<range.lowerBound)
                self.processRequest(headerData: headerData, on: connection)
                return
            }
            if isComplete || accum.count >= Self.maxHeaderBytes {
                self.sendSimpleResponse(status: "400 Bad Request", on: connection)
                return
            }
            self.receiveHeaders(on: connection, buffer: accum)
        }
    }

    private func processRequest(headerData: Data, on connection: NWConnection) {
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            sendSimpleResponse(status: "400 Bad Request", on: connection)
            return
        }
        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let requestLine = lines.first else {
            sendSimpleResponse(status: "400 Bad Request", on: connection)
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimpleResponse(status: "400 Bad Request", on: connection)
            return
        }
        let method = parts[0].uppercased()
        guard method == "GET" || method == "HEAD" else {
            sendSimpleResponse(status: "405 Method Not Allowed", on: connection)
            return
        }

        let rawPath = String(parts[1]).split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
        let pathParts = rawPath.split(separator: "/", omittingEmptySubsequences: true)
        guard pathParts.count >= 2, pathParts[0] == "media" else {
            sendSimpleResponse(status: "404 Not Found", on: connection)
            return
        }
        let token = String(pathParts[1])

        lock.lock()
        let entry = entries[token]
        lock.unlock()
        guard let entry else {
            sendSimpleResponse(status: "404 Not Found", on: connection)
            return
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if name == "range" {
                    rangeHeader = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }

        let totalSize = entry.totalSize
        let startByte: UInt64
        let endByte: UInt64
        let isPartial: Bool

        if let rangeHeader {
            guard let parsed = Self.parseByteRange(rangeHeader, totalSize: totalSize) else {
                let headers = [
                    "HTTP/1.1 416 Range Not Satisfiable",
                    "Content-Range: bytes */\(totalSize)",
                    "Accept-Ranges: bytes",
                    "Content-Length: 0",
                    "Connection: close",
                    "",
                    "",
                ].joined(separator: "\r\n")
                sendAndClose(Data(headers.utf8), on: connection)
                return
            }
            startByte = parsed.start
            endByte = parsed.end
            isPartial = true
        } else {
            startByte = 0
            endByte = totalSize - 1
            isPartial = false
        }

        let contentLength = endByte - startByte + 1
        var headerLines = [
            isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK",
            "Content-Type: \(entry.contentType)",
            "Accept-Ranges: bytes",
            "Content-Length: \(contentLength)",
            "Connection: close",
        ]
        if isPartial {
            headerLines.append("Content-Range: bytes \(startByte)-\(endByte)/\(totalSize)")
        }
        headerLines.append("")
        headerLines.append("")
        let responseHeaders = Data(headerLines.joined(separator: "\r\n").utf8)

        if method == "HEAD" {
            sendAndClose(responseHeaders, on: connection)
            return
        }

        let connID = ObjectIdentifier(connection)
        trackConnection(connection, id: connID, sessionID: entry.sessionID)

        connection.send(content: responseHeaders, completion: .contentProcessed { [weak self] err in
            guard let self else {
                connection.cancel()
                return
            }
            if err != nil {
                self.finishConnection(id: connID, sessionID: entry.sessionID, connection: connection)
                return
            }
            self.pumpNextChunk(
                token: token,
                entry: entry,
                offset: startByte,
                remaining: contentLength,
                connID: connID,
                connection: connection
            )
        })
    }

    private func pumpNextChunk(
        token: String,
        entry: StreamEntry,
        offset: UInt64,
        remaining: UInt64,
        connID: ObjectIdentifier,
        connection: NWConnection
    ) {
        guard remaining > 0 else {
            finishConnection(id: connID, sessionID: entry.sessionID, connection: connection)
            return
        }
        lock.lock()
        let stillValid = entries[token] != nil
        lock.unlock()
        guard stillValid else {
            finishConnection(id: connID, sessionID: entry.sessionID, connection: connection)
            return
        }

        let want = Int(min(UInt64(Self.chunkSize), remaining))
        let chunk: Data
        do {
            chunk = try entry.readChunk(offset, want)
        } catch {
            finishConnection(id: connID, sessionID: entry.sessionID, connection: connection)
            return
        }
        guard !chunk.isEmpty else {
            finishConnection(id: connID, sessionID: entry.sessionID, connection: connection)
            return
        }

        let nextOffset = offset + UInt64(chunk.count)
        let nextRemaining = remaining > UInt64(chunk.count) ? remaining - UInt64(chunk.count) : 0
        connection.send(content: chunk, completion: .contentProcessed { [weak self] err in
            guard let self else {
                connection.cancel()
                return
            }
            if err != nil {
                self.finishConnection(id: connID, sessionID: entry.sessionID, connection: connection)
                return
            }
            self.streamQueue.async {
                self.pumpNextChunk(
                    token: token,
                    entry: entry,
                    offset: nextOffset,
                    remaining: nextRemaining,
                    connID: connID,
                    connection: connection
                )
            }
        })
    }

    private func trackConnection(_ connection: NWConnection, id: ObjectIdentifier, sessionID: UUID) {
        lock.lock()
        var dict = activeConnections[sessionID] ?? [:]
        dict[id] = connection
        activeConnections[sessionID] = dict
        lock.unlock()
    }

    private func finishConnection(id: ObjectIdentifier, sessionID: UUID, connection: NWConnection) {
        lock.lock()
        if var dict = activeConnections[sessionID] {
            dict.removeValue(forKey: id)
            if dict.isEmpty {
                activeConnections.removeValue(forKey: sessionID)
            } else {
                activeConnections[sessionID] = dict
            }
        }
        lock.unlock()
        connection.cancel()
    }

    private func sendSimpleResponse(status: String, on connection: NWConnection) {
        let resp = [
            "HTTP/1.1 \(status)",
            "Content-Length: 0",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")
        sendAndClose(Data(resp.utf8), on: connection)
    }

    private func sendAndClose(_ data: Data, on connection: NWConnection) {
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func parseByteRange(_ header: String, totalSize: UInt64) -> (start: UInt64, end: UInt64)? {
        guard totalSize > 0 else { return nil }
        let lower = header.lowercased()
        guard lower.hasPrefix("bytes=") else { return nil }
        let spec = lower.dropFirst("bytes=".count)
            .split(separator: ",", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard let dash = spec.firstIndex(of: "-") else { return nil }
        let startStr = spec[..<dash].trimmingCharacters(in: .whitespaces)
        let endStr = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)

        if startStr.isEmpty {
            guard let suffix = UInt64(endStr), suffix > 0 else { return nil }
            let start = suffix >= totalSize ? 0 : totalSize - suffix
            return (start, totalSize - 1)
        }
        guard let start = UInt64(startStr), start < totalSize else { return nil }
        if endStr.isEmpty {
            return (start, totalSize - 1)
        }
        guard let rawEnd = UInt64(endStr), rawEnd >= start else { return nil }
        return (start, min(rawEnd, totalSize - 1))
    }

    private static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "ogv": return "video/ogg"
        case "mkv": return "video/x-matroska"
        case "avi": return "video/x-msvideo"
        case "flv": return "video/x-flv"
        case "wmv": return "video/x-ms-wmv"
        case "ts": return "video/mp2t"
        case "mpg", "mpeg": return "video/mpeg"
        case "mp3": return "audio/mpeg"
        case "ogg": return "audio/ogg"
        case "opus": return "audio/opus"
        case "flac": return "audio/flac"
        case "wav": return "audio/wav"
        case "m4a": return "audio/mp4"
        case "aac": return "audio/aac"
        default: return "application/octet-stream"
        }
    }
}
#endif
