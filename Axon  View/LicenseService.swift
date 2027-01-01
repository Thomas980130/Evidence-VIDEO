//
//  LicenseService.swift
//  Axon View
//
//  TestFlight entitlement activation and refresh. License keys are exchanged
//  once and are never persisted; installation identity and device tokens live
//  only in Keychain.
//

import Combine
import Foundation
import Security
import UIKit

nonisolated struct LicenseCameraIdentity: Codable, Hashable, Sendable {
    let model: String
    let serial: String

    nonisolated init?(device: CameraDevice) {
        self.init(model: device.modelName, serial: device.serialNumber)
    }

    nonisolated init?(model rawModel: String, serial rawSerial: String) {
        let compactModel = rawModel
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
        let model: String
        switch compactModel {
        case "BODY3": model = "BODY 3"
        case "BODY4": model = "BODY 4"
        default: return nil
        }

        let serial = rawSerial
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard serial.count >= 3, serial != "UNKNOWN" else { return nil }
        self.model = model
        self.serial = serial
    }

    nonisolated var storageKey: String { "\(model)|\(serial)" }
}

nonisolated struct LicenseAnnouncement: Codable, Identifiable, Hashable, Sendable {
    let id: Int64
    let title: String
    let body: String
    let severity: String
    let publishedAt: String?
    let expiresAt: String?

    private enum CodingKeys: String, CodingKey {
        case id, title, body, severity
        case publishedAt = "published_at"
        case expiresAt = "expires_at"
    }
}

nonisolated struct LicenseEntitlement: Codable, Equatable, Sendable {
    let active: Bool
    let licenseStatus: String
    let termKind: String
    let expiresAt: Date?
    let cameras: [LicenseCameraIdentity]
    let serverTime: Date
    let minimumAppVersion: String?
    let supportURL: URL?
    let announcements: [LicenseAnnouncement]

    private enum CodingKeys: String, CodingKey {
        case active, licenseStatus, termKind, expiresAt, cameras, camera
        case serverTime, minimumAppVersion, supportURL, announcements
    }

    nonisolated init(
        active: Bool,
        licenseStatus: String,
        termKind: String,
        expiresAt: Date?,
        cameras: [LicenseCameraIdentity],
        serverTime: Date,
        minimumAppVersion: String?,
        supportURL: URL?,
        announcements: [LicenseAnnouncement]
    ) {
        self.active = active
        self.licenseStatus = licenseStatus
        self.termKind = termKind
        self.expiresAt = expiresAt
        self.cameras = cameras
        self.serverTime = serverTime
        self.minimumAppVersion = minimumAppVersion
        self.supportURL = supportURL
        self.announcements = announcements
    }

    nonisolated init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        active = try values.decode(Bool.self, forKey: .active)
        licenseStatus = try values.decode(String.self, forKey: .licenseStatus)
        termKind = try values.decode(String.self, forKey: .termKind)
        expiresAt = try values.decodeIfPresent(Date.self, forKey: .expiresAt)
        serverTime = try values.decode(Date.self, forKey: .serverTime)
        minimumAppVersion = try values.decodeIfPresent(String.self, forKey: .minimumAppVersion)
        supportURL = try values.decodeIfPresent(URL.self, forKey: .supportURL)
        announcements = try values.decode([LicenseAnnouncement].self, forKey: .announcements)
        let decoded = try values.decodeIfPresent([LicenseCameraIdentity].self, forKey: .cameras)
            ?? values.decodeIfPresent(LicenseCameraIdentity.self, forKey: .camera).map { [$0] }
            ?? []
        guard !decoded.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .cameras,
                in: values,
                debugDescription: "A license entitlement requires at least one camera."
            )
        }
        cameras = decoded
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(active, forKey: .active)
        try values.encode(licenseStatus, forKey: .licenseStatus)
        try values.encode(termKind, forKey: .termKind)
        try values.encodeIfPresent(expiresAt, forKey: .expiresAt)
        try values.encode(cameras, forKey: .cameras)
        try values.encode(cameras[0], forKey: .camera)
        try values.encode(serverTime, forKey: .serverTime)
        try values.encodeIfPresent(minimumAppVersion, forKey: .minimumAppVersion)
        try values.encodeIfPresent(supportURL, forKey: .supportURL)
        try values.encode(announcements, forKey: .announcements)
    }
}

nonisolated struct LicenseGrant: Codable, Equatable, Sendable {
    let deviceToken: String
    let entitlement: LicenseEntitlement
    let lastVerifiedAt: Date
}

enum LicenseKeyFormat {
    nonisolated static func normalized(_ rawValue: String) -> String {
        let compact = rawValue.uppercased().filter { $0.isLetter || $0.isNumber }
        guard compact.hasPrefix("AXON"), compact.count == 19 else {
            return rawValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .uppercased()
                .replacingOccurrences(of: " ", with: "")
        }
        let suffix = compact.dropFirst(4)
        let firstEnd = suffix.index(suffix.startIndex, offsetBy: 5)
        let secondEnd = suffix.index(firstEnd, offsetBy: 5)
        return "AXON-\(suffix[..<firstEnd])-\(suffix[firstEnd..<secondEnd])-\(suffix[secondEnd...])"
    }

    nonisolated static func isValid(_ value: String) -> Bool {
        let normalized = normalized(value)
        let parts = normalized.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "AXON" else { return false }
        let alphabet = CharacterSet(charactersIn: "ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return parts.dropFirst().allSatisfy { part in
            part.count == 5 && part.unicodeScalars.allSatisfy(alphabet.contains)
        }
    }
}

enum LicenseVersion {
    nonisolated static func isOlder(_ current: String, than minimum: String) -> Bool {
        let lhs = numericComponents(current)
        let rhs = numericComponents(minimum)
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    nonisolated private static func numericComponents(_ value: String) -> [Int] {
        value.split(separator: ".").map { component in
            let digits = component.prefix { $0.isNumber }
            return Int(digits) ?? 0
        }
    }
}

private enum LicenseKeychainStore {
    private static let service = "com.axonview.license"
    private static let installationAccount = "installation-id"
    private static let grantAccount = "active-grant"
    private static let grantsAccount = "camera-grants"
    private static let signedOutGrantAccount = "signed-out-grant"

    static func installationID() throws -> String {
        if let data = read(account: installationAccount),
           let value = String(data: data, encoding: .utf8),
           value.count >= 16 {
            return value
        }
        let value = UUID().uuidString
        guard write(Data(value.utf8), account: installationAccount) else {
            throw LicenseServiceError.secureStorageUnavailable
        }
        return value
    }

    static func grant() -> LicenseGrant? {
        if let data = read(account: grantAccount),
           let grant = try? JSONDecoder().decode(LicenseGrant.self, from: data) {
            return grant
        }

        // Migrate the earlier per-camera format without forcing existing users
        // to activate again after updating through TestFlight.
        guard let data = read(account: grantsAccount),
              let grants = try? JSONDecoder().decode([String: LicenseGrant].self, from: data),
              let latest = grants.values.max(by: { $0.lastVerifiedAt < $1.lastVerifiedAt }) else {
            return nil
        }
        try? save(latest)
        return latest
    }

    static func save(_ grant: LicenseGrant) throws {
        let data = try JSONEncoder().encode(grant)
        guard write(data, account: grantAccount) else {
            throw LicenseServiceError.secureStorageUnavailable
        }
        delete(account: signedOutGrantAccount)
    }

    static func signOut(_ grant: LicenseGrant?) {
        if let grant,
           let data = try? JSONEncoder().encode(grant) {
            _ = write(data, account: signedOutGrantAccount)
        }
        delete(account: grantAccount)
        delete(account: grantsAccount)
    }

    static func reactivationToken() -> String? {
        guard let data = read(account: signedOutGrantAccount),
              let grant = try? JSONDecoder().decode(LicenseGrant.self, from: data) else {
            return nil
        }
        return grant.deviceToken
    }

    static func removeGrant() {
        delete(account: grantAccount)
        delete(account: grantsAccount)
        delete(account: signedOutGrantAccount)
    }

    private static func read(account: String) -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else {
            return nil
        }
        return result as? Data
    }

    @discardableResult
    private static func write(_ data: Data, account: String) -> Bool {
        let query = baseQuery(account: account)
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }

        var addition = query
        addition[kSecValueData as String] = data
        addition[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(addition as CFDictionary, nil) == errSecSuccess
    }

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private static func delete(account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }
}

enum LicenseServiceError: LocalizedError, Sendable {
    case configurationMissing
    case secureStorageUnavailable
    case invalidKey
    case invalidCameraIdentity
    case invalidResponse
    case server(status: Int, code: String)
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .configurationMissing:
            "App 尚未設定授權伺服器。"
        case .secureStorageUnavailable:
            "無法將裝置授權安全地儲存到 Keychain。"
        case .invalidKey:
            "請輸入完整且有效的授權序號。"
        case .invalidCameraIdentity:
            "攝影機沒有回傳可用的型號或序號，暫時無法綁定授權。"
        case .invalidResponse:
            "授權伺服器回傳了無法辨識的資料。"
        case let .server(_, code):
            switch code {
            case "LICENSE_NOT_FOUND": "找不到這組授權序號。"
            case "LICENSE_NOT_ACTIVE": "授權已到期、停用或撤銷。"
            case "DEVICE_ALREADY_BOUND": "授權已綁定其他 iPhone，請聯絡管理員解除綁定。"
            case "CAMERA_DOES_NOT_MATCH": "授權登記的攝影機型號或序號與目前設備不符。"
            case "DEVICE_TOKEN_INVALID": "裝置授權已失效，請重新輸入授權序號。"
            case "INVALID_LICENSE_KEY": "授權序號格式不正確。"
            case "INVALID_BINDING": "iPhone 或攝影機的綁定資料不正確。"
            default: "授權伺服器拒絕了這次要求（\(code)）。"
            }
        case .transport:
            "目前無法連線授權伺服器，請確認網路後再試一次。"
        }
    }
}

nonisolated private struct LicenseActivationRequest: Encodable, Sendable {
    let licenseKey: String
    let installationId: String
    let installationLabel: String
    let devicePublicKey: String?
    let appVersion: String
    let reactivationToken: String?
}

nonisolated private struct LicenseStatusRequest: Encodable, Sendable {
    let deviceToken: String
    let installationId: String
    let appVersion: String
}

nonisolated private struct LicenseActivationResponse: Decodable, Sendable {
    let deviceToken: String
    let entitlement: LicenseEntitlementResponse
}

nonisolated private struct LicenseStatusResponse: Decodable, Sendable {
    let entitlement: LicenseEntitlementResponse
}

nonisolated private struct LicenseEntitlementResponse: Decodable, Sendable {
    nonisolated struct Camera: Decodable, Sendable {
        let model: String
        let serial: String
    }

    let active: Bool
    let licenseStatus: String
    let termKind: String
    let expiresAt: String?
    let cameras: [Camera]?
    let camera: Camera?
    let serverTime: String
    let minimumAppVersion: String?
    let supportURL: String?
    let announcements: [LicenseAnnouncement]
}

nonisolated private struct LicenseAPIErrorEnvelope: Decodable, Sendable {
    nonisolated struct Payload: Decodable, Sendable {
        let code: String
    }
    let error: Payload
}

private actor LicenseAPIClient {
    private let baseURL: URL
    private let session: URLSession

    init(baseURL: URL) {
        self.baseURL = baseURL
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        session = URLSession(configuration: configuration)
    }

    func activate(_ body: LicenseActivationRequest) async throws -> LicenseActivationResponse {
        try await post(path: "api/v1/license/activate", body: body, as: LicenseActivationResponse.self)
    }

    func status(_ body: LicenseStatusRequest) async throws -> LicenseStatusResponse {
        try await post(path: "api/v1/license/status", body: body, as: LicenseStatusResponse.self)
    }

    private func post<Body: Encodable & Sendable, Response: Decodable & Sendable>(
        path: String,
        body: Body,
        as responseType: Response.Type
    ) async throws -> Response {
        let url = baseURL.appending(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw LicenseServiceError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw LicenseServiceError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let code = (try? JSONDecoder().decode(LicenseAPIErrorEnvelope.self, from: data))?.error.code
                ?? "HTTP_\(http.statusCode)"
            throw LicenseServiceError.server(status: http.statusCode, code: code)
        }
        do {
            return try JSONDecoder().decode(responseType, from: data)
        } catch {
            throw LicenseServiceError.invalidResponse
        }
    }
}

@MainActor
final class LicenseService: ObservableObject {
    nonisolated deinit {} // See AGENTS.md: isolated deinit crash before iOS 26.4

    enum AccessState: Equatable {
        case checking
        case activationRequired
        case active
        case activeOffline
        case updateRequired
        case unavailable
    }

    static let offlineGraceInterval: TimeInterval = 72 * 60 * 60

    @Published private(set) var accessState: AccessState = .checking
    @Published private(set) var entitlement: LicenseEntitlement?
    @Published private(set) var message: String?
    @Published private(set) var isBusy = false
    @Published var pendingAnnouncement: LicenseAnnouncement?

    private let client: LicenseAPIClient?
    private var currentGrant: LicenseGrant?
    private var requestID = UUID()
    private let seenAnnouncementsKey = "axon.seenAnnouncementIDs"

    var supportURL: URL? { entitlement?.supportURL }
    var hasAppAccess: Bool { accessState == .active || accessState == .activeOffline }

    init() {
        let configured = Bundle.main.object(forInfoDictionaryKey: "AxonLicenseAPIBaseURL") as? String
        if let configured,
           let url = URL(string: configured),
           url.scheme?.lowercased() == "https",
           url.host != nil {
            client = LicenseAPIClient(baseURL: url)
        } else {
            client = nil
        }
    }

    func bootstrap() async {
        guard let grant = LicenseKeychainStore.grant() else {
            currentGrant = nil
            entitlement = nil
            accessState = .activationRequired
            return
        }
        currentGrant = grant
        if canUseOffline(grant) {
            apply(grant: grant, offline: true)
        } else {
            accessState = .checking
        }
        await refreshCurrent()
    }

    func activate(licenseKey rawKey: String) async {
        guard !isBusy else { return }
        let key = LicenseKeyFormat.normalized(rawKey)
        guard LicenseKeyFormat.isValid(key) else {
            message = LicenseServiceError.invalidKey.localizedDescription
            return
        }
        guard let client else {
            message = LicenseServiceError.configurationMissing.localizedDescription
            return
        }

        requestID = UUID()
        let activationID = requestID
        isBusy = true
        message = nil
        defer { if requestID == activationID { isBusy = false } }

        do {
            let installationID = try LicenseKeychainStore.installationID()
            let response = try await client.activate(LicenseActivationRequest(
                licenseKey: key,
                installationId: installationID,
                installationLabel: UIDevice.current.name,
                devicePublicKey: nil,
                appVersion: Self.appVersion,
                reactivationToken: LicenseKeychainStore.reactivationToken()
            ))
            guard requestID == activationID else { return }
            let entitlement = try Self.makeEntitlement(from: response.entitlement)
            guard entitlement.active else { throw LicenseServiceError.invalidResponse }
            let grant = LicenseGrant(
                deviceToken: response.deviceToken,
                entitlement: entitlement,
                lastVerifiedAt: entitlement.serverTime
            )
            try LicenseKeychainStore.save(grant)
            currentGrant = grant
            apply(grant: grant, offline: false)
        } catch {
            guard requestID == activationID else { return }
            accessState = .activationRequired
            message = Self.localized(error)
        }
    }

    func refreshCurrent() async {
        guard let grant = currentGrant ?? LicenseKeychainStore.grant() else {
            accessState = .activationRequired
            return
        }
        await refresh(grant: grant)
    }

    func runPeriodicRefresh() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(30 * 60))
            guard !Task.isCancelled else { return }
            await refreshCurrent()
        }
    }

    func hasAccess(to device: CameraDevice?) -> Bool {
        guard let device,
              let identity = LicenseCameraIdentity(device: device),
              let cameras = entitlement?.cameras else { return false }
        return hasAppAccess && cameras.contains(identity)
    }

    func logout() {
        requestID = UUID()
        LicenseKeychainStore.signOut(currentGrant ?? LicenseKeychainStore.grant())
        currentGrant = nil
        entitlement = nil
        pendingAnnouncement = nil
        message = nil
        isBusy = false
        accessState = .activationRequired
    }

    func dismissAnnouncement() {
        guard let announcement = pendingAnnouncement else { return }
        var seen = Set(UserDefaults.standard.array(forKey: seenAnnouncementsKey) as? [Int64] ?? [])
        seen.insert(announcement.id)
        UserDefaults.standard.set(Array(seen), forKey: seenAnnouncementsKey)
        pendingAnnouncement = nil
    }

    var statusSummary: String {
        switch accessState {
        case .active:
            return expirySummary
        case .activeOffline:
            return "離線授權 · \(expirySummary)"
        case .updateRequired:
            return "需要更新 App"
        case .checking:
            return "正在驗證授權"
        case .activationRequired:
            return "尚未啟用"
        case .unavailable:
            return "授權暫時不可用"
        }
    }

    private var expirySummary: String {
        guard let entitlement else { return "已授權" }
        return Self.expirationSummary(for: entitlement)
    }

    static func expirationSummary(for entitlement: LicenseEntitlement, timeZone: TimeZone = .current) -> String {
        guard let expiry = entitlement.expiresAt else {
            return entitlement.termKind == "permanent" ? "永久授權" : "已授權"
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_TW")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy年M月d日 HH:mm"
        return "到期時間 \(formatter.string(from: expiry))"
    }

    private func refresh(grant: LicenseGrant) async {
        requestID = UUID()
        let refreshID = requestID
        currentGrant = grant
        guard let client else {
            handleOffline(grant: grant, requestID: refreshID)
            return
        }

        do {
            let installationID = try LicenseKeychainStore.installationID()
            let response = try await client.status(LicenseStatusRequest(
                deviceToken: grant.deviceToken,
                installationId: installationID,
                appVersion: Self.appVersion
            ))
            guard requestID == refreshID else { return }
            let entitlement = try Self.makeEntitlement(from: response.entitlement)
            guard entitlement.active else { throw LicenseServiceError.invalidResponse }
            let refreshed = LicenseGrant(
                deviceToken: grant.deviceToken,
                entitlement: entitlement,
                lastVerifiedAt: entitlement.serverTime
            )
            try LicenseKeychainStore.save(refreshed)
            currentGrant = refreshed
            message = nil
            apply(grant: refreshed, offline: false)
        } catch let error as LicenseServiceError {
            guard requestID == refreshID else { return }
            switch error {
            case let .server(status, code) where status == 401 || code == "LICENSE_NOT_ACTIVE":
                LicenseKeychainStore.removeGrant()
                currentGrant = nil
                entitlement = nil
                accessState = .activationRequired
                message = error.localizedDescription
            default:
                handleOffline(grant: grant, requestID: refreshID)
            }
        } catch {
            handleOffline(grant: grant, requestID: refreshID)
        }
    }

    private func handleOffline(grant: LicenseGrant, requestID: UUID) {
        guard self.requestID == requestID else { return }
        currentGrant = grant
        entitlement = grant.entitlement
        if canUseOffline(grant) {
            apply(grant: grant, offline: true)
            message = "目前無法連線授權伺服器，已使用最近驗證的離線授權。"
        } else {
            accessState = .unavailable
            message = "離線授權已超過 72 小時，請連上可使用網際網路的網路後再試一次。"
        }
    }

    private func canUseOffline(_ grant: LicenseGrant) -> Bool {
        let graceDeadline = grant.lastVerifiedAt.addingTimeInterval(Self.offlineGraceInterval)
        let hasNotExpired = grant.entitlement.expiresAt.map { Date() < $0 } ?? true
        return Date() <= graceDeadline && hasNotExpired
    }

    private func apply(grant: LicenseGrant, offline: Bool) {
        entitlement = grant.entitlement
        let hasExpired = grant.entitlement.expiresAt.map { Date() >= $0 } ?? false
        guard grant.entitlement.active, !hasExpired else {
            accessState = .activationRequired
            message = "授權已到期，請聯絡管理員延長期限。"
            return
        }
        if let minimum = grant.entitlement.minimumAppVersion,
           LicenseVersion.isOlder(Self.appVersion, than: minimum) {
            accessState = .updateRequired
            message = "目前版本為 \(Self.appVersion)，請透過 TestFlight 更新至 \(minimum) 或更新版本。"
            return
        }
        accessState = offline ? .activeOffline : .active
        presentAnnouncementIfNeeded(from: grant.entitlement.announcements)
    }

    private func presentAnnouncementIfNeeded(from announcements: [LicenseAnnouncement]) {
        guard pendingAnnouncement == nil else { return }
        let seen = Set(UserDefaults.standard.array(forKey: seenAnnouncementsKey) as? [Int64] ?? [])
        pendingAnnouncement = announcements.first { !seen.contains($0.id) }
    }

    private static func makeEntitlement(from response: LicenseEntitlementResponse) throws -> LicenseEntitlement {
        guard let serverTime = parseDate(response.serverTime) else {
            throw LicenseServiceError.invalidResponse
        }
        let expiresAt: Date?
        if let rawExpiry = response.expiresAt {
            guard let parsed = parseDate(rawExpiry) else { throw LicenseServiceError.invalidResponse }
            expiresAt = parsed
        } else {
            expiresAt = nil
        }
        let responseCameras = response.cameras ?? response.camera.map { [$0] } ?? []
        let cameras = responseCameras.compactMap {
            LicenseCameraIdentity(model: $0.model, serial: $0.serial)
        }
        guard !cameras.isEmpty, cameras.count == responseCameras.count else {
            throw LicenseServiceError.invalidResponse
        }
        let supportURL = response.supportURL.flatMap { value -> URL? in
            guard let url = URL(string: value), url.scheme?.lowercased() == "https" else { return nil }
            return url
        }
        return LicenseEntitlement(
            active: response.active,
            licenseStatus: response.licenseStatus,
            termKind: response.termKind,
            expiresAt: expiresAt,
            cameras: Array(Set(cameras)).sorted {
                ($0.model, $0.serial) < ($1.model, $1.serial)
            },
            serverTime: serverTime,
            minimumAppVersion: response.minimumAppVersion,
            supportURL: supportURL,
            announcements: response.announcements
        )
    }

    private static func parseDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    private static func localized(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "授權驗證失敗，請稍後再試一次。"
    }

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
}
