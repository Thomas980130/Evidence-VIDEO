//
//  LoopbackMediaProxy.swift
//  Axon View
//
//  A small loopback HTTP server for AVPlayer.  AVPlayer asks for byte ranges
//  while it parses an MP4; this proxy turns each request into a bounded read
//  from the camera's existing SSH/SFTP session.  It never opens an ssh:// URL
//  with URLSession and never buffers the whole recording.
//

import Foundation
import Network

/// A source of immutable byte ranges from a camera recording.
///
/// Implementations should perform their I/O in their own actor or background
/// task.  `read(offset:length:)` may be called concurrently for different
/// HTTP requests, but a source may serialize those reads if its SSH channel
/// requires it.  The returned data must contain no more than `length` bytes.
protocol AxonMediaRangeSource: Sendable {
    func read(offset: Int64, length: Int) async throws -> Data
    func close() async
}

/// Adapter for an existing SSH/SFTP transport.  The parent transport owns the
/// SSH client and supplies a safe, already-validated path in the closure.
struct AxonClosureMediaRangeSource: AxonMediaRangeSource, Sendable {
    private let reader: @Sendable (Int64, Int) async throws -> Data
    private let onClose: @Sendable () async -> Void

    nonisolated init(
        read: @escaping @Sendable (Int64, Int) async throws -> Data,
        onClose: @escaping @Sendable () async -> Void = {}
    ) {
        self.reader = read
        self.onClose = onClose
    }

    func read(offset: Int64, length: Int) async throws -> Data {
        try await reader(offset, length)
    }

    func close() async {
        await onClose()
    }
}

struct AxonLoopbackMedia: Sendable {
    let id: String
    let contentLength: Int64
    let contentType: String
    let source: any AxonMediaRangeSource

    nonisolated init(
        id: String,
        contentLength: Int64,
        contentType: String = "video/mp4",
        source: any AxonMediaRangeSource
    ) throws {
        guard AxonLoopbackMedia.isValidID(id), contentLength >= 0 else {
            throw AxonLoopbackMediaProxyError.invalidMedia
        }
        self.id = id
        self.contentLength = contentLength
        self.contentType = contentType.isEmpty ? "video/mp4" : contentType
        self.source = source
    }

    nonisolated static func isValidID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= 128 else { return false }
        return id.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "."
        }
    }
}

enum AxonLoopbackMediaProxyError: LocalizedError, Sendable {
    case invalidMedia
    case listenerFailed(String)
    case notRunning
    case invalidRequest
    case sourceReadFailed

    var errorDescription: String? {
        switch self {
        case .invalidMedia: "影片代理的識別碼或檔案大小無效。"
        case .listenerFailed(let detail): "無法啟動影片預覽服務：" + detail
        case .notRunning: "影片預覽服務尚未啟動。"
        case .invalidRequest: "影片預覽請求格式無效。"
        case .sourceReadFailed: "設備影片資料讀取不完整。"
        }
    }
}

/// A localhost-only HTTP/1.1 byte-range proxy.
///
/// One connection serves one request and is then closed.  This is legal for
/// AVPlayer, and makes cleanup deterministic when a Wi-Fi/SSH session drops.
/// A small chunk cache avoids re-reading MP4 headers when AVPlayer probes the
/// same range repeatedly; it is bounded by `cacheLimitBytes`.
actor AxonLoopbackMediaProxy {
    private struct RegisteredMedia {
        let contentLength: Int64
        let contentType: String
        let source: any AxonMediaRangeSource
    }

    private struct CacheKey: Hashable {
        let mediaID: String
        let chunkOffset: Int64
    }

    private struct CacheEntry {
        let data: Data
        var lastAccess: UInt64
    }

    private struct HTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
    }

    private struct ByteRange {
        let start: Int64
        let end: Int64

        var length: Int64 { end - start + 1 }
    }

    private let queue = DispatchQueue(label: "com.axon.view.loopback-media-proxy", qos: .utility)
    private let chunkSize: Int64
    private let cacheLimitBytes: Int64
    private var listener: NWListener?
    private var port: UInt16?
    private var media: [String: RegisteredMedia] = [:]
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var servingTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var cache: [CacheKey: CacheEntry] = [:]
    private var cacheBytes: Int64 = 0
    private var accessCounter: UInt64 = 0

    init(chunkSize: Int64 = 256 * 1024, cacheLimitBytes: Int64 = 8 * 1024 * 1024) {
        self.chunkSize = max(16 * 1024, min(chunkSize, 2 * 1024 * 1024))
        self.cacheLimitBytes = max(self.chunkSize, cacheLimitBytes)
    }

    /// Start the listener and return the port used by localhost.
    @discardableResult
    func start() async throws -> UInt16 {
        if let port { return port }

        let parameters = NWParameters.tcp
        // `requiredLocalEndpoint` prevents an accidental LAN-facing listener.
        // `acceptLocalOnly` is an additional guard on supported iOS releases.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.acceptLocalOnly = true

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: .any)
        } catch {
            throw AxonLoopbackMediaProxyError.listenerFailed(error.localizedDescription)
        }

        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection) }
        }

        let boundPort = try await waitForListenerReady(listener)
        port = boundPort
        return boundPort
    }

    /// Registers one immutable recording and returns its AVPlayer URL.
    func register(_ recording: AxonLoopbackMedia) async throws -> URL {
        let port = try await start()
        let previous = media.updateValue(RegisteredMedia(
            contentLength: recording.contentLength,
            contentType: recording.contentType,
            source: recording.source
        ), forKey: recording.id)
        cache = cache.filter { $0.key.mediaID != recording.id }
        recalculateCacheBytes()
        if let previous {
            await previous.source.close()
        }
        return URL(string: "http://127.0.0.1:\(port)/media/\(recording.id)")!
    }

    /// Remove one recording and close its SFTP/SSH channel.
    func unregister(id: String) async {
        guard let item = media.removeValue(forKey: id) else { return }
        cache = cache.filter { $0.key.mediaID != id }
        recalculateCacheBytes()
        await item.source.close()
    }

    /// Close the listener, all HTTP sockets, every registered source, and the
    /// bounded cache.  Call this before replacing an SSH session or AVPlayer.
    func stop() async {
        listener?.cancel()
        listener = nil
        port = nil
        let tasks = Array(servingTasks.values)
        servingTasks.removeAll()
        tasks.forEach { $0.cancel() }
        for connection in connections.values {
            connection.cancel()
        }
        connections.removeAll()
        let sources = media.values.map(\.source)
        media.removeAll()
        cache.removeAll()
        cacheBytes = 0
        for source in sources {
            await source.close()
        }
    }

    var isRunning: Bool { listener != nil && port != nil }

    private func accept(_ connection: NWConnection) {
        guard listener != nil else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.start(queue: queue)
        servingTasks[id] = Task { [weak self] in
            guard let self else { return }
            await self.serve(connection, id: id)
        }
    }

    private func serve(_ connection: NWConnection, id: ObjectIdentifier) async {
        defer {
            connection.cancel()
            connections.removeValue(forKey: id)
            servingTasks.removeValue(forKey: id)
        }

        let request: HTTPRequest
        do {
            let requestData = try await Self.readRequest(from: connection)
            request = try Self.parseRequest(requestData)
        } catch is CancellationError {
            // Cancellation is expected during stop() or when the SSH session
            // is replaced.
            return
        } catch {
            let response = Self.response(
                status: 400,
                reason: "Bad Request",
                headers: ["Content-Type": "text/plain; charset=utf-8"],
                body: Data("影片預覽請求無效。\n".utf8)
            )
            try? await Self.send(response, on: connection)
            return
        }

        do {
            try await respond(to: request, on: connection)
        } catch is CancellationError {
            // stop() closes the client socket and source sessions.
        } catch {
            // A body may already be in flight.  Closing the connection is the
            // only valid HTTP action here; sending an error response would
            // corrupt MP4 bytes AVPlayer has already received.
        }
    }

    private func respond(to request: HTTPRequest, on connection: NWConnection) async throws {
        guard request.method == "GET" || request.method == "HEAD" else {
            let response = Self.response(
                status: 405,
                reason: "Method Not Allowed",
                headers: ["Allow": "GET, HEAD", "Content-Type": "text/plain; charset=utf-8"],
                body: Data("僅支援 GET 與 HEAD。\n".utf8)
            )
            try await Self.send(response, on: connection)
            return
        }

        guard let mediaID = Self.mediaID(from: request.path),
              let item = media[mediaID] else {
            try await Self.send(
                Self.response(status: 404, reason: "Not Found", headers: [:], body: Data()),
                on: connection
            )
            return
        }

        guard item.contentLength >= 0 else {
            try await Self.send(
                Self.response(status: 500, reason: "Invalid Media", headers: [:], body: Data()),
                on: connection
            )
            return
        }

        let requestedRange: ByteRange?
        do {
            requestedRange = try Self.parseRange(
                request.headers["range"],
                contentLength: item.contentLength
            )
        } catch {
            let headers = [
                "Content-Range": "bytes */\(item.contentLength)",
                "Accept-Ranges": "bytes"
            ]
            try await Self.send(Self.response(status: 416, reason: "Range Not Satisfiable", headers: headers, body: Data()), on: connection)
            return
        }

        let byteRange = requestedRange ?? (item.contentLength == 0
            ? ByteRange(start: 0, end: -1)
            : ByteRange(start: 0, end: item.contentLength - 1))
        let partial = requestedRange != nil
        var headers = [
            "Content-Type": item.contentType,
            "Accept-Ranges": "bytes",
            "Content-Length": "\(max(0, byteRange.length))",
            "Connection": "close",
            "Cache-Control": "no-store"
        ]
        if partial {
            headers["Content-Range"] = "bytes \(byteRange.start)-\(byteRange.end)/\(item.contentLength)"
        }
        let status = partial ? 206 : 200
        try await Self.send(Self.response(status: status, reason: partial ? "Partial Content" : "OK", headers: headers, body: Data()), on: connection)

        guard request.method == "GET", byteRange.length > 0 else { return }
        try await sendBody(item: item, mediaID: mediaID, range: byteRange, on: connection)
    }

    private func sendBody(
        item: RegisteredMedia,
        mediaID: String,
        range: ByteRange,
        on connection: NWConnection
    ) async throws {
        var offset = range.start
        while offset <= range.end {
            try Task.checkCancellation()
            let expected = Int(min(chunkSize, range.end - offset + 1))
            let data = try await readChunk(
                source: item.source,
                mediaID: mediaID,
                offset: offset,
                length: expected
            )
            guard !data.isEmpty, data.count <= expected else {
                throw AxonLoopbackMediaProxyError.sourceReadFailed
            }
            try await Self.send(data, on: connection)
            offset += Int64(data.count)
            if data.count < expected {
                throw AxonLoopbackMediaProxyError.sourceReadFailed
            }
        }
    }

    private func readChunk(
        source: any AxonMediaRangeSource,
        mediaID: String,
        offset: Int64,
        length: Int
    ) async throws -> Data {
        let key = CacheKey(mediaID: mediaID, chunkOffset: offset)
        accessCounter &+= 1
        if var cached = cache[key] {
            cached.lastAccess = accessCounter
            cache[key] = cached
            return cached.data
        }

        let data = try await source.read(offset: offset, length: length)
        guard data.count <= length else { throw AxonLoopbackMediaProxyError.sourceReadFailed }
        if !data.isEmpty && Int64(data.count) <= cacheLimitBytes {
            cache[key] = CacheEntry(data: data, lastAccess: accessCounter)
            cacheBytes += Int64(data.count)
            evictCacheIfNeeded()
        }
        return data
    }

    private func evictCacheIfNeeded() {
        while cacheBytes > cacheLimitBytes, let oldest = cache.min(by: { $0.value.lastAccess < $1.value.lastAccess }) {
            cacheBytes -= Int64(oldest.value.data.count)
            cache.removeValue(forKey: oldest.key)
        }
    }

    private func recalculateCacheBytes() {
        cacheBytes = cache.values.reduce(into: Int64(0)) { $0 += Int64($1.data.count) }
    }

    private func waitForListenerReady(_ listener: NWListener) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let gate = ListenerReadyGate()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue, port > 0, gate.claim() {
                        continuation.resume(returning: port)
                    } else if gate.claim() {
                        continuation.resume(throwing: AxonLoopbackMediaProxyError.listenerFailed("未取得本機連接埠"))
                    }
                case .failed(let error):
                    if gate.claim() {
                        continuation.resume(throwing: AxonLoopbackMediaProxyError.listenerFailed(error.localizedDescription))
                    }
                case .cancelled:
                    if gate.claim() {
                        continuation.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private nonisolated static func readRequest(from connection: NWConnection) async throws -> Data {
        var result = Data()
        while result.range(of: Data("\r\n\r\n".utf8)) == nil {
            let (chunk, complete) = try await receive(from: connection)
            if let chunk { result.append(chunk) }
            guard result.count <= 64 * 1024 else { throw AxonLoopbackMediaProxyError.invalidRequest }
            if complete { break }
        }
        guard !result.isEmpty else { throw AxonLoopbackMediaProxyError.invalidRequest }
        return result
    }

    private nonisolated static func parseRequest(_ data: Data) throws -> HTTPRequest {
        guard let text = String(data: data, encoding: .utf8),
              let headerEnd = text.range(of: "\r\n\r\n") else {
            throw AxonLoopbackMediaProxyError.invalidRequest
        }
        let lines = text[..<headerEnd.lowerBound].split(separator: "\r\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.first else { throw AxonLoopbackMediaProxyError.invalidRequest }
        let requestLine = first.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard requestLine.count == 3, requestLine[2] == "HTTP/1.1" || requestLine[2] == "HTTP/1.0" else {
            throw AxonLoopbackMediaProxyError.invalidRequest
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            headers[parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] =
                parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return HTTPRequest(method: requestLine[0].uppercased(), path: requestLine[1], headers: headers)
    }

    private nonisolated static func mediaID(from path: String) -> String? {
        let rawPath = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? path
        let parts = rawPath.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0] == "media",
              let decoded = parts[1].removingPercentEncoding,
              AxonLoopbackMedia.isValidID(decoded) else { return nil }
        return decoded
    }

    private nonisolated static func parseRange(_ value: String?, contentLength: Int64) throws -> ByteRange? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes="),
              !trimmed.dropFirst("bytes=".count).contains(",") else { throw AxonLoopbackMediaProxyError.invalidRequest }
        let rangeText = trimmed.dropFirst("bytes=".count)
        let parts = rangeText.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, contentLength > 0 else { throw AxonLoopbackMediaProxyError.invalidRequest }

        if parts[0].isEmpty {
            guard let suffix = Int64(parts[1]), suffix > 0 else { throw AxonLoopbackMediaProxyError.invalidRequest }
            let length = min(suffix, contentLength)
            return ByteRange(start: contentLength - length, end: contentLength - 1)
        }

        guard let start = Int64(parts[0]), start >= 0, start < contentLength else {
            throw AxonLoopbackMediaProxyError.invalidRequest
        }
        let end: Int64
        if parts[1].isEmpty {
            end = contentLength - 1
        } else {
            guard let parsedEnd = Int64(parts[1]), parsedEnd >= start else {
                throw AxonLoopbackMediaProxyError.invalidRequest
            }
            end = min(parsedEnd, contentLength - 1)
        }
        return ByteRange(start: start, end: end)
    }

    private nonisolated static func response(
        status: Int,
        reason: String,
        headers: [String: String],
        body: Data
    ) -> Data {
        var output = Data("HTTP/1.1 \(status) \(reason)\r\n".utf8)
        for (key, value) in headers {
            output.append(contentsOf: Data("\(key): \(value)\r\n".utf8))
        }
        output.append(contentsOf: Data("\r\n".utf8))
        output.append(body)
        return output
    }

    private nonisolated static func send(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private nonisolated static func receive(from connection: NWConnection) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data?, Bool), Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, complete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (data, complete))
                }
            }
        }
    }
}

private nonisolated final class ListenerReadyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}
