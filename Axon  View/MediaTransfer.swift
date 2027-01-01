import Citadel
import AVFoundation
import CryptoKit
import Foundation
import UIKit

enum AxonResumableDownload {
    nonisolated static func partialFileName(for remotePath: String) -> String {
        let digest = SHA256.hash(data: Data(remotePath.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return String(digest.prefix(32)) + ".part"
    }

    nonisolated static func streamCommand(quotedRemotePath: String, offset: Int64) -> String {
        guard offset > 0 else { return "cat -- \(quotedRemotePath)" }
        return "if tail -c +1 -- /dev/null >/dev/null 2>&1; then tail -c +\(offset + 1) -- \(quotedRemotePath); else dd if=\(quotedRemotePath) bs=1 skip=\(offset) 2>/dev/null; fi"
    }
}

/// Keeps the iPhone awake while at least one download or live view needs it.
/// Each owner releases only its own request, so a finished download cannot let
/// the screen lock during a live view (or the other way around).
@MainActor
enum EvidenceScreenAwake {
    private(set) static var owners: Set<String> = []

    static func hold(_ owner: String) {
        owners.insert(owner)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    static func release(_ owner: String) {
        guard owners.remove(owner) != nil else { return }
        UIApplication.shared.isIdleTimerDisabled = !owners.isEmpty
    }
}

/// Pending thumbnail reads for visible media rows. One item runs at a time.
/// When scrolling outruns the camera, the oldest waiting row is dropped; that
/// row asks again when it next appears.
nonisolated struct AxonThumbnailQueue<File: Identifiable> where File.ID == String {
    let capacity: Int
    private(set) var waiting: [File] = []
    private(set) var inFlightID: String?

    init(capacity: Int) { self.capacity = max(1, capacity) }

    func isPending(_ id: String) -> Bool {
        inFlightID == id || waiting.contains { $0.id == id }
    }

    mutating func enqueue(_ file: File) {
        guard !isPending(file.id) else { return }
        if waiting.count >= capacity { waiting.removeFirst() }
        waiting.append(file)
    }

    mutating func startNext() -> File? {
        guard inFlightID == nil, !waiting.isEmpty else { return nil }
        let file = waiting.removeFirst()
        inFlightID = file.id
        return file
    }

    mutating func finishInFlight() { inFlightID = nil }

    mutating func removeAll() {
        waiting.removeAll()
        inFlightID = nil
    }
}

struct AxonRemoteDeletionTarget: Equatable, Sendable {
    let path: String
    let removesDirectory: Bool
}

enum AxonRemoteMediaDeletion {
    private nonisolated static let allowedRoots = [
        "/data/evidences", "/media", "/mnt", "/sdcard"
    ]

    nonisolated static func target(for remotePath: String) -> AxonRemoteDeletionTarget? {
        guard isSafe(remotePath),
              let root = allowedRoots.first(where: { remotePath.hasPrefix($0 + "/") }) else {
            return nil
        }

        let fileURL = URL(fileURLWithPath: remotePath).standardizedFileURL
        let parent = fileURL.deletingLastPathComponent().path
        if fileURL.pathExtension.lowercased() == "mp4", parent != root {
            return AxonRemoteDeletionTarget(path: parent, removesDirectory: true)
        }
        return AxonRemoteDeletionTarget(path: remotePath, removesDirectory: false)
    }

    nonisolated static func command(for remotePath: String) -> String? {
        guard let target = target(for: remotePath) else { return nil }
        let quoted = shellQuote(target.path)
        let remove = target.removesDirectory ? "rm -rf -- \(quoted)" : "rm -f -- \(quoted)"
        return "\(remove); sync; [ ! -e \(quoted) ] && echo DELETE_OK"
    }

    private nonisolated static func isSafe(_ path: String) -> Bool {
        !path.contains("\0") &&
            !path.contains("..") &&
            !path.contains("|") &&
            !path.contains("\n") &&
            !path.contains("\r")
    }

    private nonisolated static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

enum AxonVideoThumbnailGenerator {
    /// Generates a small first-frame image off the main actor. The URL may be
    /// a completed local download or the app's localhost HTTP Range proxy.
    /// Remote SSH data therefore remains bounded by AVAsset's range requests.
    static func firstFrame(for url: URL, maximumSize: CGSize = CGSize(width: 180, height: 102)) async -> UIImage? {
        try? await firstFrameThrowing(for: url, maximumSize: maximumSize)
    }

    static func firstFrameThrowing(
        for url: URL,
        maximumSize: CGSize = CGSize(width: 180, height: 102)
    ) async throws -> UIImage {
        try await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = maximumSize
            let duration = asset.duration
            let seconds = duration.isNumeric && duration.seconds > 0.1 ? 0.1 : 0
            let image = try generator.copyCGImage(
                at: CMTime(seconds: seconds, preferredTimescale: 600),
                actualTime: nil
            )
            return UIImage(cgImage: image)
        }.value
    }
}

struct AxonTransferProgress: Equatable, Sendable {
    let bytesTransferred: Int64
    let totalBytes: Int64
    let startedAt: Date
    let updatedAt: Date

    var fractionCompleted: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(bytesTransferred) / Double(totalBytes)))
    }

    var bytesPerSecond: Double {
        let elapsed = max(0.001, updatedAt.timeIntervalSince(startedAt))
        return Double(bytesTransferred) / elapsed
    }
}

/// A fast transfer delivers hundreds of chunks per second. Reporting each one
/// would redraw the whole media page every time. Used by one transfer loop.
nonisolated struct AxonProgressThrottle {
    private let interval: TimeInterval
    private var lastReport = Date.distantPast

    init(interval: TimeInterval = 0.2) { self.interval = interval }

    mutating func shouldReport(_ progress: AxonTransferProgress) -> Bool {
        guard progress.bytesTransferred >= progress.totalBytes
                || progress.updatedAt.timeIntervalSince(lastReport) >= interval else { return false }
        lastReport = progress.updatedAt
        return true
    }
}

nonisolated enum AxonFileDigest {
    /// FileHandle returns autoreleased buffers. Without a pool per block the
    /// complete recording stays in memory until hashing ends, and iOS
    /// terminates the App on large files.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var hasMore = true
        while hasMore {
            try Task.checkCancellation()
            hasMore = try autoreleasepool {
                guard let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty else { return false }
                hasher.update(data: data)
                return true
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct AxonLocalDownload: Identifiable, Hashable {
    let localURL: URL
    let size: Int64
    let modifiedAt: Date?

    var id: String { localURL.path }
    var name: String { localURL.lastPathComponent }
}

enum AxonLocalDownloadStore {
    private static let supportedExtensions: Set<String> = [
        "mp4", "mov", "m4v", "avi", "mkv", "ts", "h264", "264"
    ]

    static func downloads(for model: String) -> [AxonLocalDownload] {
        let root = rootDirectory(for: model)
        // Keep a stable Documents location for Files app / iTunes file sharing.
        // Creating it before the first transfer also prevents a completed
        // download from being the first time this location becomes visible.
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        migrateLegacyDownloads(to: root)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var downloads: [AxonLocalDownload] = []
        for case let url as URL in enumerator {
            guard supportedExtensions.contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: [
                    .isRegularFileKey,
                    .fileSizeKey,
                    .contentModificationDateKey
                  ]),
                  values.isRegularFile == true else {
                continue
            }
            downloads.append(
                AxonLocalDownload(
                    localURL: url,
                    size: Int64(values.fileSize ?? 0),
                    modifiedAt: values.contentModificationDate
                )
            )
        }
        return downloads.sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
    }

    static func rootDirectory(for model: String) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static func filesAppLocation(for model: String) -> String {
        "檔案 > 瀏覽 > 我的 iPhone > Evidence VIDEO"
    }

    static func downloadURLs(for remotePath: String, model: String) throws -> (destination: URL, temporary: URL) {
        let fileManager = FileManager.default
        let documents = rootDirectory(for: model)
        try fileManager.createDirectory(at: documents, withIntermediateDirectories: true)
        let destination = documents.appendingPathComponent(flatFileName(for: remotePath))
        let temporaryDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("AxonView/\(model)", isDirectory: true)
        try fileManager.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        let temporary = temporaryDirectory
            .appendingPathComponent(AxonResumableDownload.partialFileName(for: remotePath))
        return (destination, temporary)
    }

    static func delete(_ download: AxonLocalDownload) throws {
        let documents = rootDirectory(for: "")
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let candidate = download.localURL
            .standardizedFileURL
            .resolvingSymlinksInPath()
        guard candidate.deletingLastPathComponent() == documents,
              supportedExtensions.contains(candidate.pathExtension.lowercased()) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try FileManager.default.removeItem(at: candidate)
    }

    nonisolated static func flatFileName(for remotePath: String) -> String {
        let url = URL(fileURLWithPath: remotePath)
        let fileName = sanitized(url.lastPathComponent, fallback: "video.mp4")
        let parent = sanitized(url.deletingLastPathComponent().lastPathComponent, fallback: "evidence")
        let fileURL = URL(fileURLWithPath: fileName)
        let ext = fileURL.pathExtension
        let base = fileURL.deletingPathExtension().lastPathComponent
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        let maximumBaseLength = max(1, 180 - suffix.count)
        return String("\(parent)_\(base)".prefix(maximumBaseLength)) + suffix
    }

    private nonisolated static func sanitized(_ value: String, fallback: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let result = value.unicodeScalars.map { allowed.contains($0) ? Character(String($0)) : "_" }
        let normalized = String(result).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return normalized.isEmpty ? fallback : normalized
    }

    private static func migrateLegacyDownloads(to documents: URL) {
        let fileManager = FileManager.default
        let legacyRoot = documents.appendingPathComponent("AxonView", isDirectory: true)
        guard let enumerator = fileManager.enumerator(
            at: legacyRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var files: [URL] = []
        for case let url as URL in enumerator {
            guard supportedExtensions.contains(url.pathExtension.lowercased()),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                continue
            }
            files.append(url)
        }
        for source in files {
            let destination = availableMigrationDestination(for: source, in: documents)
            try? fileManager.moveItem(at: source, to: destination)
        }
        removeEmptyDirectories(under: legacyRoot)
    }

    private static func availableMigrationDestination(for source: URL, in documents: URL) -> URL {
        let parent = source.deletingLastPathComponent().lastPathComponent
        let suggested = flatFileName(for: "/\(parent)/\(source.lastPathComponent)")
        var destination = documents.appendingPathComponent(suggested)
        var counter = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            let ext = destination.pathExtension
            let base = destination.deletingPathExtension().lastPathComponent
            let name = ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)"
            destination = documents.appendingPathComponent(name)
            counter += 1
        }
        return destination
    }

    private static func removeEmptyDirectories(under root: URL) {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return
        }
        let directories = (enumerator.allObjects as? [URL] ?? [])
            .sorted { $0.pathComponents.count > $1.pathComponents.count }
        for directory in directories {
            guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  (try? fileManager.contentsOfDirectory(atPath: directory.path).isEmpty) == true else { continue }
            try? fileManager.removeItem(at: directory)
        }
        if (try? fileManager.contentsOfDirectory(atPath: root.path).isEmpty) == true {
            try? fileManager.removeItem(at: root)
        }
    }
}

enum AxonSSHAlgorithmProfile {
    nonisolated static var supported: SSHAlgorithms {
        // Citadel 0.12.1 bundles these Group14 methods. It does not bundle
        // diffie-hellman-group-exchange-sha256.
        .all
    }
}
