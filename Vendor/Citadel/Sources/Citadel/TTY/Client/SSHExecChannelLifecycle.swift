import NIOCore

/// Keep command failures distinct from a peer winning the channel-close race.
enum SSHExecChannelLifecycle {
    static func run(
        perform: () async throws -> Void,
        close: () async throws -> Void
    ) async throws {
        do {
            try await perform()
        } catch {
            // Cleanup must not replace a read/write error, remote exit status,
            // or cancellation with an unrelated error from a second close.
            try? await close()
            throw error
        }

        do {
            try await close()
        } catch let error as ChannelError where error == .alreadyClosed {
            // A completed command commonly arrives with a server-side CLOSE.
            // Only this idempotent cleanup condition is safe to ignore.
        }
    }
}
