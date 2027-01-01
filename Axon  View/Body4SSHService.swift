//
//  Body4SSHService.swift
//  Axon View
//
//  Body 4 SSH/SFTP support. This intentionally exposes only the verified,
//  normal management commands from the desktop tool. Recovery, firmware,
//  registration, binary patching, and raw shell access do not belong here.
//

import Citadel
import Combine
import CryptoKit
import Foundation
import NIOSSH
import NIOCore
import UIKit

struct Body4Endpoint: Hashable {
    let host: String
    let port: Int
    let trustedHostKey: String

    init(host: String, port: Int = 22, trustedHostKey: String) {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port
        self.trustedHostKey = trustedHostKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum Body4VideoQuality: String, CaseIterable, Identifiable {
    case sd = "SD"
    case hd = "HD"
    case fhd = "FHD"
    case qhd = "QHD"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .sd: "SD (480p)"
        case .hd: "HD (720p)"
        case .fhd: "FHD (1080p)"
        case .qhd: "QHD (2K)"
        }
    }

    nonisolated static func fromDevice(_ value: String?) -> Body4VideoQuality? {
        let normalized = (value ?? "").uppercased()
        if normalized.contains("QHD") { return .qhd }
        if normalized.contains("FHD") || normalized.contains("HIGH_HD") || normalized.contains("FULL_HD") { return .fhd }
        if normalized == "HD" || normalized.contains("LOW_HD") || normalized.hasSuffix("_HD") { return .hd }
        if normalized == "SD" || normalized.contains("LOW_SD") { return .sd }
        return nil
    }
}

struct Body4Configuration: Equatable {
    var quality: Body4VideoQuality = .qhd
    var preRollSeconds = 120
    var preRollAudioEnabled = false

    nonisolated static let allowedPreRolls = [0, 30, 60, 90, 120]
}

struct Body4DeviceSnapshot: Equatable {
    let hostname: String
    let storageTotal: Int64
    let storageUsed: Int64
    let storageAvailable: Int64
    let configuration: Body4Configuration

    var storageUsage: Double {
        guard storageTotal > 0 else { return 0 }
        return Double(storageUsed) / Double(storageTotal)
    }
}

struct Body4MediaFile: Identifiable, Hashable {
    let remotePath: String
    let size: Int64
    let modifiedAt: Date?

    nonisolated var id: String { remotePath }
    nonisolated var name: String { URL(fileURLWithPath: remotePath).lastPathComponent }
    nonisolated var isUserVisibleVideo: Bool {
        let lowerName = name.lowercased()
        guard lowerName != "thumbnail.h264", lowerName != "moov.moov" else { return false }
        return ["mp4", "mov", "m4v", "avi", "mkv", "ts", "h264", "264"].contains(
            URL(fileURLWithPath: remotePath).pathExtension.lowercased()
        )
    }

    nonisolated var supportsThumbnailPreview: Bool {
        isUserVisibleVideo && remotePath.hasPrefix("/data/evidences/")
    }
}

struct Body4TransferResult: Equatable {
    let localURL: URL
    let bytes: Int64
    let sha256: String
}

enum Body4SSHError: LocalizedError {
    case missingEndpoint
    case invalidPort
    case missingTrustedHostKey
    case invalidTrustedHostKey
    case notConnected
    case unsupportedPath
    case invalidPreRoll
    case invalidDevice
    case invalidConfiguration
    case rootAccessUnavailable
    case privilegedCommandFailed
    case downloadFailed(String)
    case liveViewUnavailable(String)
    case previewUnavailable
    case mediaListTimedOut
    case mediaListIncomplete(String)

    var errorDescription: String? {
        switch self {
        case .missingEndpoint: "請輸入設備的 SSH 位址。"
        case .invalidPort: "SSH 連接埠必須介於 1 到 65535。"
        case .missingTrustedHostKey: "請輸入已驗證的 SSH 主機金鑰。"
        case .invalidTrustedHostKey: "SSH 主機金鑰格式無效。"
        case .notConnected: "尚未建立 Body 4 SSH 連線。"
        case .unsupportedPath: "只允許操作設備媒體目錄內的檔案。"
        case .invalidPreRoll: "不支援的預錄秒數。"
        case .invalidDevice: "此 SSH 主機不是已驗證的 Body 4 攝影機。"
        case .invalidConfiguration: "無法從設備讀取有效的 Body 4 攝影機設定。"
        case .rootAccessUnavailable: "設備未接受管理員 SSH 權限驗證。"
        case .privilegedCommandFailed: "Body 4 管理指令執行失敗。"
        case .downloadFailed(let detail): "影片下載失敗：\(detail)"
        case .liveViewUnavailable(let detail): "Body 4 即時畫面未啟動：\(detail)"
        case .previewUnavailable: "無法讀取這段影片的低流量預覽。"
        case .mediaListTimedOut:
            "讀取 Body 4 影片清單逾時（90 秒）：設備的 SSH find/stat 沒有完成。請確認相機 Wi-Fi、SSH 服務與媒體目錄。"
        case .mediaListIncomplete(let detail):
            "讀取 Body 4 影片清單未完成：\(detail)。請重新連線後再試。"
        }
    }
}

private struct Body4LiveSession {
    nonisolated let token: String

    nonisolated init() {
        token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    nonisolated var base: String { "/tmp/axonview_body4_live_\(token)" }
    nonisolated var fifo: String { "\(base).h264" }
    nonisolated var pid: String { "\(base).pid" }
    nonisolated var log: String { "\(base).log" }
    nonisolated var bootLog: String { "\(base).boot.log" }
    nonisolated var worker: String { "\(base).worker.sh" }
}

/// Lets a teardown completion and a timeout race without making either task a
/// structured child of the waiting actor. A task group would still wait for a
/// hung SSH close when leaving scope, which defeats the timeout.
private actor Body4TeardownWaitGate {
    private var resumed = false

    func resume(_ continuation: CheckedContinuation<Void, Never>) {
        guard !resumed else { return }
        resumed = true
        continuation.resume()
    }
}

/// Races a cancellable SSH child-channel task against a short deadline without
/// making the caller wait for a firmware-side FIFO that never produces bytes.
/// The result distinguishes a normally closed exec channel from the recovery
/// path that must close the underlying TCP connection.
private actor Body4TaskCompletionGate {
    private var resumed = false

    func resume(
        _ value: Bool,
        continuation: CheckedContinuation<Bool, Never>
    ) {
        guard !resumed else { return }
        resumed = true
        continuation.resume(returning: value)
    }
}

actor Body4SSHTransport {
    private var client: SSHClient?
    // Body 4 accepts the desktop tool's single TCP transport with sequential
    // PTY/exec channels. Do not open another TCP client for a live reader:
    // its constrained SSH daemon can reject it while the management client is
    // still authenticated.
    private var liveClient: SSHClient?
    private var liveUsesManagementClient = false
    private var username = ""
    private var rootPassword = ""
    private var endpoint: Body4Endpoint?
    private var connectionID: UUID?
    private var liveConnectionID: UUID?
    private var liveReadTask: Task<Void, Never>?
    private var liveCleanupCommand: String?
    private var liveSession: Body4LiveSession?
    private var lastLiveStartupDetail: String?
    private var liveStartupID: UUID?
    private var liveTeardownTask: Task<Void, Never>?
    private var liveTeardownID: UUID?
    private var liveTeardownInProgress = false
    private var mediaScanID: UUID?
    private var mediaScanConnectionID: UUID?
    private(set) var serialNumber: String?

    func connect(endpoint: Body4Endpoint, username: String, password: String) async throws -> String {
        await disconnect()
        guard !endpoint.host.isEmpty else { throw Body4SSHError.missingEndpoint }
        guard (1...65535).contains(endpoint.port) else { throw Body4SSHError.invalidPort }
        let connectedClient = try await Self.connectClient(
            endpoint: endpoint,
            username: username,
            password: password
        )
        client = connectedClient
        connectionID = UUID()
        self.username = username
        rootPassword = password
        self.endpoint = endpoint

        do {
            let identity = try await run(Body4Command.identity)
            guard identity.contains("AXON_DEVICE") else { throw Body4SSHError.invalidDevice }
            serialNumber = Body4ConfigurationDecoder.serialNumber(from: identity)
            // A process termination can happen before stopLiveView() gets a
            // chance to remove its device-side FIFO and GStreamer worker. The
            // in-memory session is then gone, so clean only the UUID-scoped
            // artifacts created by this app before exposing the connection to
            // the rest of the UI. This is deliberately best-effort: stale
            // cleanup must never turn an otherwise valid SSH connection into
            // a failed reconnect.
            // Avoid opening an extra PTY on every healthy connection. A
            // lightweight non-privileged probe only escalates when a stale
            // app-owned PID file is actually present.
            let staleMarker = try? await run(Body4Command.staleLiveSessionProbe, maxResponseSize: 256)
            if staleMarker?.contains("STALE_LIVE") == true {
                _ = try? await runAsRoot(
                    Body4Command.recoverStaleLiveSessions,
                    maxResponseSize: 8 * 1024
                )
            }
            return Body4ConfigurationDecoder.hostname(from: identity) ?? "BODY 4"
        } catch {
            try? await connectedClient.close()
            client = nil
            connectionID = nil
            self.username = ""
            rootPassword = ""
            self.endpoint = nil
            serialNumber = nil
            throw error
        }
    }

    private static func hostKeyValidator(for value: String) -> SSHHostKeyValidator {
        guard !value.isEmpty,
              let key = try? NIOSSHPublicKey(openSSHPublicKey: value) else {
            return .trustedKeys([])
        }
        return .trustedKeys([key])
    }

    private static func connectClient(
        endpoint: Body4Endpoint,
        username: String,
        password: String
    ) async throws -> SSHClient {
        var settings = SSHClientSettings(
            host: endpoint.host,
            port: endpoint.port,
            authenticationMethod: { .passwordBased(username: username, password: password) },
            hostKeyValidator: hostKeyValidator(for: endpoint.trustedHostKey)
        )
        settings.connectTimeout = TimeAmount.seconds(12)
        settings.algorithms = AxonSSHAlgorithmProfile.supported
        return try await SSHClient.connect(to: settings)
    }

    func disconnect() async {
        // Stop owns FIFO cleanup. Keep the current connection identity until
        // that step has either finished or deliberately failed, then invalidate
        // it below so a delayed recovery cannot recreate a client after the
        // user has disconnected.
        guard let closingClient = client else {
            await abandonSession()
            return
        }
        // Opening another channel beside the FIFO reader is not safe on this
        // firmware, so an active live session is judged by its socket only;
        // stopLiveView already bounds its own waits.
        let isUsable = liveSession == nil
            ? await SSHDeadline.answers(closingClient, within: 4)
            : linkStatus() == .open
        guard isUsable else {
            await abandonSession()
            return
        }
        await stopLiveView()
        defer {
            client = nil
            connectionID = nil
            username = ""
            rootPassword = ""
            endpoint = nil
            serialNumber = nil
        }
        await SSHDeadline.close(client)
    }

    /// Drops a dead session locally. Nothing is sent to the camera; the next
    /// connection removes any stale app-owned live files.
    func abandonSession() async {
        let clients = [client, liveClient]
        liveReadTask?.cancel()
        liveReadTask = nil
        liveClient = nil
        liveUsesManagementClient = false
        liveConnectionID = nil
        liveStartupID = nil
        liveCleanupCommand = nil
        liveSession = nil
        lastLiveStartupDetail = nil
        mediaScanID = nil
        mediaScanConnectionID = nil
        client = nil
        connectionID = nil
        username = ""
        rootPassword = ""
        endpoint = nil
        serialNumber = nil
        for closing in clients { await SSHDeadline.close(closing) }
    }

    /// A live teardown or cancelled scan may be replacing the TCP client.
    func linkStatus() -> SSHLinkStatus {
        if client == nil, liveTeardownInProgress { return .open }
        return SSHLinkStatus.current(for: client)
    }

    func sessionAnswers() async -> Bool {
        guard let client else { return liveTeardownInProgress }
        return await SSHDeadline.answers(client, within: 5)
    }

    func refreshSnapshot() async throws -> Body4DeviceSnapshot {
        let configText = try await runAsRoot(Body4Command.readConfiguration)
        let storageText = try await run(Body4Command.readStorage)
        let identityText = try await run(Body4Command.identity)
        let config = try Body4ConfigurationDecoder.decode(configText)
        let storage = Body4ConfigurationDecoder.decodeStorage(storageText)
        let hostname = Body4ConfigurationDecoder.hostname(from: identityText) ?? "BODY 4"
        return Body4DeviceSnapshot(
            hostname: hostname,
            storageTotal: storage.total,
            storageUsed: storage.used,
            storageAvailable: storage.available,
            configuration: config
        )
    }

    func apply(configuration: Body4Configuration) async throws -> Body4DeviceSnapshot {
        guard Body4Configuration.allowedPreRolls.contains(configuration.preRollSeconds) else {
            throw Body4SSHError.invalidPreRoll
        }
        _ = try await runAsRoot(Body4Command.apply(configuration))
        let snapshot = try await refreshSnapshot()
        guard snapshot.configuration.quality == configuration.quality,
              snapshot.configuration.preRollSeconds == configuration.preRollSeconds,
              snapshot.configuration.preRollAudioEnabled == configuration.preRollAudioEnabled else {
            throw Body4SSHError.invalidDevice
        }
        return snapshot
    }

    func listMedia(
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> [Body4MediaFile] {
        guard liveSession == nil, !liveTeardownInProgress else {
            throw Body4SSHError.mediaListIncomplete("即時畫面仍在停止或使用 SSH channel，請稍候再讀取影片")
        }
        // Match the working desktop manager: run the non-PTY media scan on
        // the already authenticated management connection. Opening a second
        // TCP SSH session for every refresh exhausts some Body 4 daemons and
        // leaves a slow `find` running after the UI has retried.
        guard let client,
              let connectionID else { throw Body4SSHError.notConnected }
        let scanID = UUID()
        mediaScanID = scanID
        mediaScanConnectionID = connectionID
        defer {
            if mediaScanID == scanID {
                mediaScanID = nil
                mediaScanConnectionID = nil
            }
        }
        let maximumResponseBytes = 4 * 1024 * 1024
        var response = Data()
        var pendingLine = ""
        var standardError = ""

        do {
            let stream = try await client.executeCommandStream(Body4Command.listMedia)
            for try await output in stream {
                try Task.checkCancellation()
                switch output {
                case .stdout(let buffer):
                    let chunk = Data(buffer.readableBytesView)
                    guard response.count + chunk.count <= maximumResponseBytes else {
                        throw Body4SSHError.mediaListIncomplete("設備回傳超過 4 MiB，已停止以保護 App")
                    }
                    response.append(chunk)
                    pendingLine.append(String(decoding: chunk, as: UTF8.self))
                    while let newline = pendingLine.firstIndex(of: "\n") {
                        let line = String(pendingLine[..<newline])
                        pendingLine.removeSubrange(...newline)
                        if let title = Body4Command.mediaScanProgress(for: line) {
                            progress(title)
                        }
                    }
                case .stderr(let buffer):
                    standardError.append(String(buffer: buffer))
                    if standardError.utf8.count > 2_048 {
                        standardError = String(standardError.suffix(2_048))
                    }
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as Body4SSHError {
            throw error
        } catch {
            let detail = Self.shortError(error.localizedDescription)
            throw Body4SSHError.mediaListIncomplete(
                detail.isEmpty ? "SSH exec 通道已中斷" : "SSH exec 通道失敗：\(detail)"
            )
        }

        let text = String(decoding: response, as: UTF8.self)
        guard text.contains("MEDIA_SCAN|DONE") else {
            let detail = Body4Command.mediaScanDetail(in: text, standardError: standardError)
            throw Body4SSHError.mediaListIncomplete(detail)
        }

        // Keep a malformed or unexpectedly large device response from
        // creating thousands of SwiftUI rows in one update.
        let reportedCount = text.split(separator: "\n")
            .first(where: { $0.hasPrefix("COUNT|") })
            .flatMap { Int($0.dropFirst("COUNT|".count)) }
        var media: [Body4MediaFile] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count == 4,
                  parts[0] == "FILE",
                  let size = Int64(parts[1]),
                  size >= 0,
                  let modified = TimeInterval(parts[2]),
                  modified.isFinite else {
                continue
            }
            let path = String(parts[3])
            guard Body4Command.isMediaPath(path) else { continue }
            media.append(
                Body4MediaFile(
                    remotePath: path,
                    size: size,
                    modifiedAt: Date(timeIntervalSince1970: modified)
                )
            )
        }
        media.sort { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
        if media.count > 250 {
            media = Array(media.prefix(250))
        }
        if let reportedCount, reportedCount > 0, media.isEmpty {
            throw Body4SSHError.mediaListIncomplete(
                "設備回傳 \(reportedCount) 筆檔案，但沒有任何路徑通過 App 的媒體安全驗證"
            )
        }
        return media
    }

    /// Stops a prior `find`/`stat` scan before another refresh or before the
    /// UI reports a hard timeout. Citadel does not expose the exec child
    /// channel created by executeCommandStream, so the only deterministic
    /// escape from a hung embedded find is to close the current TCP client.
    /// A replacement is opened only after that close and becomes the sole
    /// management connection.
    @discardableResult
    func cancelMediaScanAndReconnectIfNeeded() async -> Bool {
        guard mediaScanID != nil else { return client != nil }
        let scanConnectionID = mediaScanConnectionID
        mediaScanID = nil
        mediaScanConnectionID = nil
        let staleClient = client
        client = nil
        try? await staleClient?.close()

        guard let scanConnectionID,
              connectionID == scanConnectionID,
              let endpoint,
              !username.isEmpty,
              !rootPassword.isEmpty else {
            return false
        }
        guard let replacementClient = try? await Self.connectClient(
            endpoint: endpoint,
            username: username,
            password: rootPassword
        ) else { return false }
        guard connectionID == scanConnectionID else {
            try? await replacementClient.close()
            return false
        }
        client = replacementClient
        return true
    }

    func download(_ media: Body4MediaFile, progress: @escaping @Sendable (AxonTransferProgress) -> Void = { _ in }) async throws -> Body4TransferResult {
        guard Body4Command.isMediaPath(media.remotePath) else { throw Body4SSHError.unsupportedPath }
        guard let client else { throw Body4SSHError.notConnected }

        let expectedBytes: Int64
        do {
            expectedBytes = try await downloadUsingSFTP(media, client: client, progress: progress)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            let sftpDetail = error.localizedDescription
            do {
                expectedBytes = try await downloadUsingSSHStream(media, client: client, progress: progress)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw Body4SSHError.downloadFailed(
                    "SFTP：\(Self.shortError(sftpDetail))；SSH cat：\(Self.shortError(error.localizedDescription))"
                )
            }
        }

        // Finalization is local: a hash or save failure must not download the
        // recording again. The verified partial stays available for a retry.
        let (destination, temporary) = try Self.downloadDestination(for: media.remotePath)
        do {
            let saved = try Body3DownloadCompletion.finish(
                temporary: temporary, destination: destination, expectedBytes: expectedBytes
            )
            return Body4TransferResult(localURL: saved.localURL, bytes: saved.bytes, sha256: saved.sha256)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw Body4SSHError.downloadFailed(
                "資料已接收，但本機驗證或儲存失敗：\(Self.shortError(error.localizedDescription))。已保留暫存檔，請重試。"
            )
        }
    }

    /// Closes only a stalled transfer's connection; no remote cleanup.
    func interruptMediaConnection() async {
        let interruptedClient = client
        client = nil
        await SSHDeadline.close(interruptedClient)
    }

    private func downloadUsingSFTP(
        _ media: Body4MediaFile,
        client: SSHClient,
        progress: @escaping @Sendable (AxonTransferProgress) -> Void
    ) async throws -> Int64 {
        let (_, temporary) = try Self.downloadDestination(for: media.remotePath)
        let sftp = try await client.openSFTP()
        do {
            let size = try await downloadOpenSFTPFile(media, sftp: sftp, temporary: temporary, progress: progress)
            try? await sftp.close()
            return size
        } catch {
            // Finish closing this child before opening the fallback exec.
            try? await sftp.close()
            throw error
        }
    }

    private func downloadOpenSFTPFile(
        _ media: Body4MediaFile, sftp: SFTPClient, temporary: URL,
        progress: @escaping @Sendable (AxonTransferProgress) -> Void
    ) async throws -> Int64 {
        let startedAt = Date()
        let remoteSize = try await sftp.withFile(filePath: media.remotePath, flags: .read) { file in
            let attributes = try await file.readAttributes()
            guard let fileSize = attributes.size, fileSize <= UInt64(Int64.max) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let existingSize = (try? Self.fileSize(at: temporary)) ?? 0
            let resumeOffset = existingSize > Int64(fileSize) ? 0 : UInt64(existingSize)
            if resumeOffset == 0 {
                try? FileManager.default.removeItem(at: temporary)
                FileManager.default.createFile(atPath: temporary.path, contents: nil)
            } else if !FileManager.default.fileExists(atPath: temporary.path) {
                FileManager.default.createFile(atPath: temporary.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            try handle.seekToEnd()

            var offset = resumeOffset
            var throttle = AxonProgressThrottle()
            progress(AxonTransferProgress(bytesTransferred: Int64(offset), totalBytes: Int64(fileSize), startedAt: startedAt, updatedAt: Date()))
            // One-megabyte reads reduce SFTP request/response overhead while
            // keeping memory bounded for large evidence files.
            let chunkSize: UInt32 = 1024 * 1024
            while offset < fileSize {
                try Task.checkCancellation()
                let count = UInt32(min(UInt64(chunkSize), fileSize - offset))
                let bytes = try await file.read(from: offset, length: count)
                guard bytes.readableBytes > 0 else { throw CocoaError(.fileReadCorruptFile) }
                try handle.write(contentsOf: Data(bytes.readableBytesView))
                offset += UInt64(bytes.readableBytes)
                let update = AxonTransferProgress(bytesTransferred: Int64(offset), totalBytes: Int64(fileSize), startedAt: startedAt, updatedAt: Date())
                if throttle.shouldReport(update) { progress(update) }
            }
            guard offset == fileSize else { throw CocoaError(.fileReadCorruptFile) }
            return Int64(fileSize)
        }

        guard try Self.fileSize(at: temporary) == remoteSize else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return remoteSize
    }

    private func downloadUsingSSHStream(
        _ media: Body4MediaFile,
        client: SSHClient,
        progress: @escaping @Sendable (AxonTransferProgress) -> Void
    ) async throws -> Int64 {
        let (_, temporary) = try Self.downloadDestination(for: media.remotePath)
        let expectedBytes = try await remoteFileSize(media.remotePath, client: client)
        var existingSize = (try? Self.fileSize(at: temporary)) ?? 0
        if existingSize > expectedBytes {
            try? FileManager.default.removeItem(at: temporary)
            existingSize = 0
        }
        if !FileManager.default.fileExists(atPath: temporary.path) {
            FileManager.default.createFile(atPath: temporary.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let startedAt = Date()
        var received = existingSize
        var stderr = Data()
        progress(AxonTransferProgress(bytesTransferred: received, totalBytes: expectedBytes, startedAt: startedAt, updatedAt: Date()))
        // The earlier attempt may already have received the complete file.
        if existingSize == expectedBytes { return expectedBytes }
        var throttle = AxonProgressThrottle()
        try await client.withExec(Body4Command.streamMedia(media.remotePath, offset: existingSize)) { inbound, _ in
            for try await output in inbound {
                try Task.checkCancellation()
                switch output {
                case .stdout(let bytes):
                    let data = Data(bytes.readableBytesView)
                    try handle.write(contentsOf: data)
                    received += Int64(data.count)
                    let update = AxonTransferProgress(bytesTransferred: received, totalBytes: expectedBytes, startedAt: startedAt, updatedAt: Date())
                    if throttle.shouldReport(update) { progress(update) }
                case .stderr(let bytes):
                    stderr.append(contentsOf: bytes.readableBytesView.prefix(max(0, 4096 - stderr.count)))
                }
            }
        }

        guard received == expectedBytes else {
            let detail = String(data: stderr.prefix(256), encoding: .utf8) ?? ""
            throw Body4SSHError.downloadFailed(
                "SSH cat 回傳 \(received) bytes，設備 stat 為 \(expectedBytes) bytes。\(Self.shortError(detail))"
            )
        }
        return received
    }

    func makePreviewURL(for media: Body4MediaFile, proxy: AxonLoopbackMediaProxy) async throws -> URL {
        guard Body4Command.isMediaPath(media.remotePath) else { throw Body4SSHError.unsupportedPath }
        guard let client else { throw Body4SSHError.notConnected }
        let contentLength = try await remoteFileSize(media.remotePath, client: client)
        guard contentLength >= 0 else { throw Body4SSHError.previewUnavailable }

        let rangeReader = AxonFallbackRangeReader(
            sftp: try? await client.openSFTP(),
            client: client,
            path: media.remotePath
        )
        let source: any AxonMediaRangeSource = AxonClosureMediaRangeSource(
            read: { offset, length in try await rangeReader.read(offset: offset, length: length) },
            onClose: { await rangeReader.close() }
        )

        let recording = try AxonLoopbackMedia(
            id: UUID().uuidString,
            contentLength: contentLength,
            source: source
        )
        return try await proxy.register(recording)
    }

    func delete(_ media: Body4MediaFile) async throws {
        guard Body4Command.isMediaPath(media.remotePath) else { throw Body4SSHError.unsupportedPath }
        guard let command = Body4Command.delete(media.remotePath) else { throw Body4SSHError.unsupportedPath }
        let output = try await runAsRoot(command)
        guard output.contains("DELETE_OK") else { throw Body4SSHError.privilegedCommandFailed }
    }

    func discardPartialDownload(for media: Body4MediaFile) throws {
        guard Body4Command.isMediaPath(media.remotePath) else { throw Body4SSHError.unsupportedPath }
        let (_, temporary) = try Self.downloadDestination(for: media.remotePath)
        try? FileManager.default.removeItem(at: temporary)
    }

    func thumbnail(for media: Body4MediaFile) async throws -> H264ThumbnailPreview {
        guard media.supportsThumbnailPreview,
              let thumbnailPath = Body4Command.thumbnailPath(for: media.remotePath) else {
            throw Body4SSHError.previewUnavailable
        }

        // Thumbnail reads must not share the management client with a media
        // refresh. Citadel permits only limited concurrent channel activity
        // on a client, and a cancelled thumbnail can otherwise leave the next
        // list command with a broken channel. Use a short-lived client and
        // close it on every path.
        guard let endpoint else { throw Body4SSHError.notConnected }
        let thumbnailUsername = username
        let thumbnailPassword = rootPassword
        let thumbnailClient = try await Self.connectClient(
            endpoint: endpoint,
            username: thumbnailUsername,
            password: thumbnailPassword
        )
        let thumbnailCloseGate = SSHClientCloseGate(thumbnailClient)
        do {
            let preview = try await withTaskCancellationHandler {
                do {
                    let data = try await readBinary(
                        Body4Command.readThumbnail(thumbnailPath),
                        maxResponseSize: 1_200_000,
                        client: thumbnailClient
                    )
                    if !data.isEmpty {
                        return H264ThumbnailPreview(id: media.id, title: media.name, data: data)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Fall through to the root-readable base64 path below.
                }
                try Task.checkCancellation()

                // Some Body 4 images allow root to read evidence thumbnails but deny
                // axuser's binary exec channel. Keep stdout and stderr separate, then
                // decode the bounded base64 fallback on the dedicated session.
                let output = try await runAsRoot(
                    Body4Command.readThumbnailBase64(thumbnailPath),
                    using: thumbnailClient,
                    credentialUsername: thumbnailUsername,
                    credentialPassword: thumbnailPassword,
                    maxResponseSize: 1_800_000
                )
                guard let encoded = output.split(separator: "\n").first(where: { $0.hasPrefix("PREVIEW_DATA|") }),
                      let data = Data(base64Encoded: String(encoded.dropFirst("PREVIEW_DATA|".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)),
                      !data.isEmpty else {
                    throw Body4SSHError.previewUnavailable
                }
                return H264ThumbnailPreview(id: media.id, title: media.name, data: data)
            } onCancel: {
                Task { await thumbnailCloseGate.close() }
            }
            // A thumbnail is deliberately a separate, short-lived session.
            // Await its close before the queue advances to the next row.
            await thumbnailCloseGate.close()
            return preview
        } catch {
            await thumbnailCloseGate.close()
            throw error
        }
    }

    func startLiveView() async throws -> AsyncThrowingStream<Data, Error> {
        await stopLiveView()
        // A cancelled FIFO reader may take a short moment to release its SSH
        // channel. Do not start another device-side pipeline while the prior
        // cleanup is still running; this prevents a stale cleanup from racing
        // the new session and killing its resources.
        guard !liveTeardownInProgress else {
            throw Body4SSHError.liveViewUnavailable(
                "上一個即時畫面仍在停止中，請稍候再試。"
            )
        }
        guard let managementClient = client,
              let endpoint,
              let connectionID else {
            throw Body4SSHError.notConnected
        }

        let session = Body4LiveSession()
        let startupID = UUID()
        // The desktop tool keeps one TCP transport alive, closes the root PTY,
        // then opens an exec child channel for `cat FIFO`. Body 4 can reject a
        // second authenticated TCP connection, so Citadel must follow that
        // same topology here.
        liveClient = nil
        liveUsesManagementClient = true
        liveConnectionID = connectionID
        liveStartupID = startupID
        lastLiveStartupDetail = nil
        // Body 4's desktop utility uploads this script before entering `su`.
        // Sending a multi-line GStreamer pipeline directly to an interactive
        // shell can leave the PTY waiting for another continuation line.
        // Register cleanup before the device-side script runs. A cancellation
        // between `mkfifo` and the ready marker must still be able to remove
        // only the temporary resources created for this live-view session.
        liveCleanupCommand = Body4Command.stopLiveView(session: session)
        liveSession = session
        do {
            let output = try await runRootScript(
                Body4Command.startLiveViewScript(session: session, username: username),
                using: managementClient
            )
            guard liveStartupID == startupID else { throw CancellationError() }
            if let reason = Body4Command.liveViewFailure(in: output) {
                throw Body4SSHError.liveViewUnavailable(reason)
            }
            guard output.contains("LIVE_FIFO|\(session.fifo)") else {
                throw Body4SSHError.liveViewUnavailable(
                    "設備端沒有回傳 H.264 FIFO。\(Self.shortError(output))"
                )
            }

            lastLiveStartupDetail = Body4Command.liveStartupDetail(from: output)
            liveStartupID = nil
        } catch {
            let ownsStartup = liveStartupID == startupID
            let cleanup = ownsStartup ? liveCleanupCommand : nil
            let cleanupEndpoint = ownsStartup ? endpoint : nil
            let cleanupUsername = ownsStartup ? username : ""
            let cleanupPassword = ownsStartup ? rootPassword : ""
            if ownsStartup {
                liveStartupID = nil
                liveClient = nil
                liveUsesManagementClient = false
                liveConnectionID = nil
                liveCleanupCommand = nil
                liveSession = nil
                lastLiveStartupDetail = nil
            }
            if ownsStartup {
                // `withPTY` closes its child channel before runRootScript
                // returns, so cleanup can safely reuse the same transport.
                scheduleLiveTeardown(
                    clientToClose: nil,
                    cleanupClient: managementClient,
                    cleanup: cleanup,
                    endpoint: cleanupEndpoint,
                    username: cleanupUsername,
                    password: cleanupPassword,
                    connectionID: connectionID,
                    reconnectAfterClose: false
                )
            }
            throw error
        }

        // H.264 chunks are arbitrary byte ranges. Dropping a chunk corrupts a
        // NAL and used to terminate the entire live session. Keep a small,
        // bounded buffer instead; on a rare loss the parser can recover at a
        // later IDR while the device-side FIFO remains running.
        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(16)) { continuation in
            let task = Task {
                do {
                    var standardError = ""
                    // Keep chunks bounded so one SSH read cannot monopolize
                    // the parser/main-actor handoff for several seconds when
                    // the camera sends a burst. Annex-B accepts arbitrary
                    // boundaries, so this does not assume a NAL per chunk.
                    let maximumChunkBytes = 256 * 1024
                    try await managementClient.withExec(Body4Command.livePipe(session: session)) { inbound, _ in
                        for try await output in inbound {
                            try Task.checkCancellation()
                            switch output {
                            case .stdout(let buffer):
                                var remaining = buffer
                                while remaining.readableBytes > 0 {
                                    let length = min(remaining.readableBytes, maximumChunkBytes)
                                    guard let slice = remaining.readSlice(length: length) else {
                                        throw Body4SSHError.liveViewUnavailable("設備端 H.264 資料格式無法讀取。")
                                    }
                                    let data = Data(slice.readableBytesView)
                                    guard !data.isEmpty else { continue }
                                    let result = continuation.yield(data)
                                    if case .dropped = result {
                                        // Raw Annex-B chunks are not independently
                                        // decodable. Continuing after any missing
                                        // chunk can join two unrelated NAL fragments
                                        // and crash a native decoder. End this stream
                                        // cleanly and let the user restart at a fresh
                                        // SPS/PPS/IDR boundary.
                                        throw Body4SSHError.liveViewUnavailable(
                                            "iPhone 接收 H.264 的速度不足，為避免使用不完整影格已停止串流。"
                                        )
                                    }
                                    if case .terminated = result {
                                        return
                                    }
                                }
                            case .stderr(let buffer):
                                // The FIFO is binary stdout only. Preserve a short
                                // stderr transcript so device-side `cat` failures
                                // become actionable UI errors instead of a black view.
                                standardError.append(String(buffer: buffer))
                                if standardError.utf8.count > 4_096 {
                                    standardError = String(standardError.suffix(4_096))
                                }
                            }
                        }
                    }
                    guard !Task.isCancelled else {
                        continuation.finish()
                        return
                    }
                    let detail = Self.shortError(standardError)
                    if detail.isEmpty {
                        throw Body4SSHError.liveViewUnavailable(
                            "設備端 H.264 管道已結束，尚未收到可播放畫面。"
                        )
                    }
                    throw Body4SSHError.liveViewUnavailable("讀取設備端 H.264 管道失敗：\(detail)")
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            liveReadTask = task
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func stopLiveView() async {
        let startupWasInProgress = liveStartupID != nil
        liveStartupID = nil
        let readerTask = liveReadTask
        liveReadTask = nil
        let readerClient = liveClient
        liveClient = nil
        let usedManagementClient = liveUsesManagementClient
        liveUsesManagementClient = false
        let activeConnectionID = liveConnectionID
        liveConnectionID = nil
        let managementClient = usedManagementClient ? client : nil
        let cleanup = liveCleanupCommand
        let cleanupEndpoint = endpoint
        let cleanupUsername = username
        let cleanupPassword = rootPassword
        liveCleanupCommand = nil
        liveSession = nil
        lastLiveStartupDetail = nil
        readerTask?.cancel()
        // A normal cancellation closes only the exec child channel, preserving
        // the management TCP connection just like the desktop implementation.
        // If a blocked FIFO never wakes to observe cancellation, close that
        // one TCP connection and reconnect it only after it is fully closed.
        let readerFinished = await waitForLiveReader(readerTask)
        let needsConnectionRecovery = usedManagementClient &&
            (startupWasInProgress || (readerTask != nil && !readerFinished))
        let canRecoverConnection = needsConnectionRecovery &&
            activeConnectionID != nil &&
            activeConnectionID == connectionID
        if canRecoverConnection {
            // Do not let commands use the closing client while the teardown
            // task waits for it and establishes its single replacement.
            client = nil
        }
        if readerClient != nil || readerTask != nil || cleanup != nil {
            scheduleLiveTeardown(
                clientToClose: needsConnectionRecovery ? managementClient : readerClient,
                cleanupClient: needsConnectionRecovery ? nil : managementClient,
                cleanup: cleanup,
                endpoint: cleanupEndpoint,
                username: cleanupUsername,
                password: cleanupPassword,
                connectionID: activeConnectionID,
                reconnectAfterClose: canRecoverConnection
            )
        }
        _ = await waitForLiveTeardown()
    }

    func liveViewDiagnostic() async -> String? {
        // Do not create another SSH TCP connection while the FIFO reader is
        // active. The startup marker is safe to expose and tells the user that
        // the app reached the device-side GStreamer/FIFO stage; later no-byte
        // failures are reported by the bounded stream watchdog.
        guard liveSession != nil else { return nil }
        return lastLiveStartupDetail ?? "設備端 FIFO 已要求建立，正在等待 GStreamer 輸出 H.264。"
    }

    private func scheduleLiveTeardown(
        clientToClose: SSHClient?,
        cleanupClient: SSHClient?,
        cleanup: String?,
        endpoint: Body4Endpoint?,
        username: String,
        password: String,
        connectionID: UUID?,
        reconnectAfterClose: Bool
    ) {
        // Serialize cleanup tasks. A previous cleanup can still be closing a
        // FIFO channel when stopLiveView is called again; chaining keeps the
        // device-side sessions from overlapping. Do not cancel an earlier
        // cleanup: it owns a different, tokenised set of remote paths.
        let previous = liveTeardownTask
        let teardownID = UUID()
        liveTeardownID = teardownID
        liveTeardownInProgress = true
        liveTeardownTask = Task { [weak self] in
            await previous?.value
            try? await clientToClose?.close()
            guard let self,
                  let cleanup,
                  let endpoint,
                  !username.isEmpty,
                  !password.isEmpty else {
                await self?.finishLiveTeardown(id: teardownID)
                return
            }
            await self.cleanupLiveSession(
                cleanup,
                using: cleanupClient,
                endpoint: endpoint,
                username: username,
                password: password,
                connectionID: connectionID,
                reconnectAfterClose: reconnectAfterClose
            )
            await self.finishLiveTeardown(id: teardownID)
        }
    }

    @discardableResult
    private func waitForLiveTeardown(timeoutNanoseconds: UInt64 = 4_000_000_000) async -> Bool {
        guard liveTeardownInProgress,
              let teardown = liveTeardownTask else {
            return true
        }
        let teardownID = liveTeardownID
        await withCheckedContinuation { continuation in
            let gate = Body4TeardownWaitGate()
            Task {
                await teardown.value
                await gate.resume(continuation)
            }
            Task {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                await gate.resume(continuation)
            }
        }
        return !(liveTeardownInProgress && liveTeardownID == teardownID)
    }

    private func finishLiveTeardown(id: UUID) {
        // A later stop may have chained a newer cleanup while this task was
        // awaiting its SSH channel. The older task must not clear that newer
        // barrier.
        guard liveTeardownID == id else { return }
        liveTeardownTask = nil
        liveTeardownID = nil
        liveTeardownInProgress = false
    }

    private func waitForLiveReader(
        _ task: Task<Void, Never>?,
        timeoutNanoseconds: UInt64 = 2_000_000_000
    ) async -> Bool {
        // No reader task means the root startup PTY is still active. Treat it
        // as a recovery case instead of opening another channel beside it.
        guard let task else { return false }
        return await withCheckedContinuation { continuation in
            let gate = Body4TaskCompletionGate()
            Task {
                await task.value
                await gate.resume(true, continuation: continuation)
            }
            Task {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                await gate.resume(false, continuation: continuation)
            }
        }
    }

    private func cleanupLiveSession(
        _ command: String,
        using cleanupClient: SSHClient?,
        endpoint: Body4Endpoint,
        username: String,
        password: String,
        connectionID: UUID?,
        reconnectAfterClose: Bool
    ) async {
        if let cleanupClient {
            _ = try? await runAsRoot(
                command,
                using: cleanupClient,
                credentialUsername: username,
                credentialPassword: password,
                maxResponseSize: 32 * 1024
            )
            return
        }

        // A blocked FIFO cannot be closed through Citadel's public child
        // channel API. At this point the old TCP client was deliberately
        // closed first, so create exactly one replacement connection, retain
        // it as management state, and clean up on that same connection.
        guard reconnectAfterClose,
              let connectionID,
              self.connectionID == connectionID,
              let replacementClient = try? await Self.connectClient(
                endpoint: endpoint,
                username: username,
                password: password
              ) else {
            return
        }
        guard self.connectionID == connectionID else {
            try? await replacementClient.close()
            return
        }
        client = replacementClient
        _ = try? await runAsRoot(
            command,
            using: replacementClient,
            credentialUsername: username,
            credentialPassword: password,
            maxResponseSize: 32 * 1024
        )
    }

    private func run(_ command: String, maxResponseSize: Int = 2 * 1024 * 1024) async throws -> String {
        guard let client else { throw Body4SSHError.notConnected }
        let output = try await client.executeCommand(command, maxResponseSize: maxResponseSize, mergeStreams: true)
        return String(buffer: output)
    }

    private func readBinary(
        _ command: String,
        maxResponseSize: Int,
        client: SSHClient? = nil
    ) async throws -> Data {
        guard let client = client ?? self.client else { throw Body4SSHError.notConnected }
        let output = try await client.executeCommand(
            command,
            maxResponseSize: maxResponseSize,
            mergeStreams: false
        )
        return Data(output.readableBytesView)
    }

    private func runAsRoot(
        _ command: String,
        using sessionClient: SSHClient? = nil,
        credentialUsername: String? = nil,
        credentialPassword: String? = nil,
        maxResponseSize: Int = 2 * 1024 * 1024
    ) async throws -> String {
        guard let client = sessionClient ?? self.client else { throw Body4SSHError.notConnected }
        let rootUsername = credentialUsername ?? username
        let rootCredential = credentialPassword ?? rootPassword
        guard !rootCredential.isEmpty else { throw Body4SSHError.rootAccessUnavailable }

        let marker = "AXON_ROOT_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        // Let the local PTY closure close the SSH channel after it observes
        // this marker. Sending `exit` immediately after `printf` can make the
        // Body 4 server close the PTY before Citadel receives the final bytes.
        // The desktop manager follows the same marker-then-close sequence.
        let framedCommand = "\(command)\nstatus=$?\nprintf '\\n\(marker)|%s\\n' \"$status\"\n"
        var transcript = ""
        let needsRootElevation = rootUsername != "root"
        var rootRequested = false
        var passwordSent = false
        var commandSent = false
        var elevationTranscript = ""

        // The desktop tool uses a real interactive shell (Paramiko
        // invoke_shell).  Citadel's `withTTY` only sends a shell request;
        // it does not allocate a pseudo-terminal, which leaves `su -`
        // waiting indefinitely on Body 4 firmware.  Allocate an explicit
        // PTY so the password prompt and root prompt are delivered.
        try await client.withPTY(.init(
            wantReply: true,
            term: "vt100",
            terminalCharacterWidth: 240,
            terminalRowHeight: 120,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: .init([.ECHO: 5])
        )) { inbound, outbound in
            // Match the desktop tool's ordering. Body 4 can discard an early
            // `su` when the interactive shell has not yet displayed its first
            // prompt, leaving this channel idle forever.
            try await outbound.write(ByteBuffer(string: "\n"))
            for try await output in inbound {
                let chunk: String
                switch output {
                case .stdout(let buffer), .stderr(let buffer):
                    chunk = String(buffer: buffer)
                }
                transcript.append(chunk)
                guard transcript.utf8.count <= maxResponseSize else {
                    throw Body4SSHError.privilegedCommandFailed
                }
                try Task.checkCancellation()

                if !rootRequested {
                    guard Self.hasShellPrompt(transcript) else { continue }
                    rootRequested = true
                    if needsRootElevation {
                        elevationTranscript = ""
                        try await outbound.write(ByteBuffer(string: "su -\n"))
                    } else {
                        try await outbound.write(ByteBuffer(string: framedCommand))
                        commandSent = true
                    }
                    continue
                }

                if needsRootElevation, !commandSent {
                    elevationTranscript.append(chunk)
                }
                let privilegeTranscript = needsRootElevation ? elevationTranscript : transcript
                let normalizedPrivilegeTranscript = privilegeTranscript.lowercased()

                if !commandSent, !passwordSent, normalizedPrivilegeTranscript.contains("password") {
                    try await outbound.write(ByteBuffer(string: "\(rootCredential)\n"))
                    passwordSent = true
                    continue
                }

                if passwordSent && (
                    normalizedPrivilegeTranscript.contains("authentication failure") ||
                    normalizedPrivilegeTranscript.contains("incorrect password")
                ) {
                    throw Body4SSHError.rootAccessUnavailable
                }

                if !commandSent, Self.hasRootPrompt(privilegeTranscript) {
                    try await outbound.write(ByteBuffer(string: framedCommand))
                    commandSent = true
                }

                // The interactive terminal echoes the typed `printf` command
                // before it executes it. Only a marker followed by a numeric
                // exit status is the remote command's real completion signal.
                if commandSent, Self.status(for: marker, in: transcript) != nil {
                    return
                }
            }
        }

        guard commandSent, let status = Self.status(for: marker, in: transcript), status == 0 else {
            if transcript.lowercased().contains("authentication failure") ||
                transcript.lowercased().contains("incorrect password") {
                throw Body4SSHError.rootAccessUnavailable
            }
            throw Body4SSHError.privilegedCommandFailed
        }
        return transcript
    }

    private func runRootScript(
        _ script: String,
        using sessionClient: SSHClient? = nil
    ) async throws -> String {
        guard let client = sessionClient ?? self.client else { throw Body4SSHError.notConnected }

        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let remotePath = "/tmp/axonview_root_\(token).sh"
        let quotedPath = Body4Command.shellQuote(remotePath)

        do {
            try await uploadRootScript(script, to: remotePath, client: client)
            // Keep the root shell open for runAsRoot's status marker. A direct
            // `exit $RC` would close the channel before that marker is printed.
            let output = try await runAsRoot(
                "/bin/sh \(quotedPath); RC=$?; rm -f -- \(quotedPath); (exit \"$RC\")",
                using: client
            )
            return output
        } catch {
            _ = try? await client.executeCommand(
                "rm -f -- \(quotedPath)",
                maxResponseSize: 256,
                mergeStreams: true
            )
            throw error
        }
    }

    private func uploadRootScript(_ script: String, to path: String, client: SSHClient) async throws {
        do {
            let sftp = try await client.openSFTP()
            do {
                try await sftp.withFile(filePath: path, flags: [.write, .create, .truncate]) { file in
                    try await file.write(ByteBuffer(string: script))
                }
                // The Body 4 SSH server can reject a PTY requested immediately
                // after an SFTP write. Unlike an async defer, awaiting this
                // close guarantees the desktop tool's order: upload, close
                // SFTP, then open the root shell on the same SSH connection.
                try? await sftp.close()
                return
            } catch {
                try? await sftp.close()
                throw error
            }
        } catch {
            // Some Body firmware images expose SSH exec while rejecting the
            // SFTP subsystem. Use a base64 upload only for this generated,
            // fixed-path script; remote media is never uploaded this way.
            let encoded = Data(script.utf8).base64EncodedString()
            let quotedPath = Body4Command.shellQuote(path)
            let encodedPath = "\(path).b64"
            let quotedEncodedPath = Body4Command.shellQuote(encodedPath)
            let bytes = Array(encoded.utf8)
            guard !bytes.isEmpty else { throw Body4SSHError.privilegedCommandFailed }

            // BusyBox shells on older Body firmware have a small command-line
            // limit. Write the ASCII base64 payload in bounded chunks, then
            // decode it in a separate command so no single exec is oversized.
            let chunkSize = 1_200
            for start in stride(from: 0, to: bytes.count, by: chunkSize) {
                let end = min(start + chunkSize, bytes.count)
                let chunk = String(decoding: bytes[start..<end], as: UTF8.self)
                let operatorToken = start == 0 ? ">" : ">>"
                let command = "printf %s \(Body4Command.shellQuote(chunk)) \(operatorToken) \(quotedEncodedPath)"
                _ = try await client.executeCommand(
                    command,
                    maxResponseSize: 256,
                    mergeStreams: false
                )
            }
            let decode = "if base64 -d \(quotedEncodedPath) > \(quotedPath) 2>/dev/null; then :; else busybox base64 -d \(quotedEncodedPath) > \(quotedPath); fi && chmod 700 \(quotedPath) && rm -f \(quotedEncodedPath)"
            _ = try await client.executeCommand(
                decode,
                maxResponseSize: 256,
                mergeStreams: false
            )
        }
    }

    private static func hasRootPrompt(_ text: String) -> Bool {
        let cleaned = cleanedTerminalText(text)
        return cleaned.range(of: "(^|\\n)[^\\n]*#\\s*$", options: .regularExpression) != nil
    }

    private static func hasShellPrompt(_ text: String) -> Bool {
        let cleaned = cleanedTerminalText(text)
        return cleaned.range(of: "(^|\\n)[^\\n]*[$#]\\s*$", options: .regularExpression) != nil
    }

    private static func cleanedTerminalText(_ text: String) -> String {
        let ansiPattern = "\\u{1B}\\[[0-9;?]*[ -/]*[@-~]"
        return text
            .replacingOccurrences(of: ansiPattern, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\r", with: "")
    }

    private static func status(for marker: String, in text: String) -> Int? {
        let escapedMarker = NSRegularExpression.escapedPattern(for: marker)
        let cleaned = cleanedTerminalText(text)
        guard let range = cleaned.range(
            of: "(?m)^\(escapedMarker)\\|[0-9]+[ \\t]*$",
            options: .regularExpression
        ) else {
            return nil
        }
        return cleaned[range].split(separator: "|").last.flatMap {
            Int(String($0).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func remoteFileSize(_ path: String, client: SSHClient) async throws -> Int64 {
        let output = try await client.executeCommand(
            Body4Command.statMedia(path),
            maxResponseSize: 128,
            mergeStreams: false
        )
        guard let size = Int64(String(buffer: output).trimmingCharacters(in: .whitespacesAndNewlines)), size >= 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return size
    }

    private static func fileSize(at url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attributes[.size] as? NSNumber)?.int64Value, size >= 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return size
    }

    private static func shortError(_ value: String) -> String {
        let compact = value
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard compact.count > 240 else { return compact }
        return String(compact.prefix(240)) + "…"
    }

    private static func downloadDestination(for remotePath: String) throws -> (destination: URL, temporary: URL) {
        try AxonLocalDownloadStore.downloadURLs(for: remotePath, model: "Body4")
    }

    private static func safeRelativePath(_ remotePath: String) -> String {
        remotePath.split(separator: "/").map { component in
            component.replacingOccurrences(of: "..", with: "_")
                .replacingOccurrences(of: ":", with: "_")
        }
        .joined(separator: "/")
    }
}

@MainActor
final class Body4Manager: ObservableObject {
    nonisolated deinit {} // See AGENTS.md: isolated deinit crash before iOS 26.4

    enum State: Equatable {
        case idle
        case connecting
        case connected
        case working(String)
        case failed(String)

        var title: String {
            switch self {
            case .idle: "尚未建立 SSH 連線"
            case .connecting: "正在建立 SSH 連線"
            case .connected: "SSH 已連線"
            case .working(let title): title
            case .failed(let message): message
            }
        }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var snapshot: Body4DeviceSnapshot?
    @Published private(set) var media: [Body4MediaFile] = []
    @Published private(set) var hasLoadedMedia = false
    @Published private(set) var lastTransfer: Body4TransferResult?
    @Published private(set) var thumbnailPreview: H264ThumbnailPreview?
    @Published private(set) var inlineThumbnailPreviews: [String: H264ThumbnailPreview] = [:]
    @Published private(set) var transferProgress: AxonTransferProgress?
    @Published private(set) var localDownloads: [AxonLocalDownload] = []

    private let transport = Body4SSHTransport()
    private var disconnectTask: Task<Void, Never>?
    private var liveStopTask: Task<Void, Never>?
    private var transferTask: Task<Void, Never>?
    private var transferWatchdogTask: Task<Void, Never>?
    private var lastTransferActivityAt = Date()
    private var operationTask: Task<Void, Never>?
    private var operationTimeoutTask: Task<Void, Never>?
    private var mediaListNoticeTask: Task<Void, Never>?
    private var mediaListHardTimeoutTask: Task<Void, Never>?
    private var mediaLoadGeneration: UUID?
    private var activeOperationID: UUID?
    private var inlineThumbnailTask: Task<Void, Never>?
    @Published private var inlineThumbnailQueue = AxonThumbnailQueue<Body4MediaFile>(capacity: 24)
    // True from live startup until the camera-side cleanup has finished.
    @Published private var isLiveSessionActive = false
    private var inlineThumbnailUnavailableFiles: Set<String> = []
    private var inlineThumbnailOrder: [String] = []
    private var inlineThumbnailGeneration = UUID()
    private var transferBackgroundTaskIdentifier: UIBackgroundTaskIdentifier = .invalid
    private var resumableTransferFile: Body4MediaFile?
    // Fetch only the small device thumbnail, one SSH session at a time.
    private let maximumInlineThumbnailCount = 24
    private let maximumVisibleMediaCount = 120
    // Visible rows may request the device's small thumbnail.h264 companion.
    // The single-item queue and cache limit below prevent concurrent SSH and
    // native decoder work across the complete media list.
    private let automaticInlineThumbnailsEnabled = true
    private(set) var connectedSerialNumber: String?
    private var interruptedSerialNumber: String?

    var isLoadingMedia: Bool { mediaLoadGeneration != nil }

    init() {
        reloadLocalDownloads()
    }

    var isTransferActive: Bool { transferTask != nil }

    func resumeInterruptedDownloadIfNeeded() {
        if transferTask != nil {
            beginTransferBackgroundTask()
            return
        }
        guard let file = resumableTransferFile, canRunCommand else { return }
        download(file)
    }

    func connect(
        host: String,
        port: Int,
        username: String,
        password: String,
        trustedHostKey: String
    ) async throws -> String {
        while let disconnectTask {
            // Clear before awaiting so a disconnect issued during this await
            // remains visible and is handled by the next loop iteration.
            self.disconnectTask = nil
            await disconnectTask.value
        }
        while let liveStopTask {
            self.liveStopTask = nil
            await liveStopTask.value
        }
        invalidateOperationTasks()
        resetInlineThumbnails()
        isLiveSessionActive = false
        state = .connecting
        do {
            let hostname = try await transport.connect(
                endpoint: Body4Endpoint(host: host, port: port, trustedHostKey: trustedHostKey),
                username: username,
                password: password
            )
            connectedSerialNumber = await transport.serialNumber
            // Same path on another camera is a different recording. Never
            // append it to a partial file from the interrupted session.
            if let interruptedSerialNumber, interruptedSerialNumber != connectedSerialNumber {
                resumableTransferFile = nil
            }
            interruptedSerialNumber = nil
            snapshot = nil
            hasLoadedMedia = false
            state = .connected
            if resumableTransferFile != nil {
                Task { @MainActor [weak self] in self?.resumeInterruptedDownloadIfNeeded() }
            }
            return hostname
        } catch {
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Closes the previous session before a new attempt starts its time limit.
    func finishPendingDisconnect() async {
        while let disconnectTask {
            self.disconnectTask = nil
            await disconnectTask.value
        }
        while let liveStopTask {
            self.liveStopTask = nil
            await liveStopTask.value
        }
        await transport.disconnect()
        // The next session may be another camera of the same model.
        snapshot = nil
        media = []
        hasLoadedMedia = false
    }

    /// A running camera command, transfer or live view is not disturbed with
    /// another channel; those have their own watchdogs.
    func checkSession() async -> SSHSessionVerdict {
        switch await transport.linkStatus() {
        case .closed: return .closed
        case .addressLost: return .networkMissing
        case .noSession: return isBusy ? .usable : .closed
        case .open:
            if isBusy { return .usable }
            return await transport.sessionAnswers() ? .usable : .unresponsive
        }
    }

    private var isBusy: Bool {
        if case .working = state { return true }
        return activeOperationID != nil || isTransferActive || isLiveSessionActive || inlineThumbnailTask != nil
    }

    /// Clears a dead session without camera commands. The interrupted download
    /// and the last completed download stay available.
    func sessionLost() async {
        interruptedSerialNumber = connectedSerialNumber
        if interruptedSerialNumber == nil { resumableTransferFile = nil }
        invalidateOperationTasks()
        resetInlineThumbnails()
        endTransferBackgroundTask()
        connectedSerialNumber = nil
        snapshot = nil
        media = []
        hasLoadedMedia = false
        thumbnailPreview = nil
        transferProgress = nil
        state = .idle
        await transport.abandonSession()
        isLiveSessionActive = false
    }

    func disconnect() {
        invalidateOperationTasks()
        resetInlineThumbnails()
        endTransferBackgroundTask()
        resumableTransferFile = nil
        connectedSerialNumber = nil
        let transport = self.transport
        let previousDisconnect = disconnectTask
        let previousLiveStop = liveStopTask
        let task = Task {
            await previousDisconnect?.value
            await previousLiveStop?.value
            await transport.disconnect()
        }
        disconnectTask = task
        snapshot = nil
        media = []
        hasLoadedMedia = false
        lastTransfer = nil
        thumbnailPreview = nil
        transferProgress = nil
        state = .idle
    }

    func disconnectAndWait() async {
        invalidateOperationTasks()
        resetInlineThumbnails()
        endTransferBackgroundTask()
        resumableTransferFile = nil
        while let disconnectTask {
            self.disconnectTask = nil
            await disconnectTask.value
        }
        while let liveStopTask {
            self.liveStopTask = nil
            await liveStopTask.value
        }
        await transport.disconnect()
        snapshot = nil
        media = []
        hasLoadedMedia = false
        lastTransfer = nil
        thumbnailPreview = nil
        transferProgress = nil
        state = .idle
    }

    func refresh() {
        perform("正在讀取設備資料") { operationID in
            let snapshot = try await self.transport.refreshSnapshot()
            guard self.isCurrentOperation(operationID) else { return }
            self.snapshot = snapshot
        }
    }

    func apply(configuration: Body4Configuration) {
        perform("正在套用攝影機設定") { operationID in
            let snapshot = try await self.transport.apply(configuration: configuration)
            guard self.isCurrentOperation(operationID) else { return }
            self.snapshot = snapshot
        }
    }

    func loadMedia() {
        // Cancel thumbnail reads before replacing the media list. A refresh
        // can otherwise leave old H.264 decoder/data tasks alive while the
        // new list creates another batch of requests.
        resetInlineThumbnails()
        let mediaGeneration = UUID()
        mediaLoadGeneration = mediaGeneration
        let operationID = perform(
            "正在讀取設備媒體",
            retainsMediaLoadState: true
        ) { operationID in
            defer {
                if self.mediaLoadGeneration == mediaGeneration {
                    self.mediaLoadGeneration = nil
                }
            }
            let media = try await self.transport.listMedia { [weak self] title in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentOperation(operationID) else { return }
                    self.state = .working(title)
                }
            }
            guard self.isCurrentOperation(operationID) else { return }
            self.resetInlineThumbnails()
            self.media = media
            self.hasLoadedMedia = true
        }
        guard let operationID else {
            if mediaLoadGeneration == mediaGeneration {
                mediaLoadGeneration = nil
            }
            return
        }
        mediaListNoticeTask?.cancel()
        mediaListNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.isCurrentOperation(operationID) else {
                return
            }
            self.state = .working(
                "設備媒體仍在掃描（完整 find/stat 尚未回覆）；請保持 App 開啟並維持攝影機 Wi-Fi。"
            )
        }
        mediaListHardTimeoutTask?.cancel()
        mediaListHardTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 90_000_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.isCurrentOperation(operationID) else {
                return
            }

            // Do not leave a device-side `find` and an indeterminate Citadel
            // exec channel alive forever. Invalidate the UI operation before
            // closing it so the cancelled list task cannot overwrite this
            // concrete failure with a stale connected state.
            let lastStage = self.state.title
            self.activeOperationID = nil
            self.mediaLoadGeneration = nil
            self.operationTask?.cancel()
            self.operationTask = nil
            self.operationTimeoutTask?.cancel()
            self.operationTimeoutTask = nil
            self.mediaListNoticeTask?.cancel()
            self.mediaListNoticeTask = nil
            self.state = .working("影片清單逾時，正在關閉舊的 SSH 掃描…")
            let reconnected = await self.transport.cancelMediaScanAndReconnectIfNeeded()
            guard !Task.isCancelled else { return }
            self.mediaListHardTimeoutTask = nil
            self.state = reconnected
                ? .failed("讀取 Body 4 影片清單逾時（90 秒）：設備沒有完成 find/stat。最後階段：\(lastStage)。已重建 SSH 連線；請再次讀取。")
                : .failed("讀取 Body 4 影片清單逾時（90 秒）：設備沒有完成 find/stat，且舊 SSH 無法重建。最後階段：\(lastStage)。請重新連線。")
        }
    }

    func cancelMediaLoading() {
        guard mediaLoadGeneration != nil else { return }
        mediaLoadGeneration = nil
        activeOperationID = nil
        operationTask?.cancel()
        operationTask = nil
        operationTimeoutTask?.cancel()
        operationTimeoutTask = nil
        mediaListNoticeTask?.cancel()
        mediaListNoticeTask = nil
        mediaListHardTimeoutTask?.cancel()
        mediaListHardTimeoutTask = nil
        state = .working("正在停止影片掃描並重建 SSH…")
        Task { @MainActor [weak self] in
            guard let self else { return }
            let reconnected = await self.transport.cancelMediaScanAndReconnectIfNeeded()
            guard self.mediaLoadGeneration == nil else { return }
            self.state = reconnected
                ? .failed("已停止舊的影片掃描，SSH 已重建。請再次讀取影片。")
                : .failed("已停止舊的影片掃描，但 SSH 無法重建。請重新連線。")
        }
    }

    func download(_ file: Body4MediaFile) {
        guard canRunCommand else { return }
        let pendingThumbnail = cancelInlineThumbnailWork()
        invalidateOperationTasks()
        let operationID = UUID()
        activeOperationID = operationID
        // Clear the previous completion event so downloading the same remote
        // path again still produces a new verified-result notification.
        lastTransfer = nil
        transferProgress = nil
        state = .working("正在下載 \(file.name)")
        resumableTransferFile = file
        beginTransferBackgroundTask()
        startTransferWatchdog(operationID: operationID)
        transferTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                await pendingThumbnail?.value
                try Task.checkCancellation()
                self.lastTransferActivityAt = Date()
                let result = try await self.transport.download(file) { progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentOperation(operationID) else { return }
                        if self.transferProgress?.bytesTransferred != progress.bytesTransferred {
                            self.lastTransferActivityAt = Date()
                        }
                        self.transferProgress = progress
                    }
                }
                guard !Task.isCancelled, self.isCurrentOperation(operationID) else { return }
                self.transferProgress = nil
                self.lastTransfer = result
                self.reloadLocalDownloads()
                self.state = .connected
                self.transferTask = nil
                self.activeOperationID = nil
                self.resumableTransferFile = nil
                self.endTransferBackgroundTask()
            } catch is CancellationError {
                guard self.isCurrentOperation(operationID) else { return }
                self.state = .connected
                self.transferTask = nil
                self.activeOperationID = nil
                self.endTransferBackgroundTask()
            } catch {
                guard self.isCurrentOperation(operationID) else { return }
                self.state = .failed(error.localizedDescription)
                self.transferTask = nil
                self.activeOperationID = nil
                self.endTransferBackgroundTask()
            }
        }
    }

    /// Without this a transfer that stops receiving data shows "downloading"
    /// forever. Ends by itself once its download is no longer current.
    private func startTransferWatchdog(operationID: UUID) {
        lastTransferActivityAt = Date()
        transferWatchdogTask?.cancel()
        transferWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) }
                catch { return }
                guard let self, self.isCurrentOperation(operationID) else { return }
                // Hashing and saving a fully received video is local work.
                if let progress = self.transferProgress, progress.fractionCompleted >= 1 { return }
                guard Date().timeIntervalSince(self.lastTransferActivityAt) >= 30 else { continue }
                self.transferTask?.cancel()
                self.transferTask = nil
                self.activeOperationID = nil
                self.transferWatchdogTask = nil
                self.endTransferBackgroundTask()
                self.state = .failed("下載連續 30 秒沒有收到資料。已保留下載進度，請確認攝影機 Wi-Fi 後重新連接，再繼續下載。")
                await self.transport.interruptMediaConnection()
                return
            }
        }
    }

    func pauseDownload() {
        invalidateOperationTasks()
        endTransferBackgroundTask()
        if case .working = state { state = .connected }
    }

    func cancelDownload() {
        let file = resumableTransferFile
        invalidateOperationTasks()
        transferProgress = nil
        resumableTransferFile = nil
        lastTransfer = nil
        endTransferBackgroundTask()
        if case .working = state { state = .connected }
        guard let file else { return }
        Task { [transport] in
            try? await transport.discardPartialDownload(for: file)
        }
    }

    private func beginTransferBackgroundTask() {
        guard transferBackgroundTaskIdentifier == .invalid else { return }
        EvidenceScreenAwake.hold("body4-download")
        transferBackgroundTaskIdentifier = UIApplication.shared.beginBackgroundTask(withName: "Axon Body 4 download") { [weak self] in
            // iOS terminates the App if the task is still open when this
            // main-thread handler returns, so do not hop to a new Task.
            MainActor.assumeIsolated { self?.endTransferBackgroundTask() }
        }
    }

    private func endTransferBackgroundTask() {
        guard transferBackgroundTaskIdentifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(transferBackgroundTaskIdentifier)
        transferBackgroundTaskIdentifier = .invalid
        EvidenceScreenAwake.release("body4-download")
    }

    func reloadLocalDownloads() {
        localDownloads = AxonLocalDownloadStore.downloads(for: "Body4")
    }

    func deleteLocalDownload(_ download: AxonLocalDownload) {
        do {
            try AxonLocalDownloadStore.delete(download)
            if lastTransfer?.localURL == download.localURL { lastTransfer = nil }
            reloadLocalDownloads()
        } catch {
            state = .failed("無法刪除 iPhone 影片：\(error.localizedDescription)")
        }
    }

    func makePreviewURL(for file: Body4MediaFile, proxy: AxonLoopbackMediaProxy) async throws -> URL {
        try await transport.makePreviewURL(for: file, proxy: proxy)
    }

    var userVisibleMedia: [Body4MediaFile] {
        Array(media.lazy.filter(\.isUserVisibleVideo).prefix(maximumVisibleMediaCount))
    }

    var hasMoreUserVisibleMedia: Bool {
        media.lazy.filter(\.isUserVisibleVideo).dropFirst(maximumVisibleMediaCount).first != nil
    }

    func inlineThumbnail(for file: Body4MediaFile) -> H264ThumbnailPreview? {
        guard shouldLoadInlineThumbnail(for: file) else { return nil }
        return inlineThumbnailPreviews[file.id]
    }

    func requestInlineThumbnail(for file: Body4MediaFile) {
        guard shouldLoadInlineThumbnail(for: file), canLoadInlineThumbnails else { return }
        guard inlineThumbnailPreviews[file.id] == nil,
              !inlineThumbnailUnavailableFiles.contains(file.id) else { return }
        inlineThumbnailQueue.enqueue(file)
        processInlineThumbnailQueue()
    }

    /// Rows re-request when this becomes true again; reads never compete with
    /// a camera command, download or live stream for the limited SSH sessions.
    var canLoadInlineThumbnails: Bool {
        automaticInlineThumbnailsEnabled && activeOperationID == nil &&
            !isTransferActive && !isLiveSessionActive && canRunCommand
    }

    func isInlineThumbnailPending(for file: Body4MediaFile) -> Bool {
        inlineThumbnailQueue.isPending(file.id)
    }

    func shouldLoadInlineThumbnail(for file: Body4MediaFile) -> Bool {
        automaticInlineThumbnailsEnabled && file.isUserVisibleVideo
    }

    func delete(_ file: Body4MediaFile) {
        perform("正在刪除 \(file.name)") { operationID in
            try await self.transport.delete(file)
            guard self.isCurrentOperation(operationID) else { return }
            if let target = AxonRemoteMediaDeletion.target(for: file.remotePath), target.removesDirectory {
                let prefix = target.path + "/"
                self.media.removeAll { $0.remotePath.hasPrefix(prefix) }
            } else {
                self.media.removeAll { $0.id == file.id }
            }
        }
    }

    func preview(_ file: Body4MediaFile) {
        perform("正在讀取低流量預覽") { operationID in
            let preview = try await self.transport.thumbnail(for: file)
            guard self.isCurrentOperation(operationID) else { return }
            self.thumbnailPreview = preview
        }
    }

    func dismissThumbnailPreview() {
        thumbnailPreview = nil
    }

    func startLiveView() async throws -> AsyncThrowingStream<Data, Error> {
        // A previous screen may have just requested remote cleanup. Wait for
        // that barrier before opening a new FIFO/session instead of relying on
        // the caller to keep the screen closed for an arbitrary delay.
        while let liveStopTask {
            self.liveStopTask = nil
            await liveStopTask.value
        }
        guard canRunCommand else { throw Body4SSHError.notConnected }
        let pendingThumbnail = cancelInlineThumbnailWork()
        invalidateOperationTasks()
        // Starting live view while an earlier find/stat stream still owns an
        // exec channel would recreate the same Body 4 session contention that
        // the desktop utility avoids. Close/reconnect the single transport
        // first when needed.
        await transport.cancelMediaScanAndReconnectIfNeeded()
        let operationID = UUID()
        activeOperationID = operationID
        isLiveSessionActive = true
        state = .working("正在啟動即時畫面")
        do {
            // Each thumbnail uses its own short-lived SSH client. Wait for it
            // to close before the camera has to serve the live FIFO reader.
            await pendingThumbnail?.value
            try Task.checkCancellation()
            let stream = try await transport.startLiveView()
            guard isCurrentOperation(operationID) else {
                await transport.stopLiveView()
                throw CancellationError()
            }
            activeOperationID = nil
            state = .connected
            return stream
        } catch {
            isLiveSessionActive = false
            guard isCurrentOperation(operationID) else { throw CancellationError() }
            activeOperationID = nil
            // Leaving the page during startup is not a device failure.
            state = error is CancellationError ? .connected : .failed(error.localizedDescription)
            throw error
        }
    }

    func stopLiveView() {
        let previous = liveStopTask
        let task = Task { [weak self, transport] in
            await previous?.value
            await transport.stopLiveView()
            self?.isLiveSessionActive = false
        }
        liveStopTask = task
        if case .working = state { state = .connected }
    }

    func waitForLiveStop() async {
        await liveStopTask?.value
    }

    func liveViewDiagnostic() async -> String? {
        await transport.liveViewDiagnostic()
    }

    @discardableResult
    private func perform(
        _ title: String,
        timeoutNanoseconds: UInt64? = nil,
        retainsMediaLoadState: Bool = false,
        operation: @escaping @MainActor (UUID) async throws -> Void
    ) -> UUID? {
        guard canRunCommand else { return nil }
        invalidateOperationTasks(retainingMediaLoadState: retainsMediaLoadState)
        let operationID = UUID()
        activeOperationID = operationID
        state = .working(title)
        operationTimeoutTask = timeoutNanoseconds.map { timeout in
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: timeout)
                guard !Task.isCancelled,
                      let self,
                      self.isCurrentOperation(operationID) else { return }
                self.operationTask?.cancel()
                self.operationTask = nil
                self.activeOperationID = nil
                self.mediaListNoticeTask?.cancel()
                self.mediaListNoticeTask = nil
                self.state = .failed(Body4SSHError.mediaListTimedOut.errorDescription ?? "讀取 Body 4 影片清單逾時。")
            }
        }
        operationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await operation(operationID)
                guard !Task.isCancelled, self.isCurrentOperation(operationID) else { return }
                self.operationTimeoutTask?.cancel()
                self.operationTimeoutTask = nil
                self.mediaListNoticeTask?.cancel()
                self.mediaListNoticeTask = nil
                self.mediaListHardTimeoutTask?.cancel()
                self.mediaListHardTimeoutTask = nil
                self.operationTask = nil
                self.activeOperationID = nil
                state = .connected
            } catch is CancellationError {
                guard self.isCurrentOperation(operationID) else { return }
                self.operationTimeoutTask?.cancel()
                self.operationTimeoutTask = nil
                self.mediaListNoticeTask?.cancel()
                self.mediaListNoticeTask = nil
                self.mediaListHardTimeoutTask?.cancel()
                self.mediaListHardTimeoutTask = nil
                self.operationTask = nil
                self.activeOperationID = nil
                state = .connected
            } catch {
                guard self.isCurrentOperation(operationID) else { return }
                self.operationTimeoutTask?.cancel()
                self.operationTimeoutTask = nil
                self.mediaListNoticeTask?.cancel()
                self.mediaListNoticeTask = nil
                self.mediaListHardTimeoutTask?.cancel()
                self.mediaListHardTimeoutTask = nil
                self.operationTask = nil
                self.activeOperationID = nil
                state = .failed(error.localizedDescription)
            }
        }
        return operationID
    }

    private func invalidateOperationTasks(retainingMediaLoadState: Bool = false) {
        activeOperationID = nil
        if !retainingMediaLoadState {
            mediaLoadGeneration = nil
        }
        transferTask?.cancel()
        transferTask = nil
        transferWatchdogTask?.cancel()
        transferWatchdogTask = nil
        endTransferBackgroundTask()
        operationTask?.cancel()
        operationTask = nil
        operationTimeoutTask?.cancel()
        operationTimeoutTask = nil
        mediaListNoticeTask?.cancel()
        mediaListNoticeTask = nil
        mediaListHardTimeoutTask?.cancel()
        mediaListHardTimeoutTask = nil
    }

    private func isCurrentOperation(_ operationID: UUID) -> Bool {
        activeOperationID == operationID
    }

    private func processInlineThumbnailQueue() {
        guard inlineThumbnailTask == nil, canLoadInlineThumbnails,
              let file = inlineThumbnailQueue.startNext() else { return }
        let generation = inlineThumbnailGeneration
        inlineThumbnailTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.inlineThumbnailGeneration == generation {
                    self.inlineThumbnailTask = nil
                    self.inlineThumbnailQueue.finishInFlight()
                    self.processInlineThumbnailQueue()
                }
            }
            do {
                let preview = try await self.transport.thumbnail(for: file)
                guard !Task.isCancelled, self.inlineThumbnailGeneration == generation else { return }
                self.cacheInlineThumbnail(preview, for: file.id)
            } catch is CancellationError {
                // A new media list or disconnect invalidates this work.
            } catch {
                guard self.inlineThumbnailGeneration == generation else { return }
                self.inlineThumbnailUnavailableFiles.insert(file.id)
            }
        }
    }

    private func cacheInlineThumbnail(_ preview: H264ThumbnailPreview, for fileID: String) {
        inlineThumbnailPreviews[fileID] = preview
        inlineThumbnailOrder.removeAll { $0 == fileID }
        inlineThumbnailOrder.append(fileID)
        while inlineThumbnailOrder.count > maximumInlineThumbnailCount {
            let evictedFileID = inlineThumbnailOrder.removeFirst()
            inlineThumbnailPreviews[evictedFileID] = nil
        }
    }

    /// Stops pending reads but keeps thumbnails that were already received,
    /// so a download or live view does not force the list to fetch them again.
    @discardableResult
    private func cancelInlineThumbnailWork() -> Task<Void, Never>? {
        let pending = inlineThumbnailTask
        inlineThumbnailGeneration = UUID()
        inlineThumbnailTask = nil
        inlineThumbnailQueue.removeAll()
        pending?.cancel()
        return pending
    }

    private func resetInlineThumbnails() {
        cancelInlineThumbnailWork()
        inlineThumbnailUnavailableFiles.removeAll()
        inlineThumbnailOrder.removeAll()
        inlineThumbnailPreviews.removeAll()
    }

    private var canRunCommand: Bool {
        switch state {
        case .connected, .failed:
            return true
        default:
            return false
        }
    }
}

private enum Body4Command {
    nonisolated static let identity = """
    id
    HOSTNAME=$(hostname 2>/dev/null || true)
    printf 'HOSTNAME|%s\n' "$HOSTNAME"
    SERIAL=''
    for F in /data/persist/serial /etc/device_serial /etc/serial; do
      if [ -r "$F" ]; then
        SERIAL=$(head -c 128 "$F" 2>/dev/null | tr -d '\\r\\n ')
        [ -n "$SERIAL" ] && break
      fi
    done
    [ -n "$SERIAL" ] && printf 'SERIAL|%s\n' "$SERIAL"
    if [ -x /axon/bin/axctl ] || [ -x /axon/bin/axctl-v2 ]; then
      echo AXON_DEVICE
    else
      case "$HOSTNAME" in X*) echo AXON_DEVICE ;; *) echo NOT_AXON_DEVICE ;; esac
    fi
    """

    nonisolated static func startLiveViewScript(session: Body4LiveSession, username: String) -> String {
        let requestedSocket = shellQuote("/tmp/video-svrd/STREAM_ID_EVIDENCE")
        let fifo = shellQuote(session.fifo)
        let pid = shellQuote(session.pid)
        let log = shellQuote(session.log)
        let bootLog = shellQuote(session.bootLog)
        let worker = shellQuote(session.worker)
        let owner = shellQuote("root:\(username)")
        return """
        #!/bin/sh
        set +e
        SOCKET_REQUESTED=\(requestedSocket)
        SOCKET_DIR=${SOCKET_REQUESTED%/*}
        SOCKET_SELECTED=''
        SOCKET_TRIES=0
        # Session paths are UUID-scoped. Cleanup is performed by the matching
        # stop command, so never scan and kill every app session here: an old
        # SSH cleanup can otherwise race a new start and remove its FIFO.
        report_failure() {
          CODE="$1"
          DETAIL=$(cat \(bootLog) \(log) 2>/dev/null | tail -n 16 | tr '\n' ' ' | tr '|' '/')
          printf 'LIVEVIEW_FAILED|%s\\n' "$CODE"
          [ -n "$DETAIL" ] && printf 'LIVEVIEW_DETAIL|%s\\n' "$DETAIL"
          exit 0
        }
        while [ "$SOCKET_TRIES" -lt 20 ]; do
          if [ -S "$SOCKET_REQUESTED" ]; then
            SOCKET_SELECTED="$SOCKET_REQUESTED"
          else
            for CANDIDATE in "$SOCKET_DIR/STREAM_ID_EVIDENCE" "$SOCKET_DIR"/STREAM_ID_*; do
              [ -S "$CANDIDATE" ] || continue
              SOCKET_SELECTED="$CANDIDATE"
              break
            done
          fi
          [ -n "$SOCKET_SELECTED" ] && break
          SOCKET_TRIES=$((SOCKET_TRIES + 1))
          sleep 1
        done
        if [ -z "$SOCKET_SELECTED" ]; then
          ls -la "$SOCKET_DIR" > \(bootLog) 2>&1 || true
          report_failure STREAM_SOCKET_MISSING
        fi
        command -v gst-launch-1.0 >/dev/null 2>&1 || report_failure GST_MISSING
        rm -f \(fifo) \(pid) \(log) \(bootLog) \(worker)
        mkfifo \(fifo) || report_failure FIFO_CREATE_FAILED
        chown \(owner) \(fifo) || report_failure FIFO_OWNER_FAILED
        chmod 640 \(fifo) || report_failure FIFO_PERMISSION_FAILED
        cat > \(worker) <<'AXON_BODY4_WORKER'
        #!/bin/sh
        # Prefer a bounded low-bandwidth preview when the firmware exposes
        # the software decoder/encoder pair. Older camera images may only
        # have shmsrc/h264parse, so retain the known-good raw fallback.
        if gst-inspect-1.0 avdec_h264 >/dev/null 2>&1 && \\
           gst-inspect-1.0 x264enc >/dev/null 2>&1 && \\
           gst-inspect-1.0 videoscale >/dev/null 2>&1 && \\
           gst-inspect-1.0 videorate >/dev/null 2>&1 && \\
           gst-inspect-1.0 videoconvert >/dev/null 2>&1; then
          exec env GST_DEBUG=1 gst-launch-1.0 -q -e \\
            shmsrc socket-path="$1" is-live=true do-timestamp=true \\
            ! 'video/x-h264,stream-format=byte-stream,alignment=au' \\
            ! queue leaky=downstream max-size-buffers=4 \\
            ! h264parse config-interval=-1 \\
            ! avdec_h264 \\
            ! videoscale \\
            ! videorate \\
            ! videoconvert \\
            ! 'video/x-raw,width=640,height=360,framerate=12/1' \\
            ! x264enc bitrate=900 speed-preset=ultrafast tune=zerolatency key-int-max=24 bframes=0 \\
            ! h264parse config-interval=1 \\
            ! 'video/x-h264,stream-format=byte-stream,alignment=au' \\
            ! fdsink fd=1 sync=false > \(fifo) 2> \(log)
        fi
        exec env GST_DEBUG=1 gst-launch-1.0 -q -e \\
          shmsrc socket-path="$1" is-live=true do-timestamp=true \\
          ! 'video/x-h264,stream-format=byte-stream,alignment=au' \\
          ! queue leaky=downstream max-size-buffers=8 \\
          ! h264parse config-interval=-1 \\
          ! 'video/x-h264,stream-format=byte-stream,alignment=au' \\
          ! fdsink fd=1 sync=false > \(fifo) 2> \(log)
        AXON_BODY4_WORKER
        chmod 700 \(worker) || report_failure WORKER_CREATE_FAILED
        nohup /bin/sh \(worker) "$SOCKET_SELECTED" > \(bootLog) 2>&1 </dev/null &
        echo $! > \(pid)
        sleep 1
        kill -0 "$(cat \(pid))" 2>/dev/null || report_failure GST_LAUNCH_FAILED
        printf 'LIVE_SOCKET|%s\\n' "$SOCKET_SELECTED"
        printf 'LIVE_FIFO|%s\\n' \(fifo)
        """
    }

    nonisolated static func liveViewFailure(in output: String) -> String? {
        let normalizedOutput = output.replacingOccurrences(of: "\r", with: "")
        guard let marker = normalizedOutput.split(separator: "\n").first(where: { $0.hasPrefix("LIVEVIEW_FAILED|") }) else {
            return nil
        }
        let detail = normalizedOutput.split(separator: "\n")
            .first(where: { $0.hasPrefix("LIVEVIEW_DETAIL|") })
            .map { String($0.dropFirst("LIVEVIEW_DETAIL|".count)) } ?? ""
        switch marker.dropFirst("LIVEVIEW_FAILED|".count) {
        case "STREAM_SOCKET_MISSING":
            let message = "等待設備串流 socket 20 秒後仍未找到 /tmp/video-svrd/STREAM_ID_EVIDENCE"
            return detail.isEmpty ? message : "\(message)：\(detail)"
        case "GST_MISSING":
            return "設備缺少 GStreamer"
        case "FIFO_CREATE_FAILED":
            return "無法建立暫存 H.264 管道"
        case "FIFO_OWNER_FAILED", "FIFO_PERMISSION_FAILED":
            return "設備端無法設定 H.264 管道權限"
        case "WORKER_CREATE_FAILED":
            return "設備端無法建立 GStreamer 啟動腳本"
        case "GST_LAUNCH_FAILED":
            return detail.isEmpty ? "設備端 GStreamer 啟動失敗" : "設備端 GStreamer 啟動失敗：\(detail)"
        default:
            return detail.isEmpty ? "設備端直播服務回報錯誤" : "設備端直播服務回報錯誤：\(detail)"
        }
    }

    nonisolated static func livePipe(session: Body4LiveSession) -> String {
        "cat \(shellQuote(session.fifo))"
    }

    nonisolated static func liveStartupDetail(from output: String) -> String {
        let markers = output
            .replacingOccurrences(of: "\r", with: "")
            .split(separator: "\n")
            .map(String.init)
        let socket = markers.first(where: { $0.hasPrefix("LIVE_SOCKET|") })
            .map { String($0.dropFirst("LIVE_SOCKET|".count)) }
        if let socket, !socket.isEmpty {
            return "設備已建立 FIFO，正在等待 GStreamer 從 \(socket) 輸出 H.264。"
        }
        return "設備已建立 H.264 FIFO，正在等待 GStreamer 輸出。"
    }

    nonisolated static func liveViewDiagnostic(session: Body4LiveSession) -> String {
        let fifo = shellQuote(session.fifo)
        let pid = shellQuote(session.pid)
        let log = shellQuote(session.log)
        let bootLog = shellQuote(session.bootLog)
        return """
        set +e
        P=''
        [ -f \(pid) ] && P=$(cat \(pid) 2>/dev/null)
        case "$P" in
          ''|*[!0-9]*) echo 'LIVE_DIAG|PIPELINE_PID_MISSING' ;;
          *) kill -0 "$P" 2>/dev/null && echo 'LIVE_DIAG|PIPELINE_RUNNING' || echo 'LIVE_DIAG|PIPELINE_EXITED' ;;
        esac
        [ -p \(fifo) ] && echo 'LIVE_DIAG|FIFO_READY' || echo 'LIVE_DIAG|FIFO_MISSING'
        if [ -s \(log) ] || [ -s \(bootLog) ]; then
          DETAIL=$(cat \(bootLog) \(log) 2>/dev/null | tail -n 18 | tr '\\n' ' ' | tr '|' '/')
          [ -n "$DETAIL" ] && printf 'LIVE_DIAG_LOG|%s\\n' "$DETAIL"
        fi
        true
        """
    }

    nonisolated static func liveViewDiagnosticDescription(from output: String) -> String {
        let normalized = output.replacingOccurrences(of: "\r", with: "")
        let markers = normalized.split(separator: "\n").map(String.init)
        let detail = markers.first(where: { $0.hasPrefix("LIVE_DIAG_LOG|") })
            .map { String($0.dropFirst("LIVE_DIAG_LOG|".count)) }
        if markers.contains("LIVE_DIAG|PIPELINE_EXITED") {
            return detail.map { "GStreamer 已停止：\($0)" } ?? "GStreamer 已停止，請檢查設備端 shared-memory socket。"
        }
        if markers.contains("LIVE_DIAG|PIPELINE_PID_MISSING") {
            return detail.map { "找不到 GStreamer 行程：\($0)" } ?? "找不到設備端 GStreamer 行程。"
        }
        if markers.contains("LIVE_DIAG|FIFO_MISSING") {
            return "設備端 H.264 FIFO 不存在。"
        }
        if let detail {
            return "設備端串流 log：\(detail)"
        }
        if markers.contains("LIVE_DIAG|PIPELINE_RUNNING") {
            return "GStreamer 正在執行，但尚未從 shared-memory socket 取得 H.264 資料。"
        }
        return "尚未取得設備端串流診斷結果。"
    }

    nonisolated static func stopLiveView(session: Body4LiveSession) -> String {
        let fifo = shellQuote(session.fifo)
        let pid = shellQuote(session.pid)
        let log = shellQuote(session.log)
        let bootLog = shellQuote(session.bootLog)
        let worker = shellQuote(session.worker)
        return """
        set +e
        if [ -f \(pid) ]; then
          P=$(cat \(pid) 2>/dev/null)
          case "$P" in ''|*[!0-9]*) ;; *) kill -INT "$P" 2>/dev/null; sleep 1; kill -KILL "$P" 2>/dev/null ;; esac
        fi
        rm -f \(fifo) \(pid) \(log) \(bootLog) \(worker)
        true
        """
    }

    /// Recovers resources left behind when the app is killed while Body 4 live
    /// view is active. Every path comes from the fixed app-owned prefix and a
    /// freshly generated 32-character UUID token; no device service path is
    /// touched. PID values are validated and dangerous process-group PIDs are
    /// excluded before attempting a graceful stop followed by a hard stop.
    nonisolated static let recoverStaleLiveSessions = """
    set +e
    for PID_FILE in /tmp/axonview_body4_live_*.pid; do
      [ -f "$PID_FILE" ] || continue
      TOKEN=${PID_FILE#/tmp/axonview_body4_live_}
      TOKEN=${TOKEN%.pid}
      case "$TOKEN" in
        ''|*[!0-9A-Fa-f]*) continue ;;
      esac
      [ "${#TOKEN}" -eq 32 ] || continue
      PID=$(cat "$PID_FILE" 2>/dev/null)
      case "$PID" in
        ''|0|1|*[!0-9]*) PID='' ;;
      esac
      if [ -n "$PID" ]; then
        # A reused PID must not make recovery terminate an unrelated
        # process. The app's worker is expected to be gst-launch; if procfs
        # is available, require that identity before sending a signal.
        if [ -r "/proc/$PID/cmdline" ]; then
          CMD=$(tr '\000' ' ' < "/proc/$PID/cmdline" 2>/dev/null)
          case "$CMD" in
            *gst-launch-1.0*|*/axonview_body4_live_*) ;;
            *) PID='' ;;
          esac
        fi
      fi
      if [ -n "$PID" ]; then
        kill -INT "$PID" 2>/dev/null || true
        sleep 1
        kill -KILL "$PID" 2>/dev/null || true
      fi
      BASE=/tmp/axonview_body4_live_$TOKEN
      rm -f -- "$BASE.h264" "$BASE.pid" "$BASE.log" "$BASE.boot.log" "$BASE.worker.sh"
    done
    true
    """

    nonisolated static let staleLiveSessionProbe = """
    for PID_FILE in /tmp/axonview_body4_live_*.pid; do
      [ -f "$PID_FILE" ] || continue
      TOKEN=${PID_FILE#/tmp/axonview_body4_live_}
      TOKEN=${TOKEN%.pid}
      case "$TOKEN" in
        [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) echo STALE_LIVE ;;
      esac
    done
    true
    """

    nonisolated static let readConfiguration = """
    AXCTL=/axon/bin/axctl-v2
    [ -x \"$AXCTL\" ] || AXCTL=/axon/bin/axctl
    \"$AXCTL\" cfg -get-config 2>&1
    """

    nonisolated static let readStorage = "df -B1 /data 2>/dev/null | awk 'NR==2 {print \"STORAGE|\" $2 \"|\" $3 \"|\" $4; exit}'"

    nonisolated static let listMedia = """
    set +e
    OUT=/tmp/axonview_body4_media_$$.txt
    trap 'rm -f "$OUT" "$OUT.clean"' EXIT HUP INT TERM
    : > "$OUT"
    printf 'MEDIA_SCAN|BEGIN\\n'
    add_matches() {
      d="$1"
      printf 'MEDIA_SCAN|ROOT|%s\\n' "$d"
      [ -d "$d" ] || { printf 'MEDIA_SCAN|MISSING|%s\\n' "$d"; return 0; }
      find "$d" -type f \\( -iname "*.mp4" -o -iname "*.mov" -o -iname "*.m4v" -o -iname "*.avi" -o -iname "*.mkv" -o -iname "*.ts" -o -iname "*.h264" -o -iname "*.264" -o -iname "*.moov" \\) 2>/dev/null >> "$OUT" || true
    }
    add_matches /data/evidences
    for d in /media /mnt /sdcard; do
      add_matches "$d"
    done
    grep -v '/data/body3_ctf/' "$OUT" 2>/dev/null | grep -v '/data/body4_ctf/' | grep -v '/cleared_evidences_' > "$OUT.clean" 2>/dev/null || : > "$OUT.clean"
    mv "$OUT.clean" "$OUT" 2>/dev/null || true
    sort -u "$OUT" -o "$OUT" 2>/dev/null || true
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      META=$(stat -c '%s|%Y' "$f" 2>/dev/null || echo '0|0')
      SZ=${META%%|*}
      MT=${META#*|}
      case "$SZ" in ''|*[!0-9]*) SZ=0 ;; esac
      case "$MT" in ''|*[!0-9]*) MT=0 ;; esac
      echo "FILE|$SZ|$MT|$f"
    done < "$OUT"
    printf 'COUNT|%s\\n' "$(wc -l < "$OUT" 2>/dev/null | tr -d ' ')"
    printf 'MEDIA_SCAN|DONE\\n'
    """

    nonisolated static func mediaScanDetail(in output: String, standardError: String = "") -> String {
        let normalized = output.replacingOccurrences(of: "\r", with: "")
        if let marker = normalized.split(separator: "\n").last(where: { $0.hasPrefix("MEDIA_SCAN|ROOT|") }) {
            let root = String(marker.dropFirst("MEDIA_SCAN|ROOT|".count))
            return "掃描 \(root) 時未完成"
        }
        let error = standardError
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !error.isEmpty {
            return "設備端錯誤：\(String(error.prefix(240)))"
        }
        return "設備沒有回傳完成標記"
    }

    nonisolated static func mediaScanProgress(for line: String) -> String? {
        if line == "MEDIA_SCAN|BEGIN" {
            return "正在準備掃描設備媒體"
        }
        if line.hasPrefix("MEDIA_SCAN|ROOT|") {
            return "正在掃描 \(line.dropFirst("MEDIA_SCAN|ROOT|".count))"
        }
        if line.hasPrefix("COUNT|") {
            return "正在整理設備影片（\(line.dropFirst("COUNT|".count)) 筆）"
        }
        return nil
    }

    nonisolated static func apply(_ configuration: Body4Configuration) -> String {
        let audio = configuration.preRollAudioEnabled ? "true" : "false"
        return """
        set -e
        AXCTL=/axon/bin/axctl-v2
        [ -x \"$AXCTL\" ] || AXCTL=/axon/bin/axctl
        \"$AXCTL\" cfg -resolution \"\(configuration.quality.rawValue)\"
        sleep 1
        \"$AXCTL\" cfg -preroll-audio \(audio)
        sleep 1
        \"$AXCTL\" cfg -pre-roll-buffer \(configuration.preRollSeconds)
        sleep 1
        rm -f /data/moria/common.admv2_cfg.GetConfigRsp.db 2>/dev/null || true
        \"$AXCTL\" cfg -get-config
        """
    }

    nonisolated static func delete(_ path: String) -> String? {
        AxonRemoteMediaDeletion.command(for: path)
    }

    nonisolated static func streamMedia(_ path: String, offset: Int64 = 0) -> String {
        AxonResumableDownload.streamCommand(quotedRemotePath: shellQuote(path), offset: offset)
    }

    nonisolated static func statMedia(_ path: String) -> String {
        "stat -c '%s' -- \(shellQuote(path)) 2>/dev/null"
    }

    nonisolated static func thumbnailPath(for mediaPath: String) -> String? {
        let directory = (mediaPath as NSString).deletingLastPathComponent
        let thumbnail = "\(directory)/thumbnail.h264"
        return isEvidencePath(thumbnail) ? thumbnail : nil
    }

    nonisolated static func readThumbnail(_ path: String) -> String {
        "dd if=\(shellQuote(path)) bs=1024 count=1024 2>/dev/null"
    }

    nonisolated static func readThumbnailBase64(_ path: String) -> String {
        let quotedPath = shellQuote(path)
        return """
        (
        if [ -r \(quotedPath) ]; then
          printf 'PREVIEW_DATA|'
          dd if=\(quotedPath) bs=1024 count=1024 2>/dev/null | (base64 2>/dev/null || busybox base64 2>/dev/null) | tr -d '\\n'
          printf '\\nPREVIEW_OK\\n'
        else
          printf 'PREVIEW_MISSING\\n'
        fi
        )
        """
    }

    nonisolated static func isEvidencePath(_ path: String) -> Bool {
        isMediaPath(path) && path.hasPrefix("/data/evidences/")
    }

    nonisolated static func isMediaPath(_ path: String) -> Bool {
        let roots = ["/data/evidences/", "/media/", "/mnt/", "/sdcard/"]
        guard roots.contains(where: { path.hasPrefix($0) }) else { return false }
        return !path.contains("\0") &&
            !path.contains("..") &&
            !path.contains("|") &&
            !path.contains("\n") &&
            !path.contains("\r")
    }

    nonisolated static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

private enum Body4ConfigurationDecoder {
    nonisolated static func decode(_ output: String) throws -> Body4Configuration {
        guard let object = configurationJSONObject(in: output),
              let quality = Body4VideoQuality.fromDevice(value(for: ["videoQuality"], in: object) as? String),
              let preRoll = parsePreRoll(value(for: ["preEventBuffer"], in: object)) else {
            throw Body4SSHError.invalidConfiguration
        }
        let audioValue = value(for: ["preEventBufferAudio"], in: object)
        let audioObject = audioValue as? [String: Any]
        let audio = (audioValue as? Bool) ?? (audioObject?["enabled"] as? Bool) ?? false
        return Body4Configuration(quality: quality, preRollSeconds: preRoll, preRollAudioEnabled: audio)
    }

    nonisolated static func decodeStorage(_ output: String) -> (total: Int64, used: Int64, available: Int64) {
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "|")
            guard parts.count == 4, parts[0] == "STORAGE",
                  let total = Int64(parts[1]), let used = Int64(parts[2]), let available = Int64(parts[3]) else { continue }
            return (total, used, available)
        }
        return (0, 0, 0)
    }

    nonisolated static func hostname(from output: String) -> String? {
        output.split(separator: "\n").first { $0.hasPrefix("HOSTNAME|") }.map { String($0.dropFirst("HOSTNAME|".count)) }
    }

    nonisolated static func serialNumber(from output: String) -> String? {
        output.split(separator: "\n").first { $0.hasPrefix("SERIAL|") }
            .map { String($0.dropFirst("SERIAL|".count)).trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    private nonisolated static func parsePreRoll(_ value: Any?) -> Int? {
        if let number = value as? Int, Body4Configuration.allowedPreRolls.contains(number) { return number }
        let text = (value as? String ?? "").uppercased()
        if text.contains("OFF") { return 0 }
        let digits = text.split { !$0.isNumber }.first { !$0.isEmpty }.flatMap { Int($0) }
        return digits.flatMap { Body4Configuration.allowedPreRolls.contains($0) ? $0 : nil }
    }

    private nonisolated static func configurationJSONObject(in text: String) -> [String: Any]? {
        var searchStart = text.startIndex
        while let start = text[searchStart...].firstIndex(of: "{") {
            guard let (object, nextIndex) = jsonObject(startingAt: start, in: text) else {
                searchStart = text.index(after: start)
                continue
            }
            if value(for: ["videoQuality"], in: object) != nil ||
                value(for: ["preEventBuffer"], in: object) != nil {
                return object
            }
            searchStart = nextIndex
        }
        return nil
    }

    private nonisolated static func jsonObject(
        startingAt start: String.Index,
        in text: String
    ) -> ([String: Any], String.Index)? {
        var depth = 0
        var quoted = false
        var escaped = false
        var index = start
        while index < text.endIndex {
            let character = text[index]
            if quoted {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
            } else if character == "\"" {
                quoted = true
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    let json = String(text[start...index])
                    let nextIndex = text.index(after: index)
                    guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
                        return nil
                    }
                    return (object, nextIndex)
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    private nonisolated static func value(for keys: Set<String>, in object: Any) -> Any? {
        if let dictionary = object as? [String: Any] {
            for (key, nestedValue) in dictionary {
                if keys.contains(key) { return nestedValue }
                if let nested = value(for: keys, in: nestedValue) { return nested }
            }
        } else if let array = object as? [Any] {
            for nestedValue in array {
                if let nested = value(for: keys, in: nestedValue) { return nested }
            }
        }
        return nil
    }
}
