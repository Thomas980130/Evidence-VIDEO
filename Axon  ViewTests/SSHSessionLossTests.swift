import CryptoKit
import Foundation
import NIO
import Testing
@testable import NIOSSH
@testable import Citadel
@testable import EvidenceVideo

/// Reproduces "Wi-Fi switched off right after connecting": the TCP connection
/// stays open on the iPhone side, but no byte passes in either direction.
@Suite(.serialized) struct SSHSessionLossTests {
    @Test func linkStatusFollowsSocketAndLocalAddress() {
        func status(_ active: Bool, _ address: String?, _ interfaces: Set<String>) -> SSHLinkStatus {
            SSHLinkStatus.evaluate(isActive: active, localAddress: address, interfaceAddresses: interfaces)
        }
        #expect(status(true, "192.168.0.5", ["192.168.0.5"]) == .open)
        #expect(status(true, "192.168.0.5", ["10.0.0.2"]) == .addressLost)
        #expect(status(true, "fe80::1%en0", ["fe80::1"]) == .open)
        #expect(status(true, nil, []) == .open)
        #expect(status(false, "192.168.0.5", ["192.168.0.5"]) == .closed)
        #expect(SSHLinkStatus.current(for: nil) == .noSession)
        #expect(SSHLocalAddresses.current().contains("127.0.0.1"))
    }

    @Test func shortInterruptionIsNotALostSession() {
        #expect(!SSHSessionVerdict.usable.isLost(afterChecks: 99, networkGrace: 8))
        #expect(SSHSessionVerdict.closed.isLost(afterChecks: 1, networkGrace: 8))
        #expect(!SSHSessionVerdict.unresponsive.isLost(afterChecks: 1, networkGrace: 8))
        #expect(SSHSessionVerdict.unresponsive.isLost(afterChecks: 2, networkGrace: 8))
        #expect(!SSHSessionVerdict.networkMissing.isLost(afterChecks: 7, networkGrace: 8))
        #expect(SSHSessionVerdict.networkMissing.isLost(afterChecks: 8, networkGrace: 8))
    }

    @Test func deadlineReturnsWithoutWaitingForStuckWork() async {
        let clock = ContinuousClock()
        let start = clock.now
        let result = await SSHDeadline.value(seconds: 0.2) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) { continuation.resume(returning: true) }
            }
        }
        #expect(result == nil)
        #expect(clock.now - start < .seconds(2))
        #expect(await SSHDeadline.value(seconds: 5) { 7 } == 7)
    }

    @Test func body3ReconnectsAfterSilentWiFiLoss() async throws {
        let camera = try await FakeCamera.start()
        let transport = Body3SSHTransport()
        let endpoint = Body3Endpoint(host: "127.0.0.1", port: camera.port, trustedHostKey: camera.hostKey)
        _ = try await transport.connect(endpoint: endpoint, username: "tester", password: "test-only")
        #expect(await transport.sessionAnswers())

        camera.setFrozen(true)
        // The socket still looks open, so only the bounded check can tell.
        #expect(await transport.linkStatus() == .open)
        let clock = ContinuousClock()
        let start = clock.now
        await transport.disconnect()
        #expect(clock.now - start < .seconds(9))

        camera.setFrozen(false)
        _ = try await transport.connect(endpoint: endpoint, username: "tester", password: "test-only")
        #expect(await transport.sessionAnswers())
        await transport.abandonSession()
        #expect(await transport.linkStatus() == .noSession)
        try await camera.stop()
    }

    /// Unsigned test hosts have no Keychain access, which connecting requires.
    @MainActor @Test(.enabled(if: SSHCredentialStore.savePassword(SSHCredentialStore.password())))
    func appOffersReconnectAfterReturningToADeadSession() async throws {
        let savedPassword = SSHCredentialStore.password()
        let camera = try await FakeCamera.start()
        let service = DeviceConnectionService(sshPort: camera.port)
        func wait(_ seconds: Double, until condition: () -> Bool) async throws -> Bool {
            for _ in 0..<Int(seconds * 10) {
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(100))
            }
            return condition()
        }

        service.connectSSH(
            modelName: "BODY 3", host: "127.0.0.1",
            credentials: SSHCredentials(username: "tester", password: "test-only")
        )
        try #require(try await wait(10) { service.pendingHostKey != nil })
        service.approvePendingHostKey()
        try #require(try await wait(10) { service.isConnected })

        service.sceneDidEnterBackground()
        camera.setFrozen(true)
        service.sceneDidBecomeActive()
        #expect(try await wait(16) { service.state == .disconnected })
        #expect(service.lostDevice?.modelName == "BODY 3")
        #expect(service.connectedDevice == nil)

        camera.setFrozen(false)
        service.reconnectLostDevice()
        try #require(try await wait(10) { service.pendingHostKey != nil })
        service.approvePendingHostKey()
        #expect(try await wait(10) { service.isConnected })
        #expect(service.lostDevice == nil)

        service.sceneDidEnterBackground()
        service.sceneDidBecomeActive()
        try await Task.sleep(for: .seconds(3))
        #expect(service.isConnected)

        if let saved = service.savedDevices.first(where: { $0.serialNumber == "X0000TEST" }) { service.forget(saved) }
        service.disconnect()
        _ = SSHCredentialStore.savePassword(savedPassword)
        try await camera.stop()
    }

    @Test func body4ReconnectsAfterSilentWiFiLoss() async throws {
        let camera = try await FakeCamera.start()
        let transport = Body4SSHTransport()
        let endpoint = Body4Endpoint(host: "127.0.0.1", port: camera.port, trustedHostKey: camera.hostKey)
        _ = try await transport.connect(endpoint: endpoint, username: "tester", password: "test-only")
        camera.setFrozen(true)
        let clock = ContinuousClock()
        let start = clock.now
        await transport.disconnect()
        #expect(clock.now - start < .seconds(9))
        camera.setFrozen(false)
        _ = try await transport.connect(endpoint: endpoint, username: "tester", password: "test-only")
        #expect(await transport.sessionAnswers())
        await transport.abandonSession()
        try await camera.stop()
    }

    private func connectClient(to camera: FakeCamera) async throws -> SSHClient {
        // Accepting any key is limited to this in-process test server.
        try await SSHClient.connect(
            host: "127.0.0.1", port: camera.port,
            authenticationMethod: .passwordBased(username: "tester", password: "test-only"),
            hostKeyValidator: .acceptAnything(), reconnect: .never
        )
    }

    /// Stopping Body 4 live view closes a channel that is still receiving.
    /// swift-nio-ssh 0.3.6 aborted the whole App here.
    @Test func stoppingABusyStreamDoesNotAbortTheApp() async throws {
        let camera = try await FakeCamera.start()
        let client = try await connectClient(to: camera)
        for round in 1...40 {
            var received = 0
            try await client.withExec("FLOOD") { inbound, _ in
                for try await output in inbound {
                    if case .stdout(let bytes) = output { received += bytes.readableBytes }
                    if received > round * 20_000 { return }
                }
            }
            #expect(received > round * 20_000)
        }
        #expect(String(buffer: try await client.executeCommand("identity")).contains("AXON_DEVICE"))
        try await client.close()
        try await camera.stop()
    }

    /// Commands issued while SSH renews its keys used to be dropped, which
    /// left large downloads and "stop" waiting forever.
    @Test func commandsSurviveSSHKeyRenewal() async throws {
        let camera = try await FakeCamera.start()
        let client = try await connectClient(to: camera)
        for _ in 0..<5 {
            let handler = client.session.sshHandler
            try await client.eventLoop.submit { try handler.value._rekey() }.get()
            let answer = await SSHDeadline.value(seconds: 5) {
                (try? await client.executeCommand("identity")).map { String(buffer: $0) } ?? "failed"
            }
            #expect(answer?.contains("AXON_DEVICE") == true)
        }
        try await client.close()
        try await camera.stop()
    }

    /// Verifying a recording must not keep the whole file in memory.
    @Test func verifyingALargeRecordingUsesLittleMemory() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 600 * 1024 * 1024)
        try handle.close()

        let before = Self.memoryMegabytes()
        let peak = FrozenFlag()
        let sampler = Task.detached {
            while !Task.isCancelled {
                if Self.memoryMegabytes() > before + 200 { peak.set(true) }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let digest = try await Task.detached { try AxonFileDigest.sha256(of: url) }.value
        sampler.cancel()
        #expect(digest.count == 64)
        #expect(!peak.isSet)
    }

    private nonisolated static func memoryMegabytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return Int(info.phys_footprint) / 1_048_576
    }

    @Test func progressIsThrottledButCompletionIsAlwaysReported() {
        let start = Date()
        func progress(_ bytes: Int64, _ seconds: Double) -> AxonTransferProgress {
            AxonTransferProgress(bytesTransferred: bytes, totalBytes: 100, startedAt: start, updatedAt: start + seconds)
        }
        var throttle = AxonProgressThrottle()
        let updates = [progress(1, 0), progress(2, 0.05), progress(3, 0.25), progress(100, 0.26)]
        let reported = updates.map { throttle.shouldReport($0) }
        #expect(reported == [true, false, true, true])
    }
}

/// An SSH server behind a TCP relay that can silently stop relaying.
private nonisolated final class FakeCamera: @unchecked Sendable {
    let port: Int
    let hostKey: String
    private let server: SSHServer
    private let relay: Channel
    private let frozen: FrozenFlag

    private init(port: Int, hostKey: String, server: SSHServer, relay: Channel, frozen: FrozenFlag) {
        self.port = port
        self.hostKey = hostKey
        self.server = server
        self.relay = relay
        self.frozen = frozen
    }

    static func start() async throws -> FakeCamera {
        let key = NIOSSHPrivateKey(p256Key: .init())
        let serverPort = Int.random(in: 20_000...45_000)
        let server = try await SSHServer.host(
            host: "127.0.0.1", port: serverPort, hostKeys: [key], authenticationDelegate: AcceptPassword()
        )
        server.enableExec(withDelegate: IdentityExec())
        let frozen = FrozenFlag()
        let relay = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { inbound in
                ClientBootstrap(group: inbound.eventLoop).connect(host: "127.0.0.1", port: serverPort).flatMap { outbound in
                    outbound.pipeline.addHandler(RelayHandler(peer: inbound, frozen: frozen)).flatMap {
                        inbound.pipeline.addHandler(RelayHandler(peer: outbound, frozen: frozen))
                    }
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        return FakeCamera(
            port: relay.localAddress?.port ?? 0,
            hostKey: String(openSSHPublicKey: key.publicKey),
            server: server, relay: relay, frozen: frozen
        )
    }

    func setFrozen(_ value: Bool) { frozen.set(value) }

    func stop() async throws {
        try await relay.close()
        try await server.close()
    }
}

private nonisolated final class FrozenFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
}

private nonisolated final class RelayHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let peer: Channel
    private let frozen: FrozenFlag
    private var lostBytes = false

    init(peer: Channel, frozen: FrozenFlag) {
        self.peer = peer
        self.frozen = frozen
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // A connection that lost bytes never recovers; new ones still work.
        if frozen.isSet { lostBytes = true }
        guard !lostBytes else { return }
        peer.writeAndFlush(unwrapInboundIn(data), promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        peer.close(promise: nil)
    }
}

private nonisolated struct AcceptPassword: NIOSSHServerUserAuthenticationDelegate {
    let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .password
    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        responsePromise.succeed(.success)
    }
}

private nonisolated final class IdentityExec: ExecDelegate, @unchecked Sendable {
    struct Context: ExecCommandContext {
        func terminate() async throws {}
    }
    func setEnvironmentValue(_ value: String, forKey key: String) async throws {}
    func start(command: String, outputHandler: ExecOutputHandler) async throws -> ExecCommandContext {
        DispatchQueue.global().async {
            let output = outputHandler.stdoutPipe.fileHandleForWriting
            if command == "FLOOD" {
                // The reader closes early; that must not raise SIGPIPE here.
                _ = fcntl(output.fileDescriptor, F_SETNOSIGPIPE, 1)
                let block = Data(count: 64 * 1024)
                for _ in 0..<40 { guard (try? output.write(contentsOf: block)) != nil else { break } }
                try? output.close()
                outputHandler.succeed(exitCode: 0)
                return
            }
            output.write(Data("HOSTNAME|X0000TEST\nSERIAL|X0000TEST\nAXON_DEVICE\n".utf8))
            try? output.close()
            Thread.sleep(forTimeInterval: 0.2)
            outputHandler.succeed(exitCode: 0)
        }
        return Context()
    }
}
