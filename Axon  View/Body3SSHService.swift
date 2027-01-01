//
//  Body3SSHService.swift
//  Axon View
//
//  Body 3 management over SSH. The desktop utility uses the same transport,
//  but several Body 3 firmware builds require an interactive root shell for
//  axctl configuration and protected evidence files.
//

import Citadel
import Combine
import CryptoKit
import Foundation
import NIOCore
import NIOSSH
import UIKit

struct Body3Endpoint: Hashable {
    let host: String
    let port: Int
    let trustedHostKey: String

    init(host: String, port: Int = 22, trustedHostKey: String) {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port
        self.trustedHostKey = trustedHostKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum Body3VideoQuality: String, CaseIterable, Identifiable {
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

    nonisolated static func fromDevice(_ value: String?) -> Body3VideoQuality? {
        let normalized = (value ?? "").uppercased()
        if normalized.contains("QHD") || normalized.contains("HIGH_HD") { return .qhd }
        if normalized.contains("FHD") || normalized.contains("FULL_HD") { return .fhd }
        if normalized == "HD" || normalized.contains("LOW_HD") { return .hd }
        if normalized == "SD" || normalized.contains("LOW_SD") { return .sd }
        return nil
    }

    nonisolated var resolutionCandidates: [String] {
        switch self {
        case .qhd, .fhd: ["QHD", "HIGH_HD", "FHD"]
        case .hd: ["HD", "LOW_HD"]
        case .sd: ["SD", "LOW_SD"]
        }
    }

    nonisolated func matches(_ actual: Body3VideoQuality?) -> Bool {
        guard let actual else { return false }
        switch self {
        case .qhd, .fhd: return actual == .qhd || actual == .fhd
        default: return actual == self
        }
    }
}

enum Body3AutoUpload: String, CaseIterable, Identifiable {
    case off
    case wifi
    case lte

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "關閉"
        case .wifi: "Wi-Fi"
        case .lte: "行動網路"
        }
    }

    nonisolated static func fromDevice(_ value: String?) -> Body3AutoUpload? {
        let normalized = (value ?? "").lowercased()
        if normalized.contains("wifi") || normalized.contains("wi-fi") { return .wifi }
        if normalized.contains("lte") || normalized.contains("cellular") || normalized.contains("mobile") { return .lte }
        if normalized.contains("off") || normalized.contains("disabled") || normalized.contains("none") { return .off }
        return nil
    }
}

enum Body3AspectRatio: String, CaseIterable, Identifiable {
    case fourThree = "4_3"
    case sixteenNine = "16_9"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fourThree: "4:3"
        case .sixteenNine: "16:9"
        }
    }

    nonisolated static func fromDevice(_ value: String?) -> Body3AspectRatio? {
        let normalized = (value ?? "").uppercased()
        if normalized.contains("4_3") || normalized.contains("4:3") { return .fourThree }
        if normalized.contains("16_9") || normalized.contains("16:9") { return .sixteenNine }
        return nil
    }
}

struct Body3Configuration: Equatable {
    var quality: Body3VideoQuality = .qhd
    var preRollSeconds = 120
    var preRollAudioEnabled = false
    var autoUpload: Body3AutoUpload = .off
    var aspectRatio: Body3AspectRatio = .sixteenNine
    var sleepMode = false

    nonisolated static let allowedPreRolls = [0, 30, 60, 90, 120]
}

struct Body3DeviceSnapshot: Equatable {
    let hostname: String
    let storageTotal: Int64
    let storageUsed: Int64
    let storageAvailable: Int64
    let configuration: Body3Configuration

    var storageUsage: Double {
        guard storageTotal > 0 else { return 0 }
        return Double(storageUsed) / Double(storageTotal)
    }
}

struct Body3MediaFile: Identifiable, Hashable {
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

struct Body3TransferResult: Equatable {
    let localURL: URL
    let bytes: Int64
    let sha256: String
}

enum Body3DownloadCompletion {
    nonisolated static func canFinishAfterStreamError(
        _ error: Error, receivedBytes: Int64, expectedBytes: Int64,
        localBytes: Int64, hasStandardError: Bool
    ) -> Bool {
        guard expectedBytes > 0, receivedBytes == expectedBytes,
              localBytes == expectedBytes, !hasStandardError,
              let channelError = error as? ChannelError else { return false }
        switch channelError {
        case .alreadyClosed, .inputClosed, .eof: return true
        default: return false
        }
    }

    nonisolated static func finish(
        temporary: URL, destination: URL, expectedBytes: Int64
    ) throws -> Body3TransferResult {
        try Task.checkCancellation()
        let attributes = try FileManager.default.attributesOfItem(atPath: temporary.path)
        guard expectedBytes >= 0,
              (attributes[.size] as? NSNumber)?.int64Value == expectedBytes else {
            throw CocoaError(.fileReadCorruptFile)
        }

        // Hash the verified partial before moving it. A local failure must
        // leave the resumable file and any previous completed download intact.
        let digest = try AxonFileDigest.sha256(of: temporary)
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
        return Body3TransferResult(localURL: destination, bytes: expectedBytes, sha256: digest)
    }
}

enum Body3SSHError: LocalizedError {
    case missingEndpoint
    case invalidPort
    case notConnected
    case invalidDevice
    case rootAccessUnavailable
    case privilegedCommandFailed
    case downloadFailed(String)
    case liveViewUnavailable(String)
    case previewUnavailable
    case unsupportedPath
    case invalidPreRoll
    case sftpUnavailable
    case mediaListTimedOut
    case mediaListFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingEndpoint: "請輸入 Body 3 的 SSH 位址。"
        case .invalidPort: "SSH 連接埠必須介於 1 到 65535。"
        case .notConnected: "尚未建立 Body 3 SSH 連線。"
        case .invalidDevice: "此 SSH 主機不是已驗證的 Body 3 攝影機。"
        case .rootAccessUnavailable: "設備未接受 root 權限驗證，無法讀取受保護的 Body 3 資料。"
        case .privilegedCommandFailed: "Body 3 管理指令執行失敗，請重新讀取設備狀態。"
        case .downloadFailed(let detail): "影片下載失敗：\(detail)"
        case .liveViewUnavailable(let detail): "Body 3 即時畫面未啟動：\(detail)"
        case .previewUnavailable: "無法讀取這段影片的低流量預覽。"
        case .unsupportedPath: "只允許操作設備媒體目錄內的檔案。"
        case .invalidPreRoll: "不支援的 Body 3 預錄秒數。"
        case .sftpUnavailable: "此 Body 3 韌體的 SFTP 不可用，App 不會啟動未驗證的 HTTP 檔案服務。"
        case .mediaListTimedOut:
            "讀取 Body 3 影片清單逾時（25 秒）：設備的 SSH find/stat 沒有回應。請確認相機 Wi-Fi、SSH 服務與媒體目錄。"
        case .mediaListFailed(let detail): "Body 3 影片清單讀取失敗：\(detail)"
        }
    }
}

actor Body3SSHTransport {
    private var client: SSHClient?
    private var username = ""
    private var rootPassword = ""
    private var endpoint: Body3Endpoint?
    private(set) var serialNumber: String?

    func connect(endpoint: Body3Endpoint, username: String, password: String) async throws -> String {
        await disconnect()
        guard !endpoint.host.isEmpty else { throw Body3SSHError.missingEndpoint }
        guard (1...65535).contains(endpoint.port) else { throw Body3SSHError.invalidPort }

        let connectedClient = try await Self.connectClient(
            endpoint: endpoint,
            username: username,
            password: password
        )
        client = connectedClient
        self.username = username
        rootPassword = password
        self.endpoint = endpoint

        do {
            let identity = try await run(Body3Command.identity)
            guard identity.components(separatedBy: .newlines).contains("AXON_DEVICE") else { throw Body3SSHError.invalidDevice }
            serialNumber = Body3ConfigurationDecoder.serialNumber(from: identity)
            return Body3ConfigurationDecoder.hostname(from: identity) ?? "BODY 3"
        } catch {
            try? await connectedClient.close()
            client = nil
            self.username = ""
            rootPassword = ""
            self.endpoint = nil
            serialNumber = nil
            throw error
        }
    }

    func disconnect() async {
        guard let closingClient = client else { return }
        // A session whose Wi-Fi is gone cannot run the remote teardown. Every
        // step would wait 15 seconds for a channel, which used to consume the
        // whole time limit of the next connection.
        if await SSHDeadline.answers(closingClient, within: 4) {
            // Full daemon/watchdog teardown belongs only to disconnect. Stopping
            // a preview must leave the camera AP available for media transfers.
            let user = username
            let password = rootPassword
            _ = await SSHDeadline.value(seconds: 20) {
                _ = try? await self.runAsRoot(
                    Body3Command.releaseLiveResources,
                    using: closingClient,
                    credentialUsername: user,
                    credentialPassword: password
                )
                return true
            }
        }
        await abandon(closingClient)
    }

    /// Drops a dead session locally. Nothing is sent to the camera.
    func abandonSession() async {
        await abandon(client)
    }

    func linkStatus() -> SSHLinkStatus { SSHLinkStatus.current(for: client) }

    func sessionAnswers() async -> Bool {
        guard let client else { return false }
        return await SSHDeadline.answers(client, within: 5)
    }

    private func abandon(_ closingClient: SSHClient?) async {
        if client === closingClient {
            client = nil
            username = ""
            rootPassword = ""
            endpoint = nil
            serialNumber = nil
        }
        await SSHDeadline.close(closingClient)
    }

    func refreshSnapshot() async throws -> Body3DeviceSnapshot {
        let identity = try await run(Body3Command.identity)
        guard identity.contains("AXON_DEVICE") else { throw Body3SSHError.invalidDevice }
        let configuration = Body3ConfigurationDecoder.decode(try await runAsRoot(Body3Command.readConfiguration))
        let storage = Body3ConfigurationDecoder.decodeStorage(try await runAsRoot(Body3Command.readStorage))
        let hostname = Body3ConfigurationDecoder.hostname(from: identity) ?? "BODY 3"
        return Body3DeviceSnapshot(
            hostname: hostname,
            storageTotal: storage.total,
            storageUsed: storage.used,
            storageAvailable: storage.available,
            configuration: configuration
        )
    }

    func apply(configuration: Body3Configuration) async throws -> Body3DeviceSnapshot {
        guard Body3Configuration.allowedPreRolls.contains(configuration.preRollSeconds) else {
            throw Body3SSHError.invalidPreRoll
        }
        _ = try await runAsRoot(Body3Command.apply(configuration))
        let snapshot = try await refreshSnapshot()
        guard configuration.quality.matches(snapshot.configuration.quality),
              configuration.preRollSeconds == snapshot.configuration.preRollSeconds,
              configuration.preRollAudioEnabled == snapshot.configuration.preRollAudioEnabled,
              configuration.autoUpload == snapshot.configuration.autoUpload,
              configuration.aspectRatio == snapshot.configuration.aspectRatio,
              configuration.sleepMode == snapshot.configuration.sleepMode else {
            throw Body3SSHError.privilegedCommandFailed
        }
        return snapshot
    }

    func listMedia() async throws -> [Body3MediaFile] {
        // Body 3 firmware commonly permits only one authenticated SSH TCP
        // session. Reuse the verified management transport instead of opening
        // a second connection that the device closes as ChannelError(0).
        guard client != nil else {
            throw Body3SSHError.notConnected
        }
        try Task.checkCancellation()
        let output = try await runAsRoot(
            Body3Command.listMedia,
            maxResponseSize: 512 * 1024
        )
        return try Body3MediaListing.parse(output)
    }

    func download(
        _ media: Body3MediaFile,
        stage: @escaping @Sendable (String) -> Void = { _ in },
        progress: @escaping @Sendable (AxonTransferProgress) -> Void = { _ in }
    ) async throws -> Body3TransferResult {
        guard Body3Command.isMediaPath(media.remotePath) else { throw Body3SSHError.unsupportedPath }
        guard let client else { throw Body3SSHError.notConnected }
        let (destination, temporary) = try Self.downloadDestination(for: media.remotePath)

        let expectedBytes: Int64
        do {
            stage("正在建立 SFTP 並開啟影片")
            expectedBytes = try await downloadUsingSFTP(media, client: client, progress: progress)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            let sftpDetail = error.localizedDescription
            do {
                stage("SFTP 未完成，正在切換 SSH 下載")
                expectedBytes = try await downloadUsingSSHStream(media, client: client, progress: progress)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw Body3SSHError.downloadFailed(
                    "SFTP：\(Self.shortError(sftpDetail))；SSH cat：\(Self.shortError(error.localizedDescription))"
                )
            }
        }

        // Finalization is local. Never restart SSH when hashing, closing the
        // local file, or moving it into Documents fails.
        stage("資料已接收，正在驗證並儲存到 iPhone")
        do {
            return try Body3DownloadCompletion.finish(
                temporary: temporary, destination: destination, expectedBytes: expectedBytes
            )
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw Body3SSHError.downloadFailed(
                "資料已接收，但本機驗證或儲存失敗：\(Self.shortError(error.localizedDescription))。已保留暫存檔，請重試。"
            )
        }
    }

    func interruptMediaConnection() async {
        // A stalled transfer must not run daemon/AP teardown. Closing only
        // this SSH TCP transport also unblocks non-cancellable NIO reads.
        let interruptedClient = client
        client = nil
        try? await interruptedClient?.close()
    }

    private func downloadUsingSFTP(
        _ media: Body3MediaFile,
        client: SSHClient,
        progress: @escaping @Sendable (AxonTransferProgress) -> Void
    ) async throws -> Int64 {
        let (_, temporary) = try Self.downloadDestination(for: media.remotePath)

        let sftp: SFTPClient
        do {
            sftp = try await client.openSFTP()
        } catch {
            throw Body3SSHError.sftpUnavailable
        }
        do {
            let result = try await downloadOpenSFTPFile(media, sftp: sftp,
                                                      temporary: temporary, progress: progress)
            try? await sftp.close()
            return result
        } catch {
            // Finish closing this child before opening the fallback exec.
            try? await sftp.close()
            throw error
        }
    }

    private func downloadOpenSFTPFile(
        _ media: Body3MediaFile, sftp: SFTPClient, temporary: URL,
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
            }
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            try handle.seekToEnd()
            var position = resumeOffset
            var throttle = AxonProgressThrottle()
            progress(AxonTransferProgress(bytesTransferred: Int64(position), totalBytes: Int64(fileSize), startedAt: startedAt, updatedAt: Date()))
            while position < fileSize {
                try Task.checkCancellation()
                // One-megabyte reads reduce SFTP request/response overhead
                // without loading the complete recording into memory.
                let count = UInt32(min(UInt64(1024 * 1024), fileSize - position))
                let bytes = try await file.read(from: position, length: count)
                guard bytes.readableBytes > 0 else { throw CocoaError(.fileReadCorruptFile) }
                try handle.write(contentsOf: Data(bytes.readableBytesView))
                position += UInt64(bytes.readableBytes)
                let update = AxonTransferProgress(bytesTransferred: Int64(position), totalBytes: Int64(fileSize), startedAt: startedAt, updatedAt: Date())
                if throttle.shouldReport(update) { progress(update) }
            }
            guard position == fileSize else { throw CocoaError(.fileReadCorruptFile) }
            try Task.checkCancellation()
            try handle.synchronize()
            try handle.close()
            return Int64(fileSize)
        }

        let localSize = try Self.fileSize(at: temporary)
        guard localSize == remoteSize else { throw CocoaError(.fileReadCorruptFile) }
        return remoteSize
    }

    private func downloadUsingSSHStream(
        _ media: Body3MediaFile,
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
        let startedAt = Date()
        var received = existingSize
        var stderr = Data()
        progress(AxonTransferProgress(bytesTransferred: received, totalBytes: expectedBytes, startedAt: startedAt, updatedAt: Date()))
        var throttle = AxonProgressThrottle()
        // A retry may already have the full file after a channel-close race.
        // The fresh remote stat above is still mandatory; do not execute a
        // tail/cat at EOF or download the same bytes again.
        if existingSize == expectedBytes {
            try Task.checkCancellation()
            return expectedBytes
        }
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        try handle.seekToEnd()
        do {
            try await client.withExec(Body3Command.streamMedia(media.remotePath, offset: existingSize)) { inbound, _ in
                for try await output in inbound {
                    try Task.checkCancellation()
                    switch output {
                    case .stdout(let bytes):
                        let data = Data(bytes.readableBytesView)
                        guard Int64(data.count) <= expectedBytes - received else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        try handle.write(contentsOf: data)
                        received += Int64(data.count)
                        let update = AxonTransferProgress(bytesTransferred: received, totalBytes: expectedBytes, startedAt: startedAt, updatedAt: Date())
                        if throttle.shouldReport(update) { progress(update) }
                    case .stderr(let bytes):
                        stderr.append(contentsOf: bytes.readableBytesView.prefix(max(0, 4096 - stderr.count)))
                    }
                }
            }
        } catch {
            try Task.checkCancellation()
            // Some firmware closes its output side with the last payload.
            // Permit only typed EOF/closed errors after exact remote-stat and
            // on-disk byte checks. A nonzero exit, local I/O error, truncated
            // transfer, stderr, or cancellation must still fail.
            guard Body3DownloadCompletion.canFinishAfterStreamError(
                error, receivedBytes: received, expectedBytes: expectedBytes,
                localBytes: (try? Self.fileSize(at: temporary)) ?? -1,
                hasStandardError: !stderr.isEmpty
            ) else { throw error }
        }

        guard received == expectedBytes else {
            let detail = String(data: stderr.prefix(256), encoding: .utf8) ?? ""
            throw Body3SSHError.downloadFailed(
                "SSH cat 回傳 \(received) bytes，設備 stat 為 \(expectedBytes) bytes。\(Self.shortError(detail))"
            )
        }
        try Task.checkCancellation()
        try handle.synchronize()
        try handle.close()
        return received
    }

    func makePreviewURL(for media: Body3MediaFile, proxy: AxonLoopbackMediaProxy) async throws -> URL {
        guard Body3Command.isMediaPath(media.remotePath) else { throw Body3SSHError.unsupportedPath }
        guard let client else { throw Body3SSHError.notConnected }
        let contentLength = try await remoteFileSize(media.remotePath, client: client)
        guard contentLength >= 0 else { throw Body3SSHError.previewUnavailable }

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

    func delete(_ media: Body3MediaFile) async throws {
        guard Body3Command.isMediaPath(media.remotePath) else { throw Body3SSHError.unsupportedPath }
        guard let command = Body3Command.delete(media.remotePath) else { throw Body3SSHError.unsupportedPath }
        let output = try await runAsRoot(command)
        guard output.contains("DELETE_OK") else { throw Body3SSHError.privilegedCommandFailed }
    }

    func discardPartialDownload(for media: Body3MediaFile) throws {
        guard Body3Command.isMediaPath(media.remotePath) else { throw Body3SSHError.unsupportedPath }
        let (_, temporary) = try Self.downloadDestination(for: media.remotePath)
        try? FileManager.default.removeItem(at: temporary)
    }

    func thumbnail(for media: Body3MediaFile) async throws -> H264ThumbnailPreview {
        guard media.supportsThumbnailPreview,
              let thumbnailPath = Body3Command.thumbnailPath(for: media.remotePath) else {
            throw Body3SSHError.previewUnavailable
        }

        // Do not share the management client with a list refresh. A cancelled
        // thumbnail read used to leave the next `find` command with an active
        // Citadel channel on Body 3 firmware.
        guard let endpoint else { throw Body3SSHError.notConnected }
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
                        Body3Command.readThumbnail(thumbnailPath),
                        maxResponseSize: 1_200_000,
                        client: thumbnailClient
                    )
                    if !data.isEmpty {
                        return H264ThumbnailPreview(id: media.id, title: media.name, data: data)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Fall through to the root-readable bounded base64 path.
                }

                try Task.checkCancellation()
                let output = try await runAsRoot(
                    Body3Command.readThumbnailBase64(thumbnailPath),
                    using: thumbnailClient,
                    credentialUsername: thumbnailUsername,
                    credentialPassword: thumbnailPassword
                )
                guard let encoded = output.split(separator: "\n").first(where: { $0.hasPrefix("PREVIEW_DATA|") }),
                      let data = Data(base64Encoded: String(encoded.dropFirst("PREVIEW_DATA|".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)),
                      !data.isEmpty else {
                    throw Body3SSHError.previewUnavailable
                }
                return H264ThumbnailPreview(id: media.id, title: media.name, data: data)
            } onCancel: {
                Task { await thumbnailCloseGate.close() }
            }
            await thumbnailCloseGate.close()
            return preview
        } catch {
            await thumbnailCloseGate.close()
            throw error
        }
    }

    func startLiveView(targetAddress: String, port: UInt16) async throws {
        guard Self.isIPv4Address(targetAddress), port >= 1024 else {
            throw Body3SSHError.invalidDevice
        }
        do {
            let output = try await runAsRoot(Body3Command.startLiveView(targetAddress: targetAddress, port: port))
            if let reason = Body3Command.liveViewFailure(in: output) {
                throw Body3SSHError.liveViewUnavailable(reason)
            }
            guard output.split(separator: "\n").contains("LIVEVIEW_OK") else {
                throw Body3SSHError.privilegedCommandFailed
            }
        } catch {
            await stopLiveView()
            throw error
        }
    }

    func stopLiveView() async {
        guard let activeClient = client, linkStatus() == .open else { return }
        _ = await SSHDeadline.value(seconds: 25) {
            _ = try? await self.runAsRoot(Body3Command.stopLiveView, using: activeClient)
            return true
        }
    }

    func liveViewDiagnostic() async -> String? {
        guard client != nil else { return nil }
        return try? await runAsRoot(
            Body3Command.liveViewDiagnostic,
            maxResponseSize: 96 * 1024
        )
    }

    private func run(_ command: String, maxResponseSize: Int = 2 * 1024 * 1024) async throws -> String {
        guard let client else { throw Body3SSHError.notConnected }
        let output = try await client.executeCommand(command, maxResponseSize: maxResponseSize, mergeStreams: true)
        return String(buffer: output)
    }

    private func readBinary(
        _ command: String,
        maxResponseSize: Int,
        client: SSHClient? = nil
    ) async throws -> Data {
        guard let client = client ?? self.client else { throw Body3SSHError.notConnected }
        let output = try await client.executeCommand(
            command,
            maxResponseSize: maxResponseSize,
            mergeStreams: false
        )
        return Data(output.readableBytesView)
    }

    private static func isIPv4Address(_ value: String) -> Bool {
        let parts = value.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
    }

    private func runAsRoot(
        _ command: String,
        using sessionClient: SSHClient? = nil,
        credentialUsername: String? = nil,
        credentialPassword: String? = nil,
        maxResponseSize: Int = 2 * 1024 * 1024
    ) async throws -> String {
        guard let client = sessionClient ?? self.client else { throw Body3SSHError.notConnected }
        // Upload first, then send only a short command through su's PTY.
        // Interactive terminal input is not a reliable script-upload channel.
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let path = "/tmp/axonview_body3_root_\(token).sh"
        let quoted = Body3Command.shellQuote(path)
        let encodedPath = Body3Command.shellQuote(path + ".b64")
        let cleanup = "rm -f -- \(quoted) \(encodedPath)"
        do {
            let encoded = Array(Data(command.utf8).base64EncodedString().utf8)
            for offset in stride(from: 0, to: encoded.count, by: 1_200) {
                try Task.checkCancellation()
                let chunk = String(decoding: encoded[offset..<min(offset + 1_200, encoded.count)], as: UTF8.self)
                let redirect = offset == 0 ? ">" : ">>"
                _ = try await client.executeCommand(
                    "umask 077; printf %s \(Body3Command.shellQuote(chunk)) \(redirect) \(encodedPath)",
                    maxResponseSize: 512, mergeStreams: false
                )
            }
            _ = try await client.executeCommand(
                "base64 -d \(encodedPath) > \(quoted) && chmod 700 \(quoted)",
                maxResponseSize: 512, mergeStreams: false
            )
            let output = try await runRootPTY(
                "/bin/sh \(quoted)", using: client,
                credentialUsername: credentialUsername, credentialPassword: credentialPassword,
                maxResponseSize: maxResponseSize
            )
            _ = try? await client.executeCommand(cleanup, maxResponseSize: 256, mergeStreams: false)
            return output
        } catch {
            _ = try? await client.executeCommand(cleanup, maxResponseSize: 256, mergeStreams: false)
            throw error
        }
    }

    private func runRootPTY(
        _ command: String,
        using sessionClient: SSHClient? = nil,
        credentialUsername: String? = nil,
        credentialPassword: String? = nil,
        maxResponseSize: Int = 2 * 1024 * 1024
    ) async throws -> String {
        guard let client = sessionClient ?? self.client else { throw Body3SSHError.notConnected }
        let rootUsername = credentialUsername ?? username
        let rootCredential = credentialPassword ?? rootPassword
        guard !rootCredential.isEmpty else { throw Body3SSHError.rootAccessUnavailable }

        let marker = "AXON_ROOT_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        // The client closes the PTY after receiving this marker. Avoid an
        // immediate remote `exit`, which can race the final marker on camera
        // SSH servers and turn a successful root command into a false failure.
        let framedCommand = "stty -echo; \(command); status=$?; printf '\\n\(marker)|%s\\n' \"$status\"\n"
        var transcript = ""
        let needsRootElevation = rootUsername != "root"
        var rootRequested = false
        var passwordSent = false
        var commandSent = false
        var elevationTranscript = ""

        // Match the desktop invoke_shell path: `su -` requires a real PTY
        // on the camera firmware to emit its prompt and accept the password.
        try await client.withPTY(.init(
            wantReply: true,
            term: "vt100",
            terminalCharacterWidth: 240,
            terminalRowHeight: 120,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: .init([.ECHO: 0])
        )) { inbound, outbound in
            try await outbound.write(ByteBuffer(string: "\n"))
            for try await output in inbound {
                let chunk: String
                switch output {
                case .stdout(let buffer), .stderr(let buffer):
                    chunk = String(buffer: buffer)
                }
                transcript.append(chunk)
                guard transcript.utf8.count <= maxResponseSize else {
                    throw Body3SSHError.privilegedCommandFailed
                }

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
                    throw Body3SSHError.rootAccessUnavailable
                }

                if !commandSent, Self.hasRootPrompt(privilegeTranscript) {
                    try await outbound.write(ByteBuffer(string: framedCommand))
                    commandSent = true
                }

                // Do not mistake the terminal echo of our `printf` command
                // for the actual numeric completion marker.
                if commandSent, Self.status(for: marker, in: transcript) != nil {
                    return
                }
            }
        }

        guard commandSent, let status = Self.status(for: marker, in: transcript), status == 0 else {
            if transcript.lowercased().contains("authentication failure") || transcript.lowercased().contains("incorrect password") {
                throw Body3SSHError.rootAccessUnavailable
            }
            throw Body3SSHError.privilegedCommandFailed
        }
        return Body3TerminalOutput.cleaned(transcript)
    }

    private static func hostKeyValidator(for value: String) -> SSHHostKeyValidator {
        guard !value.isEmpty,
              let key = try? NIOSSHPublicKey(openSSHPublicKey: value) else {
            // An empty trust set fails closed. The app's TOFU flow must run
            // before this transport is allowed to authenticate.
            return .trustedKeys([])
        }
        return .trustedKeys([key])
    }

    private static func connectClient(
        endpoint: Body3Endpoint,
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

    private static func hasRootPrompt(_ text: String) -> Bool {
        let cleaned = cleanedTerminalText(text)
        return cleaned.range(of: "(^|\\n)[^\\n]*#\\s*$", options: .regularExpression) != nil
    }

    private static func hasShellPrompt(_ text: String) -> Bool {
        let cleaned = cleanedTerminalText(text)
        return cleaned.range(of: "(^|\\n)[^\\n]*[$#]\\s*$", options: .regularExpression) != nil
    }

    private static func cleanedTerminalText(_ text: String) -> String {
        Body3TerminalOutput.cleaned(text)
    }

    private static func status(for marker: String, in text: String) -> Int? {
        let escapedMarker = NSRegularExpression.escapedPattern(for: marker)
        let cleaned = cleanedTerminalText(text)
        guard let range = cleaned.range(
            of: "(?m)^\(escapedMarker)\\|[0-9]+[ \\t]*$",
            options: .regularExpression
        ) else { return nil }
        let value = cleaned[range].split(separator: "|").last
        return value.flatMap { Int(String($0).trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    private static func safeRelativePath(_ remotePath: String) -> String {
        let components = remotePath.split(separator: "/").map { component in
            component.replacingOccurrences(of: "..", with: "_")
                .replacingOccurrences(of: ":", with: "_")
        }
        return components.joined(separator: "/")
    }

    private func remoteFileSize(_ path: String, client: SSHClient) async throws -> Int64 {
        let output = try await client.executeCommand(
            Body3Command.statMedia(path),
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
        try AxonLocalDownloadStore.downloadURLs(for: remotePath, model: "Body3")
    }
}

enum Body3TerminalOutput {
    nonisolated static func cleaned(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r", with: "")
    }
}

enum Body3MediaListing {
    nonisolated static func parse(_ output: String) throws -> [Body3MediaFile] {
        let lines = Body3TerminalOutput.cleaned(output).split(separator: "\n")
        if let failure = lines.first(where: { $0.hasPrefix("MEDIA_SCAN|ERROR|") }) {
            throw Body3SSHError.mediaListFailed(String(failure.dropFirst("MEDIA_SCAN|ERROR|".count)))
        }
        guard let end = lines.last(where: { $0.hasPrefix("MEDIA_SCAN|DONE|") }),
              let expected = Int(end.dropFirst("MEDIA_SCAN|DONE|".count)), expected >= 0, expected <= 250 else {
            throw Body3SSHError.mediaListFailed("未收到完整掃描完成標記，請重新整理或重新連線。")
        }
        var files: [Body3MediaFile] = []
        for line in lines where line.hasPrefix("FILE|") {
            let parts = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count == 4, let size = Int64(parts[1]), size >= 0,
                  let modified = TimeInterval(parts[2]), modified.isFinite, modified >= 0,
                  Body3Command.isMediaPath(String(parts[3])) else {
                throw Body3SSHError.mediaListFailed("設備回傳無效的 FILE 紀錄。")
            }
            files.append(Body3MediaFile(remotePath: String(parts[3]), size: size,
                modifiedAt: Date(timeIntervalSince1970: modified)))
        }
        guard files.count == expected else {
            throw Body3SSHError.mediaListFailed("清單不完整：收到 \(files.count) 筆，設備回報 \(expected) 筆。")
        }
        return files.sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
    }
}

enum Body3Command {
    private nonisolated static let knownAxExtdSHA256 = "CFE147CCB921C2F8FC14A258FDE4F88B453B95FCBBEBF29CCE8FA9A78EDF75FF"
    private nonisolated static let axExtdCertificateBranchOffset = 7_282_467

    private nonisolated static let managedLiveProcess = """
    EXTD_LOG=/tmp/axonview_body3_app_extd.log
    EXTD_COPY=/tmp/axonview_body3_app_extd
    EXTD_PID=/tmp/axonview_body3_app_extd.pid
    WATCHDOG_MARKER=/tmp/axonview_body3_app_watchdog.paused
    owned_extd_is_running() {
      [ -r "$EXTD_PID" ] || return 1
      P=$(cat "$EXTD_PID" 2>/dev/null)
      case "$P" in ''|*[!0-9]*) return 1 ;; esac
      kill -0 "$P" 2>/dev/null || return 1
      EXE=$(readlink "/proc/$P/exe" 2>/dev/null)
      if [ "$EXE" = /axon/bin/ax-extd ] || [ "$EXE" = "$EXTD_COPY" ]; then
        return 0
      fi
      # /tmp is /var/volatile/tmp on verified Body 3 firmware. Linux /proc
      # reports the physical executable path, not the path used by nohup.
      # Resolve only our two allowed executables; never use substring matching.
      for EXPECTED in /axon/bin/ax-extd "$EXTD_COPY"; do
        CANONICAL=$(readlink -f "$EXPECTED" 2>/dev/null) || continue
        [ -n "$CANONICAL" ] && [ "$EXE" = "$CANONICAL" ] && return 0
      done
      return 1
    }
    extd_is_running() {
      pidof ax-extd >/dev/null 2>&1 || owned_extd_is_running
    }
    """

    private nonisolated static let managedLiveQuality = """
    QUALITY_CONFIG=/tmp/axonview_body3_live_720p.toml
    QUALITY_OVERRIDE=/data/conf/lsd.toml
    QUALITY_BACKUP=/data/conf/.axonview_body3_lsd.original
    QUALITY_MARKER=/data/conf/.axonview_body3_lsd.managed
    QUALITY_SOURCE=/axon/conf/lsd.toml
    LSD_INIT=/etc/init.d/ax-lsd-init
    LSD_SOCKET=/tmp/axbus-lsd
    restart_live_encoder() {
      "$LSD_INIT" restart >/dev/null 2>&1 || return 1
      LSD_TRIES=0
      while [ "$LSD_TRIES" -lt 15 ]; do
        if pidof ax-lsd >/dev/null 2>&1 && [ -S "$LSD_SOCKET" ]; then return 0; fi
        sleep 1
        LSD_TRIES=$((LSD_TRIES + 1))
      done
      return 1
    }
    restore_live_quality() {
      [ -f "$QUALITY_MARKER" ] || return 0
      QUALITY_PHASE=$(cat "$QUALITY_MARKER" 2>/dev/null)
      QUALITY_TARGET=$(readlink "$QUALITY_OVERRIDE" 2>/dev/null)
      # A failed restart may occur after the original has already been moved
      # back. Retry readiness without deleting that restored original.
      if [ "$QUALITY_PHASE" = restoring ] &&
         [ ! -e "$QUALITY_BACKUP" ] && [ ! -L "$QUALITY_BACKUP" ] &&
         [ "$QUALITY_TARGET" != "$QUALITY_CONFIG" ]; then
        restart_live_encoder || return 1
        rm -f "$QUALITY_CONFIG" "$QUALITY_MARKER"
        echo 'BODY3_LIVE_QUALITY_RESTORED=1'
        return 0
      fi
      # Installation was interrupted before the original was moved aside.
      if [ "$QUALITY_PHASE" = preparing ] &&
         [ ! -e "$QUALITY_BACKUP" ] && [ ! -L "$QUALITY_BACKUP" ] &&
         [ "$QUALITY_TARGET" != "$QUALITY_CONFIG" ]; then
        rm -f "$QUALITY_CONFIG" "$QUALITY_MARKER"
        return 0
      fi
      if [ "$QUALITY_TARGET" != "$QUALITY_CONFIG" ] &&
         { [ -e "$QUALITY_OVERRIDE" ] || [ -L "$QUALITY_OVERRIDE" ]; }; then
        echo 'BODY3_QUALITY_RESTORE_CONFLICT=1'
        return 1
      fi
      printf '%s\n' restoring > "$QUALITY_MARKER" || return 1
      rm -f "$QUALITY_OVERRIDE" || return 1
      if [ -e "$QUALITY_BACKUP" ] || [ -L "$QUALITY_BACKUP" ]; then
        mv "$QUALITY_BACKUP" "$QUALITY_OVERRIDE" || return 1
      fi
      # Keep the journal until the restored encoder is confirmed ready.
      restart_live_encoder || return 1
      rm -f "$QUALITY_CONFIG" "$QUALITY_MARKER"
      echo 'BODY3_LIVE_QUALITY_RESTORED=1'
    }
    install_live_quality() {
      restore_live_quality || return 1
      [ -x "$LSD_INIT" ] || return 1
      [ ! -e "$QUALITY_BACKUP" ] && [ ! -L "$QUALITY_BACKUP" ] || return 1
      mkdir -p "${QUALITY_OVERRIDE%/*}" || return 1
      QUALITY_INPUT=$QUALITY_SOURCE
      if [ -e "$QUALITY_OVERRIDE" ] || [ -L "$QUALITY_OVERRIDE" ]; then
        QUALITY_INPUT=$QUALITY_OVERRIDE
      fi
      cp -L "$QUALITY_INPUT" "$QUALITY_CONFIG" || return 1
      sed -i \
        -e 's/^[[:space:]]*Resolution[[:space:]]*=.*/Resolution = "LowHD"/' \
        -e 's/^[[:space:]]*Bitrate[[:space:]]*=.*/Bitrate = 3000000/' \
        -e 's/^[[:space:]]*Framerate[[:space:]]*=.*/Framerate = 20/' \
        -e 's/^[[:space:]]*IdrInterval[[:space:]]*=.*/IdrInterval = 1/' \
        -e 's/^[[:space:]]*AvcProfile[[:space:]]*=.*/AvcProfile = "High"/' \
        -e 's/^[[:space:]]*AvcLevel[[:space:]]*=.*/AvcLevel = "3.1"/' \
        "$QUALITY_CONFIG" || return 1
      for REQUIRED in 'Resolution = "LowHD"' 'Bitrate = 3000000' 'Framerate = 20' \
                      'IdrInterval = 1' 'AvcProfile = "High"' 'AvcLevel = "3.1"'; do
        grep -q -F -x "$REQUIRED" "$QUALITY_CONFIG" || return 1
      done
      # Only the live encoder override is changed. Preserve the original
      # file/symlink itself; never edit /axon/conf or DVR recording settings.
      printf '%s\n' preparing > "$QUALITY_MARKER" || return 1
      if [ -e "$QUALITY_OVERRIDE" ] || [ -L "$QUALITY_OVERRIDE" ]; then
        mv "$QUALITY_OVERRIDE" "$QUALITY_BACKUP" || { rm -f "$QUALITY_MARKER"; return 1; }
      fi
      ln -s "$QUALITY_CONFIG" "$QUALITY_OVERRIDE" || return 1
      printf '%s\n' installed > "$QUALITY_MARKER" || return 1
      restart_live_encoder || return 1
      echo 'BODY3_LIVE_QUALITY=1280x720:3000000:20'
    }
    """

    nonisolated static let identity = """
    id
    HOSTNAME=$(hostname 2>/dev/null || true)
    printf 'HOSTNAME|%s\n' "$HOSTNAME"
    # Persistent serial files can contain a factory/template identity on Body 3.
    [ -n "$HOSTNAME" ] && printf 'SERIAL|%s\n' "$HOSTNAME"
    if [ -x /axon/bin/axctl ] || [ -x /axon/bin/axctl-v2 ]; then
      echo AXON_DEVICE
    else
      case "$HOSTNAME" in X*) echo AXON_DEVICE ;; *) echo NOT_AXON_DEVICE ;; esac
    fi
    """

    nonisolated static func startLiveView(targetAddress: String, port: UInt16) -> String {
        """
        (
        set +e
        AXCTL=/axon/bin/axctl
        [ -x "$AXCTL" ] || AXCTL=/axon/bin/axctl-v2
        [ -x "$AXCTL" ] || { echo 'LIVEVIEW_FAILED|AXCTL_MISSING'; exit 0; }

        \(stopLiveView)
        \(managedLiveProcess)
        \(managedLiveQuality)

        # The optional AP watchdog races ax-extd's WIFIMODE_AP state.
        # Match the desktop tool; restore it when disconnecting the camera.
        if [ -x /etc/init.d/body3-wifi-always-on ] &&
           /etc/init.d/body3-wifi-always-on status >/dev/null 2>&1; then
          /etc/init.d/body3-wifi-always-on stop >/dev/null 2>&1 || {
            echo 'LIVEVIEW_FAILED|WATCHDOG_PAUSE_FAILED'; exit 0;
          }
          touch "$WATCHDOG_MARKER"
          echo 'BODY3_WIFI_WATCHDOG_PAUSED=1'
        fi

        install_live_quality || { echo 'LIVEVIEW_FAILED|QUALITY_720P_FAILED'; exit 0; }

        if ! extd_is_running; then
          if [ -x /axon/bin/ax-extd ]; then
            nohup /axon/bin/ax-extd >"$EXTD_LOG" 2>&1 </dev/null &
            echo "$!" > "$EXTD_PID"
            # A transient pidof success is not readiness: this binary starts
            # then exits when its device-certificate initialization fails.
            sleep 3

            # Affected Body 3 firmware exits with a device-certificate error.
            # Match the desktop tool: verify the exact binary hash, patch only
            # a temporary copy, and never modify /axon/bin/ax-extd.
            if ! extd_is_running && grep -q -E 'GetCertsError|PERSISTENT_ITEM_DEVICE_CERT|get device cert' "$EXTD_LOG" 2>/dev/null; then
              HASH=$(sha256sum /axon/bin/ax-extd 2>/dev/null | awk '{print toupper($1)}')
              if [ "$HASH" != "\(knownAxExtdSHA256)" ]; then
                echo "LIVEVIEW_FAILED|AX_EXTD_HASH_MISMATCH_$HASH"
                exit 0
              fi
              cp /axon/bin/ax-extd "$EXTD_COPY" || { echo 'LIVEVIEW_FAILED|AX_EXTD_COPY_FAILED'; exit 0; }
              BEFORE=$(dd if="$EXTD_COPY" bs=1 skip=\(axExtdCertificateBranchOffset - 3) count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
              if [ "$BEFORE" != "1e00000a" ]; then
                echo "LIVEVIEW_FAILED|AX_EXTD_PATCH_SOURCE_$BEFORE"
                rm -f "$EXTD_COPY"
                exit 0
              fi
              printf '\\352' | dd of="$EXTD_COPY" bs=1 seek=\(axExtdCertificateBranchOffset) conv=notrunc 2>/dev/null
              AFTER=$(dd if="$EXTD_COPY" bs=1 skip=\(axExtdCertificateBranchOffset - 3) count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
              if [ "$AFTER" != "1e0000ea" ]; then
                echo "LIVEVIEW_FAILED|AX_EXTD_PATCH_VERIFY_$AFTER"
                rm -f "$EXTD_COPY"
                exit 0
              fi
              chmod 700 "$EXTD_COPY"
              nohup "$EXTD_COPY" >"$EXTD_LOG" 2>&1 </dev/null &
              echo "$!" > "$EXTD_PID"
              sleep 3
              echo 'BODY3_AX_EXTD_TEMPORARY_COPY=1'
            fi
          fi
        fi
        if ! extd_is_running; then
          echo 'LIVEVIEW_FAILED|AX_EXTD_NOT_RUNNING'
          tail -n 40 "$EXTD_LOG" 2>/dev/null
          exit 0
        fi
        WIFI_STATE=$("$AXCTL" ext -get-wifi-state 2>&1)
        if ! printf '%s' "$WIFI_STATE" | grep -q 'WIFISTATE_ENABLED'; then
          "$AXCTL" ext -wifi-mode ap 2>&1
          ATTEMPT=0
          while [ "$ATTEMPT" -lt 12 ]; do
            WIFI_STATE=$("$AXCTL" ext -get-wifi-state 2>&1)
            printf '%s' "$WIFI_STATE" | grep -q 'WIFISTATE_ENABLED' && break
            ATTEMPT=$((ATTEMPT + 1))
            sleep 1
          done
          if ! printf '%s' "$WIFI_STATE" | grep -q 'WIFISTATE_ENABLED'; then
            echo 'LIVEVIEW_FAILED|WIFI_NOT_READY'; exit 0
          fi
        fi
        OUTPUT=$("$AXCTL" ext -start-liveview "\(targetAddress):\(port)" 2>&1)
        STATUS=$?
        printf '%s\\n' "$OUTPUT"
        if printf '%s' "$OUTPUT" | grep -q 'STATUS_WIFI_NOT_ON'; then
          echo 'BODY3_LIVEVIEW_RETRY_WIFI_AP=1'
          "$AXCTL" ext -wifi-mode ap 2>&1
          sleep 2
          OUTPUT=$("$AXCTL" ext -start-liveview "\(targetAddress):\(port)" 2>&1)
          STATUS=$?
          printf '%s\\n' "$OUTPUT"
        fi
        [ "$STATUS" -eq 0 ] || { echo 'LIVEVIEW_FAILED|START_COMMAND_FAILED'; exit 0; }
        case "$OUTPUT" in
          *STATUS_WIFI_NOT_ON*) echo 'LIVEVIEW_FAILED|WIFI_NOT_READY'; exit 0 ;;
        esac
        printf 'LIVEVIEW_OK\\n'
        )
        """
    }

    nonisolated static func liveViewFailure(in output: String) -> String? {
        guard let marker = Body3TerminalOutput.cleaned(output).split(separator: "\n").first(where: { $0.hasPrefix("LIVEVIEW_FAILED|") }) else {
            return nil
        }
        switch marker.dropFirst("LIVEVIEW_FAILED|".count) {
        case "AXCTL_MISSING":
            return "找不到設備控制程式"
        case "AX_EXTD_NOT_RUNNING":
            return "設備直播服務 ax-extd 未啟動"
        case "WIFI_NOT_READY":
            return "設備 Wi-Fi 尚未就緒"
        case "START_COMMAND_FAILED":
            return "設備拒絕啟動直播指令"
        case "WATCHDOG_PAUSE_FAILED":
            return "無法暫停設備的 Wi-Fi 保持服務"
        case "QUALITY_720P_FAILED":
            return "無法套用或還原 720p 直播編碼設定，請保留設備 log 供檢查"
        default:
            return "設備端直播服務回報錯誤：\(marker.dropFirst("LIVEVIEW_FAILED|".count))"
        }
    }

    nonisolated static let stopLiveView = """
    (
    \(managedLiveQuality)
    AXCTL=/axon/bin/axctl
    [ -x "$AXCTL" ] || AXCTL=/axon/bin/axctl-v2
    if [ -x "$AXCTL" ]; then
      "$AXCTL" ext -stop-liveview >/dev/null 2>&1 || true
    fi
    restore_live_quality || echo 'BODY3_LIVE_STOP_FAILED|QUALITY_RESTORE'
    # ax-extd/AP and the paused watchdog are connection-scoped. Keeping them
    # here prevents a preview dismissal from taking media downloads offline.
    true
    )
    """

    nonisolated static let releaseLiveResources = """
    \(stopLiveView)
    (
    \(managedLiveProcess)
    # Never match arbitrary /proc command substrings: that can kill the shell
    # running this cleanup. Only stop a saved PID with the exact executable.
    if owned_extd_is_running; then
      kill "$P" 2>/dev/null || true
      ATTEMPT=0
      while owned_extd_is_running && [ "$ATTEMPT" -lt 3 ]; do
        sleep 1
        ATTEMPT=$((ATTEMPT + 1))
      done
      if owned_extd_is_running; then kill -KILL "$P" 2>/dev/null || true; fi
    fi
    if [ -f "$WATCHDOG_MARKER" ]; then
      /etc/init.d/body3-wifi-always-on start >/dev/null 2>&1 && rm -f "$WATCHDOG_MARKER"
    fi
    rm -f "$EXTD_COPY" "$EXTD_PID"
    # Preserve the bounded failure log for diagnostics until the next start.
    true
    )
    """

    nonisolated static let liveViewDiagnostic = """
    set +e
    echo "BODY3_DIAG_WIFI=$(/axon/bin/axctl ext -get-wifi-state 2>&1)"
    echo "BODY3_DIAG_EXTD=$(pidof ax-extd 2>/dev/null)"
    \(managedLiveProcess)
    if owned_extd_is_running; then echo "BODY3_DIAG_APP_EXTD=$P"; else echo 'BODY3_DIAG_APP_EXTD=STOPPED'; fi
    echo "BODY3_DIAG_LSD=$(pidof ax-lsd 2>/dev/null)"
    echo "BODY3_DIAG_DVR=$(pidof ax-dvrd 2>/dev/null)"
    echo "BODY3_DIAG_ADDR=$(ip -4 addr 2>/dev/null | tr '\\n' ' ')"
    echo "BODY3_DIAG_ROUTE=$(ip route 2>/dev/null | tr '\\n' ' ')"
    tail -n 30 /tmp/axonview_body3_app_extd.log 2>/dev/null || true
    """

    nonisolated static let readConfiguration = """
    AXCTL=/axon/bin/axctl-v2
    [ -x "$AXCTL" ] || AXCTL=/axon/bin/axctl
    "$AXCTL" cfg -get-config 2>&1
    """

    nonisolated static let readStorage = """
    df -B1 /data 2>/dev/null | awk 'NR==2 {print "STORAGE|" $2 "|" $3 "|" $4; exit}'
    """

    nonisolated static let listMedia = """
    (
    set +e
    OUT=/tmp/axonview_body3_media_$$.txt
    trap 'rm -f "$OUT" "$OUT.clean" "$OUT.rows"' EXIT HUP INT TERM
    : > "$OUT" || { echo 'MEDIA_SCAN|ERROR|TMP_NOT_WRITABLE'; exit 0; }
    [ -r /data/evidences ] || { echo 'MEDIA_SCAN|ERROR|EVIDENCES_NOT_READABLE'; exit 0; }
    echo 'MEDIA_SCAN|START'
    for d in /data/evidences /media /mnt /sdcard; do
      [ -d "$d" ] || continue
      printf 'MEDIA_SCAN|ROOT|%s\\n' "$d"
      # Shell filtering works on older BusyBox find without -iname support.
      # Filter sidecars BEFORE limiting results; atom/thumbnail files must not
      # consume the recording budget.
      find "$d" -type f 2>/dev/null | while IFS= read -r f; do
        case "$f" in
          */thumbnail.*|*/moov.moov|*/cleared_evidences_*/*) continue ;;
        esac
        case "$f" in
          *.[mM][pP]4|*.[mM][oO][vV]|*.[mM]4[vV]|*.[aA][vV][iI]|*.[mM][kK][vV]|*.[tT][sS]|*.[hH]264|*.264) printf '%s\\n' "$f" ;;
        esac
      done | head -n 1000 >> "$OUT"
    done
    sort -u "$OUT" > "$OUT.clean"
    : > "$OUT.rows"
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      META=$(stat -c '%s|%Y' "$f" 2>/dev/null) || { echo 'MEDIA_SCAN|ERROR|STAT_FAILED'; exit 0; }
      printf 'FILE|%s|%s\\n' "$META" "$f" >> "$OUT.rows"
    done < "$OUT.clean"
    sort -t '|' -k3,3nr "$OUT.rows" | head -n 250 > "$OUT.clean"
    cat "$OUT.clean"
    COUNT=$(wc -l < "$OUT.clean" | tr -d ' ')
    printf 'MEDIA_SCAN|DONE|%s\\n' "$COUNT"
    )
    """

    nonisolated static func apply(_ configuration: Body3Configuration) -> String {
        let candidates = configuration.quality.resolutionCandidates.joined(separator: " ")
        let audio = configuration.preRollAudioEnabled ? "true" : "false"
        let sleep = configuration.sleepMode ? "true" : "false"
        return """
        set +e
        AXCTL=/axon/bin/axctl-v2
        [ -x "$AXCTL" ] || AXCTL=/axon/bin/axctl
        RC=0
        RESOLUTION_APPLIED=false
        for RES in \(candidates) ; do
          "$AXCTL" cfg -resolution "$RES" 2>&1
          if [ $? -eq 0 ]; then RESOLUTION_APPLIED=true; break; fi
        done
        [ "$RESOLUTION_APPLIED" = true ] || RC=1
        "$AXCTL" cfg -preroll-audio \(audio) 2>&1 || RC=1
        "$AXCTL" cfg -pre-roll-buffer \(configuration.preRollSeconds) 2>&1 || RC=1
        "$AXCTL" cfg -auto-upload \(configuration.autoUpload.rawValue) 2>&1 || RC=1
        "$AXCTL" cfg -aspect-ratio \(configuration.aspectRatio.rawValue) 2>&1 || RC=1
        "$AXCTL" cfg -sleep-mode \(sleep) 2>&1 || RC=1
        sleep 1
        "$AXCTL" cfg -get-config 2>&1 || RC=1
        [ "$RC" -eq 0 ]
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
        """
        (
        if [ -r \(shellQuote(path)) ]; then
          printf 'PREVIEW_DATA|'
          dd if=\(shellQuote(path)) bs=1024 count=1024 2>/dev/null | base64 | tr -d '\\n'
          printf '\\nPREVIEW_OK\\n'
        else
          printf 'PREVIEW_MISSING\\n'
        fi
        )
        """
    }

    nonisolated static func isEvidencePath(_ path: String) -> Bool {
        path.hasPrefix("/data/evidences/") && isSafePath(path)
    }

    nonisolated static func isMediaPath(_ path: String) -> Bool {
        let roots = ["/data/evidences/", "/media/", "/mnt/", "/sdcard/"]
        return roots.contains(where: { path.hasPrefix($0) }) && isSafePath(path)
    }

    private nonisolated static func isSafePath(_ path: String) -> Bool {
        !path.contains("\0") &&
            !path.contains("..") &&
            !path.contains("|") &&
            !path.contains("\n") &&
            !path.contains("\r")
    }

    nonisolated static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

enum Body3ConfigurationDecoder {
    nonisolated static func decode(_ output: String) -> Body3Configuration {
        let object = firstJSONObject(in: output)
        let quality = Body3VideoQuality.fromDevice(value(for: ["videoQuality"], in: object) as? String) ?? .qhd
        let preRoll = parsePreRoll(value(for: ["preEventBuffer"], in: object))
        let audioValue = value(for: ["preEventBufferAudio", "prebufferAudio"], in: object)
        let audioObject = audioValue as? [String: Any]
        let audio = (audioValue as? Bool) ?? (audioObject?["enabled"] as? Bool) ?? false
        let autoUpload = Body3AutoUpload.fromDevice(value(for: ["autoUpload", "auto_upload"], in: object) as? String) ?? .off
        let aspectRatio = Body3AspectRatio.fromDevice(value(for: ["aspectRatio", "aspect_ratio"], in: object) as? String) ?? .sixteenNine
        let sleep = parseBool(value(for: ["sleepMode", "sleep_mode"], in: object))
        return Body3Configuration(
            quality: quality,
            preRollSeconds: preRoll,
            preRollAudioEnabled: audio,
            autoUpload: autoUpload,
            aspectRatio: aspectRatio,
            sleepMode: sleep
        )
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
        Body3TerminalOutput.cleaned(output).split(separator: "\n")
            .first { $0.hasPrefix("HOSTNAME|") }
            .map { String($0.dropFirst("HOSTNAME|".count)).trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    nonisolated static func serialNumber(from output: String) -> String? {
        // Body 3 licenses use hostname, never the persistent/template serial.
        hostname(from: output)
    }

    private nonisolated static func parsePreRoll(_ value: Any?) -> Int {
        if let number = value as? Int, Body3Configuration.allowedPreRolls.contains(number) { return number }
        let text = String(describing: value ?? "").uppercased()
        if text.contains("OFF") { return 0 }
        let digits = text.split { !$0.isNumber }.first { !$0.isEmpty }.flatMap { Int($0) }
        return digits.flatMap { Body3Configuration.allowedPreRolls.contains($0) ? $0 : nil } ?? 120
    }

    private nonisolated static func parseBool(_ value: Any?) -> Bool {
        if let value = value as? Bool { return value }
        let text = String(describing: value ?? "").lowercased()
        return text == "true" || text == "1" || text == "on" || text.contains("enabled")
    }

    private nonisolated static func firstJSONObject(in text: String) -> [String: Any] {
        guard let start = text.firstIndex(of: "{") else { return [:] }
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
                    return (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
                }
            }
            index = text.index(after: index)
        }
        return [:]
    }

    private nonisolated static func value(for keys: Set<String>, in object: Any) -> Any? {
        let normalizedKeys = Set(keys.map { $0.lowercased() })
        if let dictionary = object as? [String: Any] {
            for (key, nestedValue) in dictionary {
                if normalizedKeys.contains(key.lowercased()) { return nestedValue }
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

@MainActor
final class Body3Manager: ObservableObject {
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
    @Published private(set) var snapshot: Body3DeviceSnapshot?
    @Published private(set) var media: [Body3MediaFile] = []
    @Published private(set) var hasLoadedMedia = false
    @Published private(set) var lastTransfer: Body3TransferResult?
    @Published private(set) var thumbnailPreview: H264ThumbnailPreview?
    @Published private(set) var inlineThumbnailPreviews: [String: H264ThumbnailPreview] = [:]
    @Published private(set) var transferProgress: AxonTransferProgress?
    @Published private(set) var localDownloads: [AxonLocalDownload] = []

    private let transport = Body3SSHTransport()
    private var disconnectTask: Task<Void, Never>?
    private var liveStopTask: Task<Void, Never>?
    private var transferTask: Task<Void, Never>?
    private var transferWatchdogTask: Task<Void, Never>?
    private var lastTransferActivityAt = Date()
    private var operationTask: Task<Void, Never>?
    private var operationTimeoutTask: Task<Void, Never>?
    private var activeOperationID: UUID?
    private var inlineThumbnailTask: Task<Void, Never>?
    @Published private var inlineThumbnailQueue = AxonThumbnailQueue<Body3MediaFile>(capacity: 24)
    // True from live startup until the camera-side cleanup has finished.
    @Published private var isLiveSessionActive = false
    private var inlineThumbnailUnavailableFiles: Set<String> = []
    private var inlineThumbnailOrder: [String] = []
    private var inlineThumbnailGeneration = UUID()
    private var transferBackgroundTaskIdentifier: UIBackgroundTaskIdentifier = .invalid
    private var resumableTransferFile: Body3MediaFile?
    // Fetch only the small device thumbnail, one SSH session at a time.
    private let maximumInlineThumbnailCount = 24
    private let maximumVisibleMediaCount = 120
    // Visible rows may request the device's small thumbnail.h264 companion.
    // The single-item queue and cache limit below prevent concurrent SSH and
    // native decoder work across the complete media list.
    private let automaticInlineThumbnailsEnabled = true

    private(set) var connectedSerialNumber: String?
    private var interruptedSerialNumber: String?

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
        await liveStopTask?.value
        while let disconnectTask {
            // Clear before awaiting so a disconnect issued during this await
            // remains visible and is handled by the next loop iteration.
            self.disconnectTask = nil
            await disconnectTask.value
        }
        invalidateOperationTasks()
        resetInlineThumbnails()
        isLiveSessionActive = false
        state = .connecting
        do {
            let hostname = try await transport.connect(
                endpoint: Body3Endpoint(host: host, port: port, trustedHostKey: trustedHostKey),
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
        await liveStopTask?.value
        while let disconnectTask {
            self.disconnectTask = nil
            await disconnectTask.value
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
        let pendingLiveStop = liveStopTask
        let task = Task {
            await previousDisconnect?.value
            await pendingLiveStop?.value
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
        await liveStopTask?.value
        while let disconnectTask {
            self.disconnectTask = nil
            await disconnectTask.value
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
        perform("正在讀取 Body 3 資料") { operationID in
            let snapshot = try await self.transport.refreshSnapshot()
            guard self.isCurrentOperation(operationID) else { return }
            self.snapshot = snapshot
        }
    }

    func apply(configuration: Body3Configuration) {
        perform("正在套用 Body 3 設定") { operationID in
            let snapshot = try await self.transport.apply(configuration: configuration)
            guard self.isCurrentOperation(operationID) else { return }
            self.snapshot = snapshot
        }
    }

    func loadMedia() {
        // A visible media row starts a thumbnail SSH read. Cancel those reads
        // before replacing the list so a refresh cannot overlap an old
        // thumbnail channel with the next privileged `find` command.
        resetInlineThumbnails()
        perform("正在讀取 Body 3 媒體", timeoutNanoseconds: 25_000_000_000) { operationID in
            let media = try await self.transport.listMedia()
            guard self.isCurrentOperation(operationID) else { return }
            self.resetInlineThumbnails()
            self.media = media
            self.hasLoadedMedia = true
        }
    }

    func download(_ file: Body3MediaFile) {
        guard canRunCommand else { return }
        let pendingLiveStop = liveStopTask
        let pendingThumbnail = cancelInlineThumbnailWork()
        invalidateOperationTasks()
        let operationID = UUID()
        activeOperationID = operationID
        // Clear the previous completion event so downloading the same remote
        // path again still produces a new verified-result notification.
        lastTransfer = nil
        transferProgress = nil
        state = .working("正在結束預覽讀取並準備下載")
        resumableTransferFile = file
        beginTransferBackgroundTask()
        lastTransferActivityAt = Date()
        startTransferWatchdog(operationID: operationID)
        transferTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                await pendingLiveStop?.value
                await pendingThumbnail?.value
                try Task.checkCancellation()
                guard self.isCurrentOperation(operationID) else { return }
                self.lastTransferActivityAt = Date()
                let result = try await self.transport.download(file, stage: { stage in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentOperation(operationID) else { return }
                        self.state = .working(stage)
                    }
                }) { progress in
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
                self.transferWatchdogTask?.cancel()
                self.transferWatchdogTask = nil
                self.transferTask = nil
                self.activeOperationID = nil
                self.resumableTransferFile = nil
                self.endTransferBackgroundTask()
            } catch is CancellationError {
                guard self.isCurrentOperation(operationID) else { return }
                self.state = .connected
                self.transferWatchdogTask?.cancel()
                self.transferWatchdogTask = nil
                self.transferTask = nil
                self.activeOperationID = nil
                self.endTransferBackgroundTask()
            } catch {
                guard self.isCurrentOperation(operationID) else { return }
                self.state = .failed(error.localizedDescription)
                self.transferWatchdogTask?.cancel()
                self.transferWatchdogTask = nil
                self.transferTask = nil
                self.activeOperationID = nil
                self.endTransferBackgroundTask()
            }
        }
    }

    private func startTransferWatchdog(operationID: UUID) {
        transferWatchdogTask?.cancel()
        transferWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) }
                catch { return }
                guard let self, self.isCurrentOperation(operationID) else { return }
                // Hashing/committing a fully received video is local work.
                if let progress = self.transferProgress, progress.fractionCompleted >= 1 { return }
                guard Date().timeIntervalSince(self.lastTransferActivityAt) >= 30 else { continue }
                let stage = self.state.title
                self.transferTask?.cancel()
                self.transferTask = nil
                self.activeOperationID = nil
                self.transferWatchdogTask = nil
                self.endTransferBackgroundTask()
                self.state = .failed("下載連續 30 秒沒有收到資料（\(stage)）。已保留下載進度，請確認攝影機 Wi-Fi 後重新連接，再繼續下載。")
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
        EvidenceScreenAwake.hold("body3-download")
        transferBackgroundTaskIdentifier = UIApplication.shared.beginBackgroundTask(withName: "Axon Body 3 download") { [weak self] in
            // iOS terminates the App if the task is still open when this
            // main-thread handler returns, so do not hop to a new Task.
            MainActor.assumeIsolated { self?.endTransferBackgroundTask() }
        }
    }

    private func endTransferBackgroundTask() {
        guard transferBackgroundTaskIdentifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(transferBackgroundTaskIdentifier)
        transferBackgroundTaskIdentifier = .invalid
        EvidenceScreenAwake.release("body3-download")
    }

    func reloadLocalDownloads() {
        localDownloads = AxonLocalDownloadStore.downloads(for: "Body3")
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

    func makePreviewURL(for file: Body3MediaFile, proxy: AxonLoopbackMediaProxy) async throws -> URL {
        try await transport.makePreviewURL(for: file, proxy: proxy)
    }

    var userVisibleMedia: [Body3MediaFile] {
        Array(media.lazy.filter(\.isUserVisibleVideo).prefix(maximumVisibleMediaCount))
    }

    var hasMoreUserVisibleMedia: Bool {
        media.lazy.filter(\.isUserVisibleVideo).dropFirst(maximumVisibleMediaCount).first != nil
    }

    func inlineThumbnail(for file: Body3MediaFile) -> H264ThumbnailPreview? {
        guard shouldLoadInlineThumbnail(for: file) else { return nil }
        return inlineThumbnailPreviews[file.id]
    }

    func requestInlineThumbnail(for file: Body3MediaFile) {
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

    func isInlineThumbnailPending(for file: Body3MediaFile) -> Bool {
        inlineThumbnailQueue.isPending(file.id)
    }

    func shouldLoadInlineThumbnail(for file: Body3MediaFile) -> Bool {
        automaticInlineThumbnailsEnabled && file.isUserVisibleVideo
    }

    func delete(_ file: Body3MediaFile) {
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

    func preview(_ file: Body3MediaFile) {
        perform("正在讀取低流量預覽") { operationID in
            let preview = try await self.transport.thumbnail(for: file)
            guard self.isCurrentOperation(operationID) else { return }
            self.thumbnailPreview = preview
        }
    }

    func dismissThumbnailPreview() {
        thumbnailPreview = nil
    }

    func startLiveView(targetAddress: String, port: UInt16) async throws {
        await liveStopTask?.value
        guard canRunCommand else { throw Body3SSHError.notConnected }
        let pendingThumbnail = cancelInlineThumbnailWork()
        invalidateOperationTasks()
        let operationID = UUID()
        activeOperationID = operationID
        isLiveSessionActive = true
        state = .working("正在啟動即時畫面")
        do {
            await pendingThumbnail?.value
            try Task.checkCancellation()
            try await transport.startLiveView(targetAddress: targetAddress, port: port)
            guard isCurrentOperation(operationID) else {
                await transport.stopLiveView()
                throw CancellationError()
            }
            activeOperationID = nil
            state = .connected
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
        guard liveStopTask == nil else { return }
        liveStopTask = Task { [weak self, transport] in
            await transport.stopLiveView()
            self?.liveStopTask = nil
            self?.isLiveSessionActive = false
        }
        if case .working = state { state = .connected }
    }

    func liveViewDiagnostic() async -> String? {
        await transport.liveViewDiagnostic()
    }

    func waitForLiveStop() async {
        await liveStopTask?.value
    }

    private func perform(
        _ title: String,
        timeoutNanoseconds: UInt64? = nil,
        operation: @escaping @MainActor (UUID) async throws -> Void
    ) {
        guard canRunCommand else { return }
        invalidateOperationTasks()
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
                self.state = .failed(Body3SSHError.mediaListTimedOut.errorDescription ?? "讀取 Body 3 影片清單逾時。")
            }
        }
        operationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                await self.liveStopTask?.value
                try Task.checkCancellation()
                try await operation(operationID)
                guard !Task.isCancelled, self.isCurrentOperation(operationID) else { return }
                self.operationTimeoutTask?.cancel()
                self.operationTimeoutTask = nil
                self.operationTask = nil
                self.activeOperationID = nil
                state = .connected
            } catch is CancellationError {
                guard self.isCurrentOperation(operationID) else { return }
                self.operationTimeoutTask?.cancel()
                self.operationTimeoutTask = nil
                self.operationTask = nil
                self.activeOperationID = nil
                state = .connected
            } catch {
                guard self.isCurrentOperation(operationID) else { return }
                self.operationTimeoutTask?.cancel()
                self.operationTimeoutTask = nil
                self.operationTask = nil
                self.activeOperationID = nil
                state = .failed(error.localizedDescription)
            }
        }
    }

    private func invalidateOperationTasks() {
        activeOperationID = nil
        transferWatchdogTask?.cancel()
        transferWatchdogTask = nil
        transferTask?.cancel()
        transferTask = nil
        endTransferBackgroundTask()
        operationTask?.cancel()
        operationTask = nil
        operationTimeoutTask?.cancel()
        operationTimeoutTask = nil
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
                // Disconnecting or starting a fresh media list invalidates the
                // queue. The next visible row can request a thumbnail again.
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
