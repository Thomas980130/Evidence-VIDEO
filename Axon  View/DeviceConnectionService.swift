//
//  DeviceConnectionService.swift
//  Axon View
//
//  Wi-Fi-first device connection state. The camera Wi-Fi must already be
//  available before the app searches for and authenticates its SSH endpoint.
//

import Combine
import Citadel
import CryptoKit
import Darwin
import Foundation
import Network
import UIKit

enum AxonCredentials {
    nonisolated static let username = "axuser"
    nonisolated static let sshPort = 22
}

enum WiFiScanMode: String, CaseIterable, Identifiable {
    case quick
    case precise

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quick: "快速掃描"
        case .precise: "精確網段掃描"
        }
    }

    var description: String {
        switch self {
        case .quick: "優先檢查記錄與常見熱點位址"
        case .precise: "依 Wi-Fi、USB/RNDIS 與熱點的實際網段掃描"
        }
    }
}

enum IPv4SubnetScanPlan {
    nonisolated static func hostAddresses(localAddress: String, prefixLength: Int) -> [String] {
        guard let address = parse(localAddress) else { return [] }
        // Preserve the historical /24 scan. More specific camera/USB
        // networks use their real /25.../30 boundary; broader/link-local
        // networks stay bounded to the local /24.
        let scanPrefix = min(max(prefixLength, 24), 30)
        let hostBits = 32 - scanPrefix
        let count = 1 << hostBits
        let scanBase = address & mask(scanPrefix)
        guard count > 2 else { return [] }
        return (1..<(count - 1)).compactMap { offset in
            let candidate = scanBase + UInt32(offset)
            return candidate == address ? nil : dotted(candidate)
        }
    }

    nonisolated private static func parse(_ value: String) -> UInt32? {
        let parts = value.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var address: UInt32 = 0
        for part in parts {
            guard let octet = UInt32(part), octet <= 255 else { return nil }
            address = (address << 8) | octet
        }
        return address
    }

    nonisolated private static func dotted(_ value: UInt32) -> String {
        "\((value >> 24) & 255).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)"
    }

    nonisolated private static func mask(_ prefixLength: Int) -> UInt32 {
        guard prefixLength > 0 else { return 0 }
        guard prefixLength < 32 else { return UInt32.max }
        return UInt32.max << UInt32(32 - prefixLength)
    }
}

struct SSHCredentials: Sendable {
    let username: String
    let password: String

    nonisolated init(username: String, password: String) {
        self.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.password = password
    }

    nonisolated var isValid: Bool {
        guard !username.isEmpty, !password.isEmpty else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        return username.unicodeScalars.allSatisfy(allowed.contains)
    }
}

struct CameraDevice: Identifiable, Hashable {
    let id: UUID
    let name: String
    let modelName: String
    let serialNumber: String
    let signalStrength: Int
    let host: String
}

struct SavedCamera: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var modelName: String
    var serialNumber: String?
    /// Stable per-device identity. For cameras that do not expose a serial,
    /// this is a SHA-256 digest of the approved SSH public host key.
    var identityKey: String?
    var lastKnownIP: String?
}

private enum DeviceConnectionError: LocalizedError {
    case unsupportedModel
    case invalidCredentials
    case keychainUnavailable

    var errorDescription: String? {
        switch self {
        case .unsupportedModel: "目前只有 BODY 3 與 BODY 4 支援 SSH 管理。"
        case .invalidCredentials: "請輸入有效的 SSH 帳號與密碼。"
        case .keychainUnavailable: "無法將 SSH 認證資料安全儲存到 Keychain。"
        }
    }
}

@MainActor
final class DeviceConnectionService: ObservableObject {
    nonisolated deinit {} // See AGENTS.md: isolated deinit crash before iOS 26.4

    enum ConnectionState: Equatable {
        case disconnected
        case scanning
        case connecting
        case connected
    }

    @Published private(set) var state: ConnectionState = .disconnected
    @Published private(set) var connectedDevice: CameraDevice?
    @Published private(set) var savedDevices: [SavedCamera] = []
    @Published private(set) var connectionStatus = "尚未連接"
    @Published private(set) var discoveredWiFiIP: String?
    @Published private(set) var isSearchingWiFi = false
    @Published private(set) var pendingHostKey: SSHHostKeyPrompt?
    /// Set when the camera session ended by itself (Wi-Fi off, camera out of
    /// range, suspended App) so the UI can offer a one-tap reconnect.
    @Published private(set) var lostDevice: CameraDevice?
    @Published private(set) var successfulConnectionID = UUID()
    let body3Manager = Body3Manager()
    let body4Manager = Body4Manager()
    private var wifiScanner: WiFiEndpointScanner?
    private var activeCredentials: SSHCredentials
    private var pendingConnection: PendingSSHConnection?
    private var connectionAttemptID: UUID?
    private var connectionTask: Task<Void, Never>?
    private var connectionTaskID: UUID?
    private var connectionTimeoutTask: Task<Void, Never>?
    private var backgroundTaskIdentifier: UIBackgroundTaskIdentifier = .invalid
    private var isInBackground = false
    private let sshPort: Int
    private var pathMonitor: NWPathMonitor?
    private var sessionCheckTask: Task<Void, Never>?
    private var managerFailures: Set<AnyCancellable> = []
    private let savedDevicesKey = "axon.savedCameras"
    private let legacyPairedDevicesKey = "axon.pairedCameras"
    private let lastWiFiHostKey = "axon.lastWiFiSSHHost"

    var isConnected: Bool { state == .connected }
    var savedPassword: String { SSHCredentialStore.password() }

    init(sshPort: Int = AxonCredentials.sshPort) {
        self.sshPort = sshPort
        activeCredentials = SSHCredentials(
            username: AxonCredentials.username,
            password: SSHCredentialStore.password()
        )
        loadSavedDevices()
        discoveredWiFiIP = recentWiFiHost() ?? savedDevices.first(where: { $0.lastKnownIP != nil })?.lastKnownIP
        // A failed camera command is often the first sign of a dead session.
        body3Manager.$state
            .filter { if case .failed = $0 { true } else { false } }
            .sink { [weak self] _ in self?.scheduleSessionCheck() }
            .store(in: &managerFailures)
        body4Manager.$state
            .filter { if case .failed = $0 { true } else { false } }
            .sink { [weak self] _ in self?.scheduleSessionCheck() }
            .store(in: &managerFailures)
    }

    /// Returns the last endpoint that was successful for this camera model.
    /// The value is only a hint for the bounded scanner; SSH still performs
    /// normal host-key verification before accepting the connection.
    func rememberedHost(for modelName: String) -> String? {
        if let discoveredWiFiIP { return discoveredWiFiIP }
        let normalized = modelName.replacingOccurrences(of: " ", with: "").uppercased()
        return savedDevices.first(where: {
            $0.modelName.replacingOccurrences(of: " ", with: "").uppercased() == normalized &&
            $0.lastKnownIP != nil
        })?.lastKnownIP ?? recentWiFiHost()
    }

    func connectSSH(
        modelName: String,
        host: String,
        credentials: SSHCredentials
    ) {
        let endpoint: SSHHostInput
        do {
            endpoint = try SSHHostInput(host)
        } catch {
            connectionStatus = error.localizedDescription
            return
        }
        rememberRecentWiFiHost(endpoint.value)
        guard credentials.isValid else {
            connectionStatus = DeviceConnectionError.invalidCredentials.localizedDescription
            return
        }
        guard WiFiEndpointScanner.hasLocalNetwork || endpoint.value.contains(":") else {
            // Without a local interface the attempt can only end in a timeout.
            state = isConnected ? state : .disconnected
            isSearchingWiFi = false
            connectionStatus = "iPhone 尚未連上攝影機 Wi-Fi。請先到「設定 > Wi-Fi」加入攝影機網路，再重新連接。"
            return
        }

        stopSessionMonitoring()
        connectionTask?.cancel()
        connectionTask = nil
        connectionTaskID = nil
        wifiScanner?.cancel()
        wifiScanner = nil
        isSearchingWiFi = false
        state = .connecting
        activeCredentials = credentials
        guard SSHCredentialStore.savePassword(credentials.password) else {
            state = .disconnected
            connectionStatus = DeviceConnectionError.keychainUnavailable.localizedDescription
            return
        }

        let attemptID = UUID()
        connectionAttemptID = attemptID
        pendingConnection = nil
        pendingHostKey = nil

        // Camera firmware can regenerate its host key between sessions. Probe
        // every connection and trust only the fingerprint approved for this
        // session; do not silently reuse a previous camera key.
        startHostKeyProbe(
            modelName: modelName,
            endpoint: endpoint,
            credentials: credentials,
            attemptID: attemptID,
            replacesExistingKey: SSHCredentialStore.trustedHostKey(for: endpoint) != nil
        )
    }

    func approvePendingHostKey() {
        guard let pendingConnection, pendingHostKey != nil else { return }
        // Host keys are intentionally session-scoped for these cameras. The
        // password remains in Keychain, but a regenerated device key must be
        // reviewed again on the next connection.
        SSHCredentialStore.removeTrustedHostKey(for: pendingConnection.endpoint)
        self.pendingConnection = nil
        pendingHostKey = nil
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        startAuthenticatedConnection(pendingConnection)
    }

    func rejectPendingHostKey() {
        guard pendingConnection != nil || pendingHostKey != nil else { return }
        pendingConnection = nil
        pendingHostKey = nil
        connectionTask?.cancel()
        connectionTask = nil
        connectionTaskID = nil
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        connectionAttemptID = nil
        state = .disconnected
        connectionStatus = "已取消 SSH 主機金鑰確認。"
    }

    private func startHostKeyProbe(
        modelName: String,
        endpoint: SSHHostInput,
        credentials: SSHCredentials,
        attemptID: UUID,
        replacesExistingKey: Bool
    ) {
        state = .connecting
        connectionStatus = replacesExistingKey
            ? "偵測到 SSH 主機金鑰變更，正在讀取新指紋"
            : "正在讀取 SSH 主機指紋 \(endpoint.value)"

        connectionTask?.cancel()
        let taskID = UUID()
        connectionTaskID = taskID
        connectionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.connectionTaskID == taskID {
                    self.connectionTask = nil
                    self.connectionTaskID = nil
                }
            }
            do {
                let prompt = try await SSHHostKeyProbe.prompt(
                    for: endpoint,
                    username: credentials.username,
                    password: credentials.password,
                    port: self.sshPort,
                    replacesExistingKey: replacesExistingKey
                )
                guard self.connectionAttemptID == attemptID else { return }
                self.pendingConnection = PendingSSHConnection(
                    modelName: modelName,
                    endpoint: endpoint,
                    credentials: credentials,
                    trustedHostKey: prompt.publicKey,
                    attemptID: attemptID
                )
                self.pendingHostKey = prompt
                self.connectionStatus = "請確認 SSH 主機指紋"
            } catch {
                guard self.connectionAttemptID == attemptID else { return }
                self.connectedDevice = nil
                self.state = .disconnected
                self.connectionStatus = error.localizedDescription
                self.connectionAttemptID = nil
            }
        }
        armConnectionTimeout(
            attemptID: attemptID,
            after: 18_000_000_000,
            message: "讀取 SSH 主機指紋逾時。請確認仍連著攝影機 Wi-Fi，然後再試一次。"
        )
    }

    private func startAuthenticatedConnection(_ request: PendingSSHConnection) {
        state = .connecting
        connectionStatus = "正在結束舊的 SSH 連線"

        connectionTask?.cancel()
        let taskID = UUID()
        connectionTaskID = taskID
        connectionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.connectionTaskID == taskID {
                    self.connectionTask = nil
                    self.connectionTaskID = nil
                }
            }
            do {
                // Closing the previous session is bounded, and must not use up
                // the time limit of the new connection.
                if request.modelName == "BODY 4" {
                    await self.body3Manager.disconnectAndWait()
                    await self.body4Manager.finishPendingDisconnect()
                } else {
                    await self.body4Manager.disconnectAndWait()
                    await self.body3Manager.finishPendingDisconnect()
                }
                try Task.checkCancellation()
                guard self.connectionAttemptID == request.attemptID else { return }
                self.connectionStatus = "正在以 SSH 驗證 \(request.endpoint.value)"
                self.armConnectionTimeout(
                    attemptID: request.attemptID,
                    after: 22_000_000_000,
                    message: "SSH 驗證逾時。已關閉這次連線，請保持攝影機 Wi-Fi 後重新連接。"
                )
                let hostname: String
                let serialNumber: String?
                switch request.modelName {
                case "BODY 3":
                    hostname = try await self.body3Manager.connect(
                        host: request.endpoint.value,
                        port: self.sshPort,
                        username: request.credentials.username,
                        password: request.credentials.password,
                        trustedHostKey: request.trustedHostKey
                    )
                    serialNumber = self.body3Manager.connectedSerialNumber
                case "BODY 4":
                    hostname = try await self.body4Manager.connect(
                        host: request.endpoint.value,
                        port: self.sshPort,
                        username: request.credentials.username,
                        password: request.credentials.password,
                        trustedHostKey: request.trustedHostKey
                    )
                    serialNumber = self.body4Manager.connectedSerialNumber
                default:
                    throw DeviceConnectionError.unsupportedModel
                }
                guard self.connectionAttemptID == request.attemptID else {
                    // A newer attempt owns the manager now. Closing it here
                    // would race the successful newer SSH connection.
                    return
                }
                self.finishSSHConnection(
                    modelName: request.modelName,
                    host: request.endpoint.value,
                    hostname: hostname,
                    serialNumber: serialNumber,
                    trustedHostKey: request.trustedHostKey
                )
                self.connectionTimeoutTask?.cancel()
                self.connectionTimeoutTask = nil
                self.connectionAttemptID = nil
            } catch {
                guard self.connectionAttemptID == request.attemptID else { return }
                if Self.isHostKeyMismatch(error) {
                    // Several Body cameras broadcast the same fixed Wi-Fi IP.
                    // A mismatch must be explicitly approved, rather than
                    // accepting the new key or surfacing Citadel's raw error.
                    self.startHostKeyProbe(
                        modelName: request.modelName,
                        endpoint: request.endpoint,
                        credentials: request.credentials,
                        attemptID: request.attemptID,
                        replacesExistingKey: true
                    )
                    return
                }
                self.connectedDevice = nil
                self.state = .disconnected
                self.connectionStatus = error.localizedDescription
                self.connectionTimeoutTask?.cancel()
                self.connectionTimeoutTask = nil
                self.connectionAttemptID = nil
            }
        }
        armConnectionTimeout(
            attemptID: request.attemptID,
            after: 60_000_000_000,
            message: "舊的 SSH 連線無法結束。請重新開啟攝影機 Wi-Fi 後再試一次。"
        )
    }

    func searchAndConnectSSH(
        modelName: String,
        credentials: SSHCredentials
    ) {
        guard !isSearchingWiFi else { return }
        guard credentials.isValid else {
            connectionStatus = DeviceConnectionError.invalidCredentials.localizedDescription
            return
        }
        state = .scanning
        connectionStatus = "正在快速搜尋 SSH 端點"
        isSearchingWiFi = true
        let quickScanner = WiFiEndpointScanner(
            port: AxonCredentials.sshPort,
            preferredAddress: rememberedHost(for: modelName),
            mode: .quick
        )
        wifiScanner = quickScanner

        Task { [weak self] in
            var ip = await quickScanner.findEndpoint()
            guard let self else { return }
            guard self.wifiScanner === quickScanner else { return }

            if ip == nil {
                self.connectionStatus = "快速搜尋未找到，正在精確掃描網段"
                let preciseScanner = WiFiEndpointScanner(
                    port: AxonCredentials.sshPort,
                    preferredAddress: self.rememberedHost(for: modelName),
                    mode: .precise
                )
                self.wifiScanner = preciseScanner
                ip = await preciseScanner.findEndpoint()
                guard self.wifiScanner === preciseScanner else { return }
            }

            self.isSearchingWiFi = false
            self.wifiScanner = nil
            guard let ip else {
                self.state = .disconnected
                self.connectionStatus = "找不到可連線的 SSH 端點。"
                return
            }
            self.discoveredWiFiIP = ip
            self.rememberRecentWiFiHost(ip)
            self.connectSSH(modelName: modelName, host: ip, credentials: credentials)
        }
    }

    func startWiFiSearch() {
        guard !isSearchingWiFi else { return }
        let retainedConnection = isConnected
        if !retainedConnection {
            state = .scanning
            connectionStatus = "正在搜尋目前 Wi-Fi 中的 SSH 端點"
        }
        isSearchingWiFi = true
        let scanner = WiFiEndpointScanner(
            port: AxonCredentials.sshPort,
            preferredAddress: discoveredWiFiIP ?? recentWiFiHost(),
            mode: .precise
        )
        wifiScanner = scanner

        Task { [weak self] in
            let ip = await scanner.findEndpoint()
            guard let self else { return }
            guard self.wifiScanner === scanner else { return }
            self.discoveredWiFiIP = ip
            if let ip {
                self.rememberRecentWiFiHost(ip)
                self.updateConnectedDeviceIP(ip)
            }
            self.isSearchingWiFi = false
            self.wifiScanner = nil
            if !retainedConnection {
                self.state = .disconnected
                self.connectionStatus = ip == nil ? "找不到可連線的 SSH 端點。" : "已找到 SSH 端點 \(ip!)"
            }
        }
    }

    func disconnect() {
        stopSessionMonitoring()
        lostDevice = nil
        connectionTask?.cancel()
        connectionTask = nil
        connectionTaskID = nil
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        endBackgroundShutdownTask()
        wifiScanner?.cancel()
        wifiScanner = nil
        isSearchingWiFi = false
        body3Manager.disconnect()
        body4Manager.disconnect()
        connectedDevice = nil
        discoveredWiFiIP = nil
        pendingConnection = nil
        pendingHostKey = nil
        connectionAttemptID = nil
        state = .disconnected
        connectionStatus = "已斷開 SSH 連線"
    }

    private func armConnectionTimeout(
        attemptID: UUID,
        after nanoseconds: UInt64,
        message: String
    ) {
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled,
                  let self,
                  self.connectionAttemptID == attemptID,
                  self.state == .connecting,
                  self.pendingHostKey == nil else {
                return
            }
            self.connectionTask?.cancel()
            self.connectionTask = nil
            self.connectionTaskID = nil
            self.connectionTimeoutTask = nil
            self.connectionAttemptID = nil
            self.pendingConnection = nil
            self.connectedDevice = nil
            self.state = .disconnected
            self.connectionStatus = message
            self.body3Manager.disconnect()
            self.body4Manager.disconnect()
        }
    }

    /// Keep the authenticated SSH transports alive when the user briefly
    /// switches apps. iOS may still suspend the process later, so transfers
    /// retain their local partial file and can be resumed when the app returns.
    func sceneDidEnterBackground() {
        guard !isInBackground else { return }
        isInBackground = true

        // Do not tear down SSH here. The camera Wi-Fi remains usable while a
        // short background task is running, and closing the transport here
        // used to make every app switch look like a lost connection.
        if body3Manager.isTransferActive || body4Manager.isTransferActive {
            beginBackgroundTransferTask()
            connectionStatus = "App 已進入背景，正在保留 SSH 下載連線。"
        } else if state == .connected {
            connectionStatus = "App 已進入背景，SSH 連線暫時保留。"
        }
    }

    /// Restores only a connection that was deliberately suspended by the
    /// lifecycle. A cold app launch still requires an explicit user action.
    func sceneDidBecomeActive() {
        guard isInBackground else { return }
        isInBackground = false
        endBackgroundShutdownTask()
        body3Manager.resumeInterruptedDownloadIfNeeded()
        body4Manager.resumeInterruptedDownloadIfNeeded()

        // A suspended process can invalidate the socket without changing the
        // last UI state. Verify the existing session instead of opening a
        // second one (which would trigger another host-key approval and can
        // exceed the camera's session limit).
        if state == .connected {
            connectionStatus = "App 已回到前景，正在確認 SSH 連線…"
            scheduleSessionCheck(networkGrace: 3)
        }
    }

    // MARK: Session monitoring

    private func startSessionMonitoring() {
        stopSessionMonitoring()
        let monitor = NWPathMonitor()
        let isFirstUpdate = CompletionGate()
        monitor.pathUpdateHandler = { @Sendable [weak self] _ in
            // The first update only describes the network already in use.
            guard !isFirstUpdate.claim() else { return }
            Task { @MainActor [weak self] in self?.scheduleSessionCheck() }
        }
        monitor.start(queue: DispatchQueue(label: "evidence.session-path"))
        pathMonitor = monitor
    }

    private func stopSessionMonitoring() {
        pathMonitor?.cancel()
        pathMonitor = nil
        sessionCheckTask?.cancel()
        sessionCheckTask = nil
    }

    /// Coalesces network changes, failures and foreground returns into one
    /// check. A short Wi-Fi interruption is not treated as a loss.
    private func scheduleSessionCheck(networkGrace: Int = 8) {
        guard state == .connected, !isInBackground else { return }
        sessionCheckTask?.cancel()
        let connection = successfulConnectionID
        sessionCheckTask = Task { [weak self] in
            var checks = 0
            while true {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard let self, self.canCheckSession(connection) else { return }
                let verdict = await self.checkActiveSession()
                guard self.canCheckSession(connection) else { return }
                checks += 1
                if verdict == .usable {
                    if let host = self.connectedDevice?.host {
                        self.connectionStatus = "SSH 已連線 · \(host)"
                    }
                    return
                }
                if verdict.isLost(afterChecks: checks, networkGrace: networkGrace) {
                    await self.sessionWasLost()
                    return
                }
                self.connectionStatus = "攝影機連線不穩，正在確認…"
            }
        }
    }

    private func canCheckSession(_ connection: UUID) -> Bool {
        !Task.isCancelled && state == .connected && !isInBackground && successfulConnectionID == connection
    }

    private func checkActiveSession() async -> SSHSessionVerdict {
        switch connectedDevice?.modelName {
        case "BODY 3": await body3Manager.checkSession()
        case "BODY 4": await body4Manager.checkSession()
        default: .usable
        }
    }

    private func sessionWasLost() async {
        pathMonitor?.cancel()
        pathMonitor = nil
        sessionCheckTask = nil
        let device = connectedDevice
        lostDevice = device
        connectedDevice = nil
        state = .disconnected
        connectionStatus = "攝影機連線已中斷。請確認已連上攝影機 Wi-Fi，再重新連線。"
        switch device?.modelName {
        case "BODY 3": await body3Manager.sessionLost()
        case "BODY 4": await body4Manager.sessionLost()
        default: break
        }
    }

    func reconnectLostDevice() {
        guard let lostDevice else { return }
        connectSSH(modelName: lostDevice.modelName, host: lostDevice.host, credentials: activeCredentials)
    }

    private func beginBackgroundTransferTask() {
        guard backgroundTaskIdentifier == .invalid else { return }
        backgroundTaskIdentifier = UIApplication.shared.beginBackgroundTask(
            withName: "Axon SSH transfer"
        ) { [weak self] in
            // iOS terminates the App if the task is still open when this
            // main-thread handler returns, so do not hop to a new Task.
            MainActor.assumeIsolated { self?.endBackgroundShutdownTask() }
        }
    }

    private func endBackgroundShutdownTask() {
        guard backgroundTaskIdentifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskIdentifier)
        backgroundTaskIdentifier = .invalid
    }

    func reconnect(_ camera: SavedCamera) {
        guard let host = camera.lastKnownIP, !host.isEmpty else {
            connectionStatus = "此設備沒有可用的 SSH IP，請使用 Wi-Fi 直連。"
            return
        }
        connectSSH(modelName: camera.modelName, host: host, credentials: activeCredentials)
    }

    func reconnectCurrentDevice() {
        guard let device = connectedDevice else {
            connectionStatus = "尚未有可重新連線的設備。"
            return
        }
        connectSSH(modelName: device.modelName, host: device.host, credentials: activeCredentials)
    }

    func forget(_ camera: SavedCamera) {
        if connectedDevice?.id == camera.id { disconnect() }
        if lostDevice?.id == camera.id { lostDevice = nil }
        if let host = camera.lastKnownIP, let endpoint = try? SSHHostInput(host) {
            SSHCredentialStore.removeTrustedHostKey(for: endpoint)
        }
        savedDevices.removeAll { $0.id == camera.id }
        saveSavedDevices()
    }

    private func finishSSHConnection(
        modelName: String,
        host: String,
        hostname: String,
        serialNumber: String?,
        trustedHostKey: String
    ) {
        let displayName = hostname.isEmpty ? modelName : hostname
        let serial = Self.deviceSerial(from: serialNumber, hostname: displayName, modelName: modelName)
        let identityKey = Self.identityKey(serial: serial, trustedHostKey: trustedHostKey)
        // Body cameras commonly reuse the same fixed hotspot address. The IP
        // identifies the current network endpoint, not the physical camera.
        // Prefer the device-reported serial/hostname so two cameras of the
        // same model remain separate records in Device Management.
        let existing = savedDevices.first {
            Self.sameModel($0.modelName, modelName) &&
            Self.savedIdentity($0) == identityKey
        } ?? savedDevices.first {
            // Migrate one legacy record that predates the serial field. Do not
            // use this fallback once a record has a physical identity, or a
            // second camera at the same fixed IP would overwrite it again.
            Self.sameModel($0.modelName, modelName) &&
            $0.serialNumber == nil &&
            (($0.lastKnownIP == host && Self.isGenericDeviceName($0.name, modelName: modelName)) ||
             Self.normalized($0.name) == Self.normalized(displayName))
        }
        let id = existing?.id ?? UUID()
        let device = CameraDevice(
            id: id,
            name: displayName,
            modelName: modelName,
            serialNumber: serial,
            signalStrength: 4,
            host: host
        )
        connectedDevice = device
        lostDevice = nil
        discoveredWiFiIP = host
        state = .connected
        connectionStatus = "SSH 已連線 · \(host)"
        remember(device, identityKey: identityKey)
        successfulConnectionID = UUID()
        startSessionMonitoring()
    }

    private func remember(_ device: CameraDevice, identityKey: String) {
        let record = SavedCamera(
            id: device.id,
            name: device.name,
            modelName: device.modelName,
            serialNumber: device.serialNumber == "UNKNOWN" ? nil : device.serialNumber,
            identityKey: identityKey,
            lastKnownIP: device.host
        )
        if let index = savedDevices.firstIndex(where: { $0.id == device.id }) {
            savedDevices[index] = record
        } else if let index = savedDevices.firstIndex(where: {
            Self.sameModel($0.modelName, device.modelName) &&
            Self.savedIdentity($0) == identityKey
        }) {
            savedDevices[index] = record
        } else {
            savedDevices.append(record)
        }
        saveSavedDevices()
    }

    private func updateConnectedDeviceIP(_ ip: String) {
        guard let id = connectedDevice?.id,
              let index = savedDevices.firstIndex(where: { $0.id == id }) else { return }
        savedDevices[index].lastKnownIP = ip
        saveSavedDevices()
    }

    private func loadSavedDevices() {
        let defaults = UserDefaults.standard
        let data = defaults.data(forKey: savedDevicesKey) ?? defaults.data(forKey: legacyPairedDevicesKey)
        guard let data,
              let devices = try? JSONDecoder().decode([SavedCamera].self, from: data) else { return }
        savedDevices = devices
    }

    private func saveSavedDevices() {
        guard let data = try? JSONEncoder().encode(savedDevices) else { return }
        UserDefaults.standard.set(data, forKey: savedDevicesKey)
    }

    private static func savedIdentity(_ camera: SavedCamera) -> String {
        if let identityKey = camera.identityKey, !identityKey.isEmpty { return identityKey }
        let explicit = camera.serialNumber?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !explicit.isEmpty { return "serial:\(explicit.uppercased())" }
        return "legacy:\(deviceSerial(from: nil, hostname: camera.name, modelName: camera.modelName))"
    }

    private static func deviceSerial(from value: String?, hostname: String, modelName: String) -> String {
        let reported = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !reported.isEmpty { return reported.uppercased() }
        let value = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !isGenericDeviceName(value, modelName: modelName) else {
            // Firmware that exposes no serial cannot distinguish two physical
            // cameras sharing a fixed IP. Keep an explicit unknown identity
            // rather than silently claiming the model name is a serial.
            return "UNKNOWN"
        }
        return value.uppercased()
    }

    private static func identityKey(serial: String, trustedHostKey: String) -> String {
        if serial != "UNKNOWN" { return "serial:\(serial.uppercased())" }
        let digest = SHA256.hash(data: Data(trustedHostKey.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return "hostkey:\(digest)"
    }

    private static func sameModel(_ lhs: String, _ rhs: String) -> Bool {
        normalized(lhs) == normalized(rhs)
    }

    private static func normalized(_ value: String) -> String {
        value.replacingOccurrences(of: " ", with: "").uppercased()
    }

    private static func isGenericDeviceName(_ name: String, modelName: String) -> Bool {
        let normalized = name.replacingOccurrences(of: " ", with: "").uppercased()
        let model = modelName.replacingOccurrences(of: " ", with: "").uppercased()
        return normalized.isEmpty || normalized == model ||
            normalized == "LOCALHOST" || normalized == "AXON" ||
            normalized == "AXONBODY3" || normalized == "AXONBODY4"
    }

    private func rememberRecentWiFiHost(_ host: String) {
        guard (try? SSHHostInput(host)) != nil else { return }
        UserDefaults.standard.set(host, forKey: lastWiFiHostKey)
    }

    private func recentWiFiHost() -> String? {
        guard let host = UserDefaults.standard.string(forKey: lastWiFiHostKey),
              (try? SSHHostInput(host)) != nil else {
            return nil
        }
        return host
    }

    private func disconnectManager(for modelName: String) {
        switch modelName {
        case "BODY 3": body3Manager.disconnect()
        case "BODY 4": body4Manager.disconnect()
        default: break
        }
    }

    private static func isHostKeyMismatch(_ error: Error) -> Bool {
        if error is InvalidHostKey { return true }
        let nsError = error as NSError
        return nsError.domain.contains("Citadel") && nsError.localizedDescription.contains("InvalidHostKey")
    }

    private struct PendingSSHConnection {
        let modelName: String
        let endpoint: SSHHostInput
        let credentials: SSHCredentials
        let trustedHostKey: String
        let attemptID: UUID
    }

}

private final class WiFiEndpointScanner: @unchecked Sendable {
    nonisolated deinit {} // See AGENTS.md: isolated deinit crash before iOS 26.4

    private let port: UInt16
    private let preferredAddress: String?
    private let mode: WiFiScanMode
    private let connectionLock = NSLock()
    // Access is serialized by `connectionLock`, so this intentionally does
    // not inherit the app's default main-actor isolation.
    private nonisolated(unsafe) var connections: [ObjectIdentifier: NWConnection] = [:]

    init(port: Int, preferredAddress: String? = nil, mode: WiFiScanMode = .quick) {
        self.port = UInt16(clamping: port)
        self.preferredAddress = preferredAddress
        self.mode = mode
    }

    func cancel() {
        connectionLock.lock()
        let activeConnections = Array(connections.values)
        connections.removeAll()
        connectionLock.unlock()
        activeConnections.forEach { $0.cancel() }
    }

    func findEndpoint() async -> String? {
        // After switching to a camera AP, iOS can expose the Wi-Fi address a
        // few hundred milliseconds after the UI already shows the Wi-Fi icon.
        // Retry briefly instead of returning a false "not found" result.
        for attempt in 0..<4 {
            if !Self.localIPv4Interfaces().isEmpty {
                break
            }
            guard attempt < 3 else { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let interfaces = Self.localIPv4Interfaces()
        guard !interfaces.isEmpty else {
            return nil
        }
        let addresses = orderedAddresses(interfaces: interfaces)
        return await withTaskGroup(of: String?.self, returning: String?.self) { group in
            // Creating a connection for every address at once can exhaust the
            // Network framework's sockets, particularly on camera Wi-Fi APs.
            let maximumConcurrentProbes = 16
            var nextAddressIndex = 0

            func addNextProbe() {
                guard nextAddressIndex < addresses.count else { return }
                let address = addresses[nextAddressIndex]
                nextAddressIndex += 1
                group.addTask { [weak self] in
                    await self?.probe(address)
                }
            }

            for _ in 0..<min(maximumConcurrentProbes, addresses.count) {
                addNextProbe()
            }

            while let result = await group.next() {
                if let result {
                    group.cancelAll()
                    // A camera SSH daemon can accept only a few pending TCP
                    // handshakes. Do not leave the rest of this scan alive
                    // while the caller immediately starts its authenticated
                    // Citadel connection to the endpoint we just found.
                    self.cancel()
                    return result
                }
                addNextProbe()
            }
            return nil
        }
    }

    private func probe(_ address: String) async -> String? {
        await withCheckedContinuation { continuation in
            let parameters = NWParameters.tcp
            let connection = NWConnection(
                host: NWEndpoint.Host(address),
                port: NWEndpoint.Port(rawValue: port)!,
                using: parameters
            )
            retain(connection)
            let completionGate = CompletionGate()

            @Sendable func finish(_ result: String?) {
                guard completionGate.claim() else { return }
                release(connection)
                connection.cancel()
                continuation.resume(returning: result)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(address)
                case .failed: finish(nil)
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) {
                finish(nil)
            }
        }
    }

    private nonisolated func retain(_ connection: NWConnection) {
        connectionLock.lock()
        connections[ObjectIdentifier(connection)] = connection
        connectionLock.unlock()
    }

    private nonisolated func release(_ connection: NWConnection) {
        connectionLock.lock()
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connectionLock.unlock()
    }

    private struct IPv4Interface {
        let address: UInt32
        let prefixLength: Int
        let interfaceName: String

        var addressString: String { Self.dotted(address) }

        static func dotted(_ value: UInt32) -> String {
            "\((value >> 24) & 255).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)"
        }
    }

    private func orderedAddresses(interfaces: [IPv4Interface]) -> [String] {
        var addresses: [String] = []
        var seen = Set<String>()

        func append(_ address: String) {
            guard seen.insert(address).inserted else { return }
            addresses.append(address)
        }

        if let preferredAddress {
            append(preferredAddress)
        }

        for interfaceAddress in interfaces {
            if mode == .quick {
                let prefix = interfaceAddress.addressString.split(separator: ".").dropLast().joined(separator: ".")
                let lastOctet = Int(interfaceAddress.address & 255)
                for host in [1, 2, 10, 100, 254] where host != lastOctet {
                    append("\(prefix).\(host)")
                }
                continue
            }

            for candidate in IPv4SubnetScanPlan.hostAddresses(
                localAddress: interfaceAddress.addressString,
                prefixLength: interfaceAddress.prefixLength
            ) {
                append(candidate)
            }
        }
        return addresses
    }

    static var hasLocalNetwork: Bool { !localIPv4Interfaces().isEmpty }

    private static func localIPv4Interfaces() -> [IPv4Interface] {
        var results: [IPv4Interface] = []
        var interfacePointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfacePointer) == 0, let first = interfacePointer else { return [] }
        defer { freeifaddrs(interfacePointer) }

        let interfaces = sequence(first: first, next: { $0.pointee.ifa_next })
        for pointer in interfaces {
            let flags = Int32(pointer.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let sockaddr = pointer.pointee.ifa_addr,
                  sockaddr.pointee.sa_family == UInt8(AF_INET),
                  let netmask = pointer.pointee.ifa_netmask,
                  netmask.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            guard let address = ipv4Value(sockaddr), let mask = ipv4Value(netmask) else { continue }
            let prefixLength = mask.nonzeroBitCount
            guard prefixLength >= 8, prefixLength <= 32 else { continue }
            let name = String(cString: pointer.pointee.ifa_name)
            // Keep Wi-Fi, personal-hotspot, USB/RNDIS and link-local paths;
            // cellular (pdp_ip*) is deliberately excluded from camera scans.
            let isLinkLocal = (address >> 24) == 169 && ((address >> 16) & 255) == 254
            let isCandidate = name == "en0" || name.hasPrefix("en") ||
                name.hasPrefix("bridge") || name.hasPrefix("usb") ||
                name.hasPrefix("rndis") || isLinkLocal
            guard isCandidate else { continue }
            results.append(IPv4Interface(
                address: address,
                prefixLength: prefixLength,
                interfaceName: name
            ))
        }
        return results.sorted { lhs, rhs in
            if lhs.interfaceName == "en0" { return rhs.interfaceName != "en0" }
            if rhs.interfaceName == "en0" { return false }
            return lhs.interfaceName < rhs.interfaceName
        }
    }

    private static func ipv4Value(_ sockaddr: UnsafeMutablePointer<sockaddr>) -> UInt32? {
        let address = sockaddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        return UInt32(bigEndian: address)
    }

}

private nonisolated final class CompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !completed else { return false }
        completed = true
        return true
    }
}
