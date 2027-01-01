import SwiftUI
import WatchConnectivity
import WatchKit

@main
struct EvidenceWatchApp: App {
    @StateObject private var preview = WatchPreviewModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            WatchPreviewView(preview: preview)
                .onAppear { preview.activate() }
                .task(id: scenePhase == .active && preview.isPlaying) {
                    // A lowered wrist or a stopped preview sends nothing, so
                    // the iPhone's 3 second decode lease ends by itself.
                    guard scenePhase == .active, preview.isPlaying else {
                        preview.clear()
                        return
                    }
                    await preview.run()
                }
        }
    }
}

private struct WatchPreviewView: View {
    @ObservedObject var preview: WatchPreviewModel

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    if let image = preview.image,
                       timeline.date.timeIntervalSince(preview.frameAt) < WatchPreviewModel.maximumAge {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(alignment: .topLeading) { liveBadge }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("攝影機即時預覽")
                            .accessibilityAddTraits(.isImage)
                    } else {
                        placeholder
                    }
                }
                Button {
                    preview.togglePlaying()
                } label: {
                    Label(preview.isPlaying ? "停止觀看" : "開始觀看",
                          systemImage: preview.isPlaying ? "stop.fill" : "play.fill")
                }
                .tint(.yellow)
            }
        }
    }

    private var liveBadge: some View {
        HStack(spacing: 4) {
            Circle().fill(.red).frame(width: 6, height: 6)
            Text("即時").font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.black.opacity(0.6), in: Capsule())
        .padding(6)
    }

    private var placeholder: some View {
        VStack(spacing: 8) {
            if preview.isPlaying && preview.isWaiting {
                ProgressView().frame(height: 28)
            } else {
                Image(systemName: preview.isPlaying ? "iphone" : "pause.circle")
                    .font(.title2)
                    .accessibilityHidden(true)
            }
            Text(preview.image == nil ? preview.status : "畫面已中斷，正在重新連線…")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, minHeight: 110)
    }
}

@MainActor
final class WatchPreviewModel: NSObject, ObservableObject, WCSessionDelegate {
    /// Evidence video must never look live when it is not.
    static let maximumAge: TimeInterval = 3

    @Published private(set) var isPlaying = true
    @Published private(set) var image: UIImage?
    @Published private(set) var status = "正在連接 iPhone…"
    /// True when nothing is asked of the user except to wait a moment.
    @Published private(set) var isWaiting = true
    private(set) var frameAt = Date.distantPast
    private var frameID: Int?
    private var generation = 0

    func activate() {
        guard WCSession.isSupported() else {
            show("此裝置不支援 iPhone 預覽", waiting: false)
            return
        }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func togglePlaying() {
        isPlaying.toggle()
        clear()
    }

    func clear() {
        generation += 1 // Ignore any reply that is still on its way.
        show(isPlaying ? "等待 iPhone 即時畫面…" : "已停止觀看", waiting: isPlaying)
    }

    /// One request at a time. The iPhone holds a request until it has a new
    /// picture, so a healthy stream needs no polling interval.
    func run() async {
        while !Task.isCancelled {
            let pause = await requestFrame()
            do { try await Task.sleep(nanoseconds: pause) } catch { return }
        }
    }

    /// Returns how long to wait before the next request, in nanoseconds.
    private func requestFrame() async -> UInt64 {
        let session = WCSession.default
        guard session.activationState == .activated else {
            show("正在連接 iPhone…", waiting: true)
            return 500_000_000
        }
        guard session.isReachable else {
            show("請在配對的 iPhone 開啟 Evidence VIDEO", waiting: false)
            return 1_000_000_000
        }
        let current = generation
        let sentAt = Date()
        let reply = await WatchPreviewReply.request(after: image == nil ? nil : frameID, from: session)
        guard !Task.isCancelled, current == generation else { return 250_000_000 }

        switch reply {
        case .frame(let data, let id, let age, let held):
            // Count the time spent in transit as part of the picture's age.
            let transit = max(0, Date().timeIntervalSince(sentAt) - held)
            let total = age + transit
            guard total < Self.maximumAge, let picture = UIImage(data: data) else {
                show("連線較慢，正在等待最新畫面…", waiting: true)
                return 250_000_000
            }
            frameAt = Date().addingTimeInterval(-total)
            frameID = id
            image = picture
            isWaiting = true
            status = "等待最新畫面…"
            return 100_000_000
        case .unchanged:
            return 100_000_000 // The view hides the picture once it is too old.
        case .status(let message):
            show(message, waiting: false)
            return 750_000_000
        case .failed:
            show("iPhone 暫時無法連線，正在重試", waiting: true)
            return 1_000_000_000
        case .timedOut:
            show("iPhone 回應逾時，正在重試", waiting: true)
            return 500_000_000
        }
    }

    private func show(_ message: String, waiting: Bool) {
        // Avoid redrawing for an unchanged status on every retry.
        if image != nil { image = nil }
        if status != message { status = message }
        if isWaiting != waiting { isWaiting = waiting }
        frameID = nil
        frameAt = .distantPast
    }

    nonisolated func session(_ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {}
}

private enum WatchPreviewReply: Sendable {
    case frame(Data, id: Int?, age: TimeInterval, held: TimeInterval)
    case unchanged
    case status(String)
    case failed
    case timedOut

    private static let maximumBytes = 48 * 1024

    /// Always finishes: with the reply, an error, or after 5 seconds.
    nonisolated static func request(after frameID: Int?, from session: WCSession) async -> WatchPreviewReply {
        await withCheckedContinuation { continuation in
            let once = WatchReplyOnce(continuation)
            var message: [String: Any] = ["preview": 1]
            if let frameID { message["after"] = frameID }
            session.sendMessage(message, replyHandler: { @Sendable reply in
                once.finish(WatchPreviewReply(reply))
            }, errorHandler: { @Sendable _ in
                once.finish(.failed)
            })
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                once.finish(.timedOut)
            }
        }
    }

    private nonisolated init(_ reply: [String: Any]) {
        if reply["unchanged"] as? Bool == true {
            self = .unchanged
        } else if let data = reply["jpeg"] as? Data, !data.isEmpty, data.count <= Self.maximumBytes {
            // An iPhone App that has not been updated sends only "capturedAt".
            let age = reply["age"] as? Double
                ?? (reply["capturedAt"] as? Double).map { Date().timeIntervalSince1970 - $0 }
                ?? .infinity
            let held = reply["held"] as? Double ?? 0
            self = .frame(data, id: reply["id"] as? Int,
                          age: age.isFinite ? max(0, age) : .infinity,
                          held: held.isFinite ? max(0, held) : 0)
        } else {
            self = .status(reply["status"] as? String ?? "等待最新畫面…")
        }
    }
}

/// The reply, error and timeout arrive on different queues; the first wins.
private final class WatchReplyOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<WatchPreviewReply, Never>?

    init(_ continuation: CheckedContinuation<WatchPreviewReply, Never>) {
        self.continuation = continuation
    }

    func finish(_ reply: WatchPreviewReply) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: reply)
    }
}
