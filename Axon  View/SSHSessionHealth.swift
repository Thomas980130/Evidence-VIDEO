import Citadel
import Darwin
import Foundation

/// What can be known about an SSH session without sending anything to the
/// camera. A TCP connection survives neither the loss of its local address
/// (Wi-Fi switched off, another network joined) nor a closed socket, but iOS
/// reports neither of them to the UI on its own.
nonisolated enum SSHLinkStatus: Equatable, Sendable {
    case noSession
    case closed
    case addressLost
    case open

    static func evaluate(
        isActive: Bool,
        localAddress: String?,
        interfaceAddresses: Set<String>
    ) -> SSHLinkStatus {
        guard isActive else { return .closed }
        guard let localAddress else { return .open }
        return interfaceAddresses.contains(SSHLocalAddresses.normalized(localAddress)) ? .open : .addressLost
    }

    static func current(for client: SSHClient?) -> SSHLinkStatus {
        guard let client else { return .noSession }
        return evaluate(
            isActive: client.isConnected,
            localAddress: client.localIPAddress,
            interfaceAddresses: SSHLocalAddresses.current()
        )
    }
}

/// Result of one check, and how many consecutive checks must agree before the
/// session is given up. A closed socket is final; a camera may restart its
/// access point for several seconds while the TCP connection survives.
nonisolated enum SSHSessionVerdict: Equatable, Sendable {
    case usable
    case closed
    case unresponsive
    case networkMissing

    func isLost(afterChecks checks: Int, networkGrace: Int) -> Bool {
        switch self {
        case .usable: false
        case .closed: true
        case .unresponsive: checks >= 2
        case .networkMissing: checks >= networkGrace
        }
    }
}

nonisolated enum SSHLocalAddresses {
    static func normalized(_ address: String) -> String {
        String(address.split(separator: "%", maxSplits: 1).first ?? "").lowercased()
    }

    static func current() -> Set<String> {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(pointer) }

        var result = Set<String>()
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard Int32(item.pointee.ifa_flags) & IFF_UP != 0,
                  let address = item.pointee.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                address, socklen_t(address.pointee.sa_len),
                &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
            ) == 0 else { continue }
            result.insert(normalized(String(cString: host)))
        }
        return result
    }
}

/// Bounds a remote step whose SSH channel may never answer. A task group would
/// still wait for the stuck child when leaving scope, so the work is
/// unstructured: on timeout the caller continues and must close the client,
/// which makes the abandoned step finish with an error.
nonisolated enum SSHDeadline {
    static func value<T: Sendable>(
        seconds: Double,
        _ operation: @escaping @Sendable () async -> T
    ) async -> T? {
        let gate = SSHDeadlineGate<T>()
        return await withCheckedContinuation { continuation in
            gate.install(continuation)
            let work = Task { gate.finish(await operation()) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                gate.finish(nil)
                work.cancel()
            }
        }
    }

    /// Any reply, including a refused channel, proves the camera is reachable.
    /// Only silence or a dropped transport means the session is gone.
    static func answers(_ client: SSHClient, within seconds: Double) async -> Bool {
        guard SSHLinkStatus.current(for: client) == .open else { return false }
        let answered = await value(seconds: seconds) {
            _ = try? await client.executeCommand("true", maxResponseSize: 1_024, mergeStreams: true)
            return true
        }
        return answered == true && SSHLinkStatus.current(for: client) == .open
    }

    static func close(_ client: SSHClient?) async {
        guard let client else { return }
        _ = await value(seconds: 2) {
            try? await client.close()
            return true
        }
    }
}

private nonisolated final class SSHDeadlineGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?

    func install(_ continuation: CheckedContinuation<T?, Never>) {
        lock.lock()
        defer { lock.unlock() }
        self.continuation = continuation
    }

    func finish(_ value: T?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
