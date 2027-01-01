import CoreImage
import Foundation
import ImageIO
import VideoToolbox
import WatchConnectivity

/// Queue-confined decoder/cache. No SSH credentials, keys, or video files
/// cross WatchConnectivity; only a small, requested, in-memory preview does.
nonisolated final class EvidenceWatchRelay: NSObject, WCSessionDelegate, @unchecked Sendable {
    static let shared = EvidenceWatchRelay()
    private let queue = DispatchQueue(label: "top.hnnteam.evidencevideo.watch-preview", qos: .utility)
    private let gate = NSLock()
    private var pending = 0                 // protected by gate
    private var cache = EvidenceWatchPreviewCache() // remaining state belongs to queue
    private var decoder: VTDecompressionSession?
    private var format: CMFormatDescription?
    private var lastEncodeAt = Date.distantPast
    private var encoder: EvidenceWatchFrameEncoder?
    private var lastKeyframeAt = Date.distantPast
    private var waiter: Waiter?

    /// Holding a request until the next picture removes polling delay and
    /// avoids resending an identical JPEG. Must stay below the 3 second lease.
    static let maximumHold: TimeInterval = 2

    private struct Waiter {
        let id = UUID()
        let frameID: Int?
        let since: Date
        let reply: ([String: Any]) -> Void
    }

    func requestPreview(after frameID: Int? = nil) async -> [String: Any] {
        await withCheckedContinuation { continuation in
            queue.async {
                self.answer(after: frameID) { continuation.resume(returning: $0) }
            }
        }
    }

    /// Runs on queue. Every request is answered exactly once.
    private func answer(after frameID: Int?, reply: @escaping ([String: Any]) -> Void) {
        releaseWaiter()
        let now = Date()
        let immediate = cache.request(at: now, after: frameID)
        let isStreaming = now.timeIntervalSince(lastKeyframeAt) < 5
        guard immediate["jpeg"] == nil, cache.isAllowed, isStreaming else {
            reply(immediate)
            return
        }
        let waiting = Waiter(frameID: frameID, since: now, reply: reply)
        waiter = waiting
        queue.asyncAfter(deadline: .now() + Self.maximumHold) { [weak self] in
            guard let self, self.waiter?.id == waiting.id else { return }
            self.releaseWaiter()
        }
    }

    /// Runs on queue. Does not extend the lease; only a new request does.
    private func releaseWaiter() {
        guard let waiting = waiter else { return }
        waiter = nil
        let now = Date()
        var message = cache.reply(at: now, after: waiting.frameID)
        message["held"] = now.timeIntervalSince(waiting.since)
        waiting.reply(message)
    }

    /// Explains a missing Watch picture without guessing. Call on demand only.
    func companionProblem() -> String? {
        guard WCSession.isSupported() else { return "此裝置不支援 Apple Watch。" }
        let session = WCSession.default
        guard session.activationState == .activated else { return nil }
        if !session.isPaired { return "目前沒有配對的 Apple Watch。" }
        if !session.isWatchAppInstalled { return "配對手錶尚未安裝 Evidence VIDEO。" }
        return nil
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func setAllowed(_ value: Bool, deniedStatus: String? = nil) {
        queue.async {
            self.cache.setAllowed(value, deniedStatus: deniedStatus)
            if !value {
                self.clearDecoder()
                self.releaseWaiter()
            }
        }
    }

    func resetStream() {
        queue.async {
            self.lastKeyframeAt = .distantPast
            self.clearDecoder()
            self.releaseWaiter()
        }
    }

    func offer(_ sample: CMSampleBuffer, isKeyframe: Bool) {
        // Decode only independently decodable IDRs for the small Watch preview.
        // This avoids running a second full-frame-rate decoder on the iPhone.
        guard isKeyframe else { return }
        // Keep independent sample metadata: another AVFoundation consumer may
        // invalidate its sample after enqueue. The owned AVCC block is shared.
        var copied: CMSampleBuffer?
        guard CMSampleBufferCreateCopy(allocator: kCFAllocatorDefault,
            sampleBuffer: sample, sampleBufferOut: &copied) == noErr,
              let copied else { return }
        let input = WatchCompressedSample(buffer: copied, isKeyframe: isKeyframe)
        gate.lock()
        guard pending < 1 else {
            gate.unlock()
            return
        }
        pending += 1
        gate.unlock()
        queue.async {
            defer {
                self.gate.lock()
                self.pending -= 1
                self.gate.unlock()
            }
            let now = Date()
            self.lastKeyframeAt = now
            guard self.cache.wantsFrames(at: now) else {
                if self.decoder != nil { self.clearDecoder() }
                return
            }
            self.decode(input.buffer, isKeyframe: input.isKeyframe)
        }
    }

    private func clearDecoder() {
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        decoder = nil
        format = nil
        encoder = nil
        cache.clearFrame()
        lastEncodeAt = .distantPast
    }

    private func decode(_ sample: CMSampleBuffer, isKeyframe: Bool) {
        guard let inputFormat = CMSampleBufferGetFormatDescription(sample) else {
            cache.fail("iPhone 尚未取得影格格式")
            return
        }
        if let format, !CMFormatDescriptionEqual(format, otherFormatDescription: inputFormat) {
            clearDecoder()
        }
        if decoder == nil {
            guard isKeyframe else { return }
            let dimensions = CMVideoFormatDescriptionGetDimensions(inputFormat)
            guard dimensions.width > 0, dimensions.height > 0,
                  dimensions.width <= 4096, dimensions.height <= 2160 else {
                cache.fail("此影格尺寸不支援手錶預覽")
                return
            }
            var created: VTDecompressionSession?
            let status = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault, formatDescription: inputFormat,
                decoderSpecification: nil,
                imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey:
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] as CFDictionary,
                outputCallback: nil, decompressionSessionOut: &created
            )
            guard status == noErr, let created else {
                cache.fail("無法建立手錶預覽解碼器（\(status)）")
                return
            }
            decoder = created
            format = inputFormat
            VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
        guard let decoder else { return }
        // No asynchronous flags: callback completes on this queue before the
        // call returns, and the CMSampleBuffer owns its copied AVCC storage.
        let result = WatchSynchronousDecodeResult()
        let status = VTDecompressionSessionDecodeFrame(
            decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil
        ) { status, _, image, _, _ in
            result.status = status
            result.image = image
        }
        guard status == noErr, result.status == noErr else {
            clearDecoder()
            cache.fail("iPhone 正在恢復預覽（\(status == noErr ? result.status : status)）")
            return
        }
        guard let output = result.image else {
            cache.fail("正在等待可顯示的關鍵影格")
            return
        }
        guard Date().timeIntervalSince(lastEncodeAt) >= 0.65 else { return }
        lastEncodeAt = Date()
        if encoder == nil { encoder = EvidenceWatchFrameEncoder() }
        guard let data = encoder?.encode(output) else {
            cache.fail("iPhone 無法建立預覽圖片")
            return
        }
        cache.store(data, at: Date())
        releaseWaiter()
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                 replyHandler: @escaping ([String: Any]) -> Void) {
        guard message["preview"] as? Int == 1 else {
            replyHandler(["status": "不支援的請求"])
            return
        }
        let frameID = message["after"] as? Int
        queue.async { self.answer(after: frameID, reply: replyHandler) }
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {}
    func sessionDidBecomeInactive(_ session: WCSession) { endWatchRequests() }
    func sessionDidDeactivate(_ session: WCSession) {
        endWatchRequests()
        session.activate()
    }

    private func endWatchRequests() {
        queue.async {
            self.cache.endRequests()
            self.clearDecoder()
            self.releaseWaiter()
        }
    }
}

/// Renderer-created samples own immutable AVCC block storage. Retaining the
/// sample across the queue hop is safe; neither consumer mutates its bytes.
nonisolated private struct WatchCompressedSample: @unchecked Sendable {
    let buffer: CMSampleBuffer
    let isKeyframe: Bool
}

/// VideoToolbox is called with both asynchronous/temporal flags cleared.
/// The result is only read after the synchronous output handler completes.
nonisolated private final class WatchSynchronousDecodeResult: @unchecked Sendable {
    var status: OSStatus = noErr
    var image: CVImageBuffer?
}

/// Used by the serial relay only; stale images never become a watch reply.
nonisolated struct EvidenceWatchPreviewCache {
    static let maximumBytes = 48 * 1024
    private var allowed = false
    private var deniedStatus = Self.defaultDeniedStatus
    // Random start: a restarted iPhone App must not repeat the Watch's last ID.
    private var frameID = Int.random(in: 1...1_000_000_000)
    private static let defaultDeniedStatus = "請在 iPhone 開啟並授權 Evidence VIDEO"
    private var leaseUntil = Date.distantPast
    private var jpeg: Data?
    private var frameAt = Date.distantPast
    private var detail: String?

    var isAllowed: Bool { allowed }

    mutating func setAllowed(_ value: Bool, deniedStatus: String? = nil) {
        allowed = value
        self.deniedStatus = deniedStatus ?? Self.defaultDeniedStatus
        if !value {
            leaseUntil = .distantPast
            clearFrame()
        }
    }

    func wantsFrames(at now: Date) -> Bool { allowed && now < leaseUntil }

    mutating func endRequests() {
        leaseUntil = .distantPast
        clearFrame()
    }

    mutating func clearFrame() {
        jpeg = nil
        frameAt = .distantPast
        detail = nil
    }

    mutating func fail(_ message: String) {
        clearFrame()
        detail = message
    }

    mutating func store(_ data: Data, at now: Date) {
        guard wantsFrames(at: now), !data.isEmpty, data.count <= Self.maximumBytes else {
            fail("正在等待下一張預覽圖片")
            return
        }
        jpeg = data
        frameAt = now
        frameID += 1
        detail = nil
    }

    /// A Watch request: renews the decode lease, then answers.
    mutating func request(at now: Date, after knownID: Int? = nil) -> [String: Any] {
        if allowed { leaseUntil = now.addingTimeInterval(3) }
        return reply(at: now, after: knownID)
    }

    mutating func reply(at now: Date, after knownID: Int? = nil) -> [String: Any] {
        guard allowed else { return ["status": deniedStatus] }
        let age = now.timeIntervalSince(frameAt)
        if let jpeg, (0..<3).contains(age) {
            // The Watch already has this picture; do not spend radio time on it.
            if knownID == frameID { return ["unchanged": true] }
            // "age" does not depend on the two clocks agreeing. "capturedAt"
            // remains for a Watch App that has not been updated yet.
            return ["jpeg": jpeg, "id": frameID, "age": age,
                    "capturedAt": frameAt.timeIntervalSince1970]
        }
        jpeg = nil
        return ["status": detail ?? "請在 iPhone 開啟即時畫面，等待關鍵影格"]
    }
}

nonisolated final class EvidenceWatchFrameEncoder {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    func encode(_ image: CVPixelBuffer) -> Data? {
        let source = CIImage(cvPixelBuffer: image)
        guard source.extent.width > 0, source.extent.height > 0 else { return nil }
        let scale = min(320 / source.extent.width, 180 / source.extent.height, 1)
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        // Detailed scenes can exceed the message limit. Lower the quality
        // instead of leaving the Watch without any picture.
        for quality in [0.45, 0.3, 0.15] {
            guard let data = context.jpegRepresentation(
                of: scaled, colorSpace: colorSpace,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
            ), !data.isEmpty else { return nil }
            if data.count <= EvidenceWatchPreviewCache.maximumBytes { return data }
        }
        return nil
    }
}
