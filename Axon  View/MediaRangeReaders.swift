import Citadel
import Foundation
import NIOCore

actor AxonSFTPRangeReader {
    private let client: SFTPClient
    private let path: String

    init(client: SFTPClient, path: String) {
        self.client = client
        self.path = path
    }

    func read(offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0, length > 0, length <= Int(UInt32.max) else {
            throw AxonLoopbackMediaProxyError.invalidRequest
        }
        guard Self.isAllowedMediaPath(path) else {
            throw AxonLoopbackMediaProxyError.invalidRequest
        }
        let buffer = try await client.withFile(filePath: path, flags: .read) { file in
            try await file.read(from: UInt64(offset), length: UInt32(length))
        }
        return Data(buffer.readableBytesView)
    }

    func close() async {
        try? await client.close()
    }

    private static func isAllowedMediaPath(_ path: String) -> Bool {
        let roots = ["/data/evidences/", "/media/", "/mnt/", "/sdcard/"]
        return roots.contains(where: { path.hasPrefix($0) }) &&
            !path.contains("\0") &&
            !path.contains("..") &&
            !path.contains("|") &&
            !path.contains("\n") &&
            !path.contains("\r")
    }
}

actor AxonSSHRangeReader {
    private let client: SSHClient
    private let path: String

    init(client: SSHClient, path: String) {
        self.client = client
        self.path = path
    }

    func read(offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0, length > 0, length <= 2 * 1024 * 1024 else {
            throw AxonLoopbackMediaProxyError.invalidRequest
        }
        guard Self.isAllowedMediaPath(path) else {
            throw AxonLoopbackMediaProxyError.invalidRequest
        }
        let command = "dd if='\(path.replacingOccurrences(of: "'", with: "'\\''"))' bs=1 skip=\(offset) count=\(length) 2>/dev/null"
        let output = try await client.executeCommand(command, maxResponseSize: length, mergeStreams: false)
        return Data(output.readableBytesView)
    }

    func close() async {}

    private static func isAllowedMediaPath(_ path: String) -> Bool {
        let roots = ["/data/evidences/", "/media/", "/mnt/", "/sdcard/"]
        return roots.contains(where: { path.hasPrefix($0) }) &&
            !path.contains("\0") &&
            !path.contains("..") &&
            !path.contains("|") &&
            !path.contains("\n") &&
            !path.contains("\r")
    }
}

actor AxonFallbackRangeReader {
    private var sftpReader: AxonSFTPRangeReader?
    private let sshReader: AxonSSHRangeReader

    init(sftp: SFTPClient?, client: SSHClient, path: String) {
        if let sftp {
            sftpReader = AxonSFTPRangeReader(client: sftp, path: path)
        }
        sshReader = AxonSSHRangeReader(client: client, path: path)
    }

    func read(offset: Int64, length: Int) async throws -> Data {
        if let sftpReader {
            do {
                return try await sftpReader.read(offset: offset, length: length)
            } catch {
                await sftpReader.close()
                self.sftpReader = nil
            }
        }
        return try await sshReader.read(offset: offset, length: length)
    }

    func close() async {
        await sftpReader?.close()
        await sshReader.close()
        sftpReader = nil
    }
}
