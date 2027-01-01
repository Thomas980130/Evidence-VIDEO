//
//  SSHConnectionSecurity.swift
//  Axon View
//
//  Keychain-backed credentials and SSH host-key trust-on-first-use support.
//

@preconcurrency import Citadel
import CryptoKit
import Darwin
import Foundation
@preconcurrency import NIOCore
@preconcurrency import NIOSSH
import Security

/// Citadel's close operation is asynchronous and a cancelled task can race
/// the normal success/error cleanup path. Keep exactly one caller responsible
/// for closing each short-lived client before another SSH session is opened.
actor SSHClientCloseGate {
    private var client: SSHClient?

    init(_ client: SSHClient) {
        self.client = client
    }

    func close() async {
        guard let client else { return }
        self.client = nil
        try? await client.close()
    }
}

enum SSHHostInputError: LocalizedError {
    case invalidAddress

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            "請輸入有效的 IPv4、IPv6，或含介面 scope 的 IPv6 位址。"
        }
    }
}

/// A numeric SSH endpoint. SSH is deliberately restricted to numeric addresses
/// so user input cannot be interpreted as a hostname, URL, or shell fragment.
struct SSHHostInput: Hashable, Sendable {
    let value: String

    nonisolated init(_ rawValue: String) throws {
        var normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
            normalized.removeFirst()
            normalized.removeLast()
        }
        // `%25` is the URI spelling for an IPv6 scope delimiter. NIO expects `%`.
        normalized = normalized.replacingOccurrences(of: "%25", with: "%")

        let scopeParts = normalized.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        guard scopeParts.count <= 2,
              let addressPart = scopeParts.first,
              !addressPart.isEmpty else {
            throw SSHHostInputError.invalidAddress
        }

        let scope = scopeParts.count == 2 ? String(scopeParts[1]) : nil
        if let scope {
            let allowedScope = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_.-"))
            guard !scope.isEmpty, scope.unicodeScalars.allSatisfy(allowedScope.contains) else {
                throw SSHHostInputError.invalidAddress
            }
        }

        let address = String(addressPart)
        var ipv4 = in_addr()
        let isIPv4 = address.withCString { inet_pton(AF_INET, $0, &ipv4) == 1 }
        var ipv6 = in6_addr()
        let isIPv6 = address.withCString { inet_pton(AF_INET6, $0, &ipv6) == 1 }

        guard isIPv4 || isIPv6, !(isIPv4 && scope != nil) else {
            throw SSHHostInputError.invalidAddress
        }
        self.value = normalized
    }

    nonisolated var keychainAccount: String {
        "ssh://\(value):\(AxonCredentials.sshPort)"
    }
}

enum SSHCredentialStore {
    private static let service = "com.axonview.ssh"
    private static let passwordAccount = "default-password"
    // The camera's factory credential is immediately moved into Keychain on
    // first launch. It is never persisted in UserDefaults or emitted to logs.
    // Left empty in the public source. Set your own camera password in your copy
    // before building, and never commit it.
    private static let factoryPassword = ""

    static func password() -> String {
        if let password = read(account: passwordAccount) {
            return password
        }
        _ = write(factoryPassword, account: passwordAccount)
        return factoryPassword
    }

    @discardableResult
    static func savePassword(_ password: String) -> Bool {
        guard !password.isEmpty else { return false }
        return write(password, account: passwordAccount)
    }

    static func trustedHostKey(for host: SSHHostInput) -> String? {
        guard let key = read(account: host.keychainAccount) else { return nil }
        guard (try? NIOSSHPublicKey(openSSHPublicKey: key)) != nil else {
            removeTrustedHostKey(for: host)
            return nil
        }
        return key
    }

    @discardableResult
    static func saveTrustedHostKey(_ publicKey: String, for host: SSHHostInput) -> Bool {
        guard (try? NIOSSHPublicKey(openSSHPublicKey: publicKey)) != nil else { return false }
        return write(publicKey, account: host.keychainAccount)
    }

    static func removeTrustedHostKey(for host: SSHHostInput) {
        let query = baseQuery(account: host.keychainAccount)
        SecItemDelete(query as CFDictionary)
    }

    private static func read(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        return value
    }

    @discardableResult
    private static func write(_ value: String, account: String) -> Bool {
        let data = Data(value.utf8)
        let query = baseQuery(account: account)
        let update = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }

        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}

struct SSHHostKeyPrompt: Identifiable, Equatable, Sendable {
    let host: String
    let algorithm: String
    let fingerprint: String
    let publicKey: String
    let replacesExistingKey: Bool

    var id: String { "\(host)|\(fingerprint)" }
}

enum SSHHostKeyProbeError: LocalizedError {
    case unavailable
    case unsupportedKey

    var errorDescription: String? {
        switch self {
        case .unavailable:
            "無法讀取設備的 SSH 主機金鑰。請確認攝影機 Wi-Fi 與 SSH 服務均已啟動。"
        case .unsupportedKey:
            "設備回傳的 SSH 主機金鑰格式不受支援。"
        }
    }
}

/// Performs only SSH key exchange. The validator captures the presented host key
/// and deliberately rejects it, so the first contact never authenticates or
/// creates an accepted SSH session before the user reviews the fingerprint.
enum SSHHostKeyProbe {
    static func prompt(
        for host: SSHHostInput,
        username: String,
        password: String,
        port: Int = AxonCredentials.sshPort,
        replacesExistingKey: Bool = false
    ) async throws -> SSHHostKeyPrompt {
        let capture = CapturingHostKeyValidator()
        var settings = SSHClientSettings(
            host: host.value,
            port: port,
            authenticationMethod: { .passwordBased(username: username, password: password) },
            hostKeyValidator: .custom(capture)
        )
        settings.connectTimeout = TimeAmount.seconds(12)
        // Citadel's `.all` profile adds diffie-hellman-group14-sha256 and
        // diffie-hellman-group14-sha1 while retaining NIOSSH's ECDSA P-256
        // host-key support, including ecdsa-sha2-nistp256.
        settings.algorithms = .all

        do {
            let client = try await SSHClient.connect(to: settings)
            try? await client.close()
        } catch {
            // Rejection is expected. The captured key below is the only result
            // this probe accepts; no error details are logged because they may
            // include remote-provided text.
        }

        guard let publicKey = capture.publicKey else {
            throw SSHHostKeyProbeError.unavailable
        }
        return try SSHHostKeyPrompt(
            publicKey: publicKey,
            host: host.value,
            replacesExistingKey: replacesExistingKey
        )
    }
}

private extension SSHHostKeyPrompt {
    init(publicKey: String, host: String, replacesExistingKey: Bool) throws {
        let components = publicKey.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard components.count >= 2,
              let keyData = Data(base64Encoded: String(components[1])) else {
            throw SSHHostKeyProbeError.unsupportedKey
        }
        let hash = SHA256.hash(data: keyData)
        self.host = host
        algorithm = String(components[0])
        fingerprint = "SHA256:" + Data(hash).base64EncodedString().replacingOccurrences(of: "=", with: "")
        self.publicKey = publicKey
        self.replacesExistingKey = replacesExistingKey
    }
}

private struct UntrustedHostKey: Error {}

private final class CapturingHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    nonisolated deinit {} // See AGENTS.md: isolated deinit crash before iOS 26.4

    private let lock = NSLock()
    private var capturedKey: String?

    var publicKey: String? {
        lock.lock()
        defer { lock.unlock() }
        return capturedKey
    }

    func validateHostKey(
        hostKey: NIOSSHPublicKey,
        validationCompletePromise: EventLoopPromise<Void>
    ) {
        let openSSHKey = String(openSSHPublicKey: hostKey)
        lock.lock()
        if capturedKey == nil { capturedKey = openSSHKey }
        lock.unlock()
        validationCompletePromise.fail(UntrustedHostKey())
    }
}
