//
//  LiveView.swift
//  Axon View
//
//  Body 3 sends RTP/H.264 directly to the iPhone over the camera Wi-Fi.
//  Body 4 exposes Annex-B H.264 through a temporary SSH pipe. Both feeds are
//  decoded locally; no video is routed through a third-party service.

import AVFoundation
import Combine
import CoreMedia
import Darwin
import Foundation
import Network
import SwiftUI
import UIKit
import VideoToolbox

struct Body3LiveView: View {
    @ObservedObject private var manager: Body3Manager
    @StateObject private var stream = AxonLiveStreamModel()
    @Environment(\.scenePhase) private var scenePhase

    init(manager: Body3Manager) {
        _manager = ObservedObject(wrappedValue: manager)
    }

    var body: some View {
        LiveViewContent(
            title: "Body 3 即時畫面",
            stream: stream,
            start: { stream.startBody3(using: manager) },
            stop: { stream.stopBody3(using: manager) }
        )
        .onDisappear {
            stream.stopBody3(using: manager)
            Task { await manager.waitForLiveStop() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { stream.stopBody3(using: manager) }
        }
    }
}

struct Body4LiveView: View {
    @ObservedObject private var manager: Body4Manager
    @StateObject private var stream = AxonLiveStreamModel()
    @Environment(\.scenePhase) private var scenePhase

    init(manager: Body4Manager) {
        _manager = ObservedObject(wrappedValue: manager)
    }

    var body: some View {
        LiveViewContent(
            title: "Body 4 即時畫面",
            stream: stream,
            start: { stream.startBody4(using: manager) },
            stop: { stream.stopBody4(using: manager) }
        )
        .onDisappear {
            stream.stopBody4(using: manager)
            Task { await manager.waitForLiveStop() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { stream.stopBody4(using: manager) }
        }
    }
}

private struct LiveViewContent: View {
    let title: String
    @ObservedObject var stream: AxonLiveStreamModel
    let start: () -> Void
    let stop: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var isLandscapePresented = false
    @State private var isPartlyFolded = false

    var body: some View {
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            let fullWidth = proxy.size.width + insets.leading + insets.trailing
            let arrangement = LiveViewArrangement(
                size: proxy.size,
                creaseX: isPartlyFolded ? fullWidth / 2 - insets.leading : nil
            )
            // Large text can still need more height than the screen has.
            ScrollView { content(arrangement) }
        }
            .onPartlyFoldedChange { isPartlyFolded = $0 }
            .background(Theme.background)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isLandscapePresented = false
                        stop()
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .accessibilityLabel("返回並停止即時畫面")
                }
            }
            .fullScreenCover(isPresented: $isLandscapePresented) {
                LandscapeLiveView(stream: stream, title: title) {
                    isLandscapePresented = false
                }
            }
    }

    private func content(_ arrangement: LiveViewArrangement) -> some View {
        // AnyLayout keeps the native video layer alive while folding or rotating.
        let layout = arrangement.isSideBySide
            ? AnyLayout(HStackLayout(alignment: .top, spacing: LiveViewArrangement.spacing))
            : AnyLayout(VStackLayout(spacing: 18))
        return layout {
            H264VideoSurfaceView(stream: stream, role: .inline)
                .frame(width: arrangement.videoWidth, height: arrangement.videoWidth * 9 / 16)
                .background(.black, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    if !stream.hasVideo {
                        VStack(spacing: 10) {
                            Image(systemName: stream.isStarting ? "video.and.waveform.fill" : "video.slash")
                                .font(.system(size: 34))
                                .foregroundStyle(stream.isStarting ? Theme.blue : Theme.muted)
                            Text(stream.isStarting ? "正在準備即時畫面" : "尚未開始即時畫面")
                                .font(.subheadline)
                                .foregroundStyle(Theme.muted)
                        }
                    }
                }
                .overlay(alignment: .topTrailing) {
                    Button {
                        isLandscapePresented = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 42, height: 42)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                    .padding(10)
                    .accessibilityLabel("橫向放大即時畫面")
                    .disabled(!stream.hasVideo && !stream.isRunning)
                }

            controls
        }
        .padding(LiveViewArrangement.padding)
        .frame(maxWidth: .infinity)
    }

    private var controls: some View {
        VStack(spacing: 18) {
            Label(stream.status, systemImage: stream.statusIcon)
                .font(.subheadline)
                .foregroundStyle(stream.statusColor)
                .multilineTextAlignment(.center)

            if stream.isRunning {
                Button(role: .destructive, action: stop) {
                    Label("停止即時畫面", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(PrimaryButtonStyle())
            } else {
                Button(action: start) {
                    Label(stream.isStarting ? "正在啟動..." : "開始即時畫面", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(stream.isStarting)
            }

            Text("即時畫面只會在此頁開啟期間傳輸；離開頁面會停止設備端的暫存直播工作。")
                .font(.footnote)
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
        }
        .readableWidth()
    }
}

private struct LandscapeLiveView: View {
    @ObservedObject var stream: AxonLiveStreamModel
    let title: String
    let close: () -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var didRequestLandscape = false

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            H264VideoSurfaceView(stream: stream, role: .fullscreen)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black)
                .overlay(alignment: .topLeading) {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.black.opacity(0.6), in: Circle())
                    }
                    .padding(18)
                    .accessibilityLabel("關閉橫向即時畫面")
                }
                .overlay(alignment: .bottomLeading) {
                    Label(stream.status, systemImage: stream.statusIcon)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(stream.statusColor)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(.black.opacity(0.62), in: Capsule())
                        .padding(18)
                }
        }
        .statusBarHidden(true)
        // Only a narrow, upright phone gains from rotating. An unfolded iPhone
        // Duo or iPad keeps the orientation in which the person holds it.
        .task {
            guard horizontalSizeClass == .compact, verticalSizeClass == .regular else { return }
            didRequestLandscape = true
            await AxonInterfaceOrientation.requestAfterPresentation(.landscape)
        }
        .onDisappear {
            guard didRequestLandscape,
                  horizontalSizeClass == .compact || verticalSizeClass == .compact else { return }
            AxonInterfaceOrientation.request(.portrait)
        }
        .accessibilityLabel(title)
    }
}

@MainActor
private enum AxonInterfaceOrientation {
    /// iOS refuses a new orientation while a full-screen cover is still
    /// animating in, so wait for that to finish. Dismissal cancels the wait.
    static func requestAfterPresentation(_ orientations: UIInterfaceOrientationMask) async {
        for _ in 0..<40 {
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
            if hasFinishedPresenting { break }
        }
        request(orientations)
    }

    private static var hasFinishedPresenting: Bool {
        let root = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .windows.first(where: { $0.isKeyWindow })?
            .rootViewController
        guard var top = root?.presentedViewController else { return false }
        while let next = top.presentedViewController { top = next }
        return !top.isBeingPresented
    }

    static func request(_ orientations: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            return
        }
        scene.requestGeometryUpdate(
            .iOS(interfaceOrientations: orientations),
            errorHandler: { _ in }
        )
        scene.windows.first(where: { $0.isKeyWindow })?
            .rootViewController?
            .setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

struct H264ThumbnailPreview: Identifiable {
    let id: String
    let title: String
    let data: Data
}

/// A compact, decoded device thumbnail for the media list. The camera stores
/// this as a small Annex-B H.264 file alongside evidence recordings, so the
/// list does not need to open or download each full MP4 just to render a tile.
struct H264ThumbnailTileView: View {
    let preview: H264ThumbnailPreview
    @StateObject private var model: H264ThumbnailPreviewModel

    init(preview: H264ThumbnailPreview) {
        self.preview = preview
        _model = StateObject(wrappedValue: H264ThumbnailPreviewModel(data: preview.data))
    }

    var body: some View {
        ZStack {
            if let image = model.image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .clipped()
            } else {
                Image(systemName: "film")
                    .font(.title3)
                    .foregroundStyle(Theme.muted)
            }
        }
        .background(.black)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onAppear { model.start() }
    }
}

struct H264ThumbnailPreviewView: View {
    let preview: H264ThumbnailPreview
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: H264ThumbnailPreviewModel

    init(preview: H264ThumbnailPreview) {
        self.preview = preview
        _model = StateObject(wrappedValue: H264ThumbnailPreviewModel(data: preview.data))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                ZStack {
                    if let image = model.image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "photo")
                                .font(.system(size: 28))
                                .foregroundStyle(Theme.muted)
                            Text(model.status)
                                .font(.subheadline)
                                .foregroundStyle(Theme.muted)
                                .multilineTextAlignment(.center)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .aspectRatio(16 / 9, contentMode: .fit)
                .background(.black, in: RoundedRectangle(cornerRadius: 8))

                Text(preview.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(model.hasImage ? "設備縮圖快速預覽" : model.status)
                    .font(.footnote)
                    .foregroundStyle(model.hasImage ? Theme.muted : Theme.red)
                    .multilineTextAlignment(.center)
                Spacer()
            }
            .padding(20)
            .background(Theme.background)
            .navigationTitle("快速預覽")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear { model.start() }
        }
    }
}

@MainActor
private final class H264ThumbnailPreviewModel: ObservableObject {
    @Published private(set) var status = "正在解碼低流量預覽"
    @Published private(set) var hasImage = false
    @Published private(set) var image: UIImage?

    private let data: Data
    private var shouldDecode = false
    private var didDecode = false
    private var decodeSession: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var callbackRecord: VTDecompressionOutputCallbackRecord?
    // A CIContext is costly to create and is safe to share between threads.
    private nonisolated static let ciContext = CIContext()
    // Rows are recreated while scrolling; reuse the picture already decoded
    // from identical bytes. NSCache also empties itself under memory pressure.
    private static let decodedImages: NSCache<NSData, UIImage> = {
        let cache = NSCache<NSData, UIImage>()
        cache.countLimit = 24
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    init(data: Data) {
        self.data = data
    }

    func start() {
        shouldDecode = true
        decodeIfReady()
    }

    private func decodeIfReady() {
        guard shouldDecode, !didDecode else { return }
        didDecode = true
        if let cached = Self.decodedImages.object(forKey: data as NSData) {
            image = cached
            hasImage = true
            status = "低流量預覽已就緒"
            return
        }

        var assembler = H264AnnexBAssembler()
        let frames = assembler.append(data) + assembler.finish()
        guard !frames.isEmpty else {
            status = "設備縮圖不是可辨識的 H.264 畫面"
            return
        }

        var sps: Data?
        var pps: Data?
        var firstIDR: [Data]?
        for nals in frames {
            for nal in nals {
                guard let header = nal.first else { continue }
                switch header & 0x1F {
                case 7: sps = nal
                case 8: pps = nal
                default: break
                }
            }
            if firstIDR == nil, nals.contains(where: { ($0.first ?? 0) & 0x1F == 5 }) {
                firstIDR = nals
            }
        }
        guard let sps, let pps, let firstIDR else {
            status = "設備縮圖缺少 SPS、PPS 或第一個關鍵影格"
            return
        }
        guard let formatDescription = makeFormatDescription(sps: sps, pps: pps) else {
            status = "設備縮圖的 H.264 參數無效"
            return
        }
        self.formatDescription = formatDescription
        guard makeDecodeSession(formatDescription: formatDescription),
              let decodeSession,
              let sampleBuffer = makeSampleBuffer(nals: firstIDR, formatDescription: formatDescription) else {
            status = "無法建立設備縮圖解碼器"
            return
        }
        var flags = VTDecodeInfoFlags()
        let result = VTDecompressionSessionDecodeFrame(
            decodeSession,
            sampleBuffer: sampleBuffer,
            flags: [],
            frameRefcon: nil,
            infoFlagsOut: &flags
        )
        guard result == noErr else {
            status = "iOS H.264 縮圖解碼失敗（\(result)）"
            return
        }
        status = "正在產生影片第一幀"
    }

    private func makeDecodeSession(formatDescription: CMVideoFormatDescription) -> Bool {
        guard decodeSession == nil else { return true }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA)
        ]
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refCon, _, status, _, imageBuffer, _, _ in
                guard status == noErr,
                      let refCon,
                      let imageBuffer else { return }
                let model = Unmanaged<H264ThumbnailPreviewModel>
                    .fromOpaque(refCon)
                    .takeUnretainedValue()
                let ciImage = CIImage(cvPixelBuffer: imageBuffer)
                guard let cgImage = H264ThumbnailPreviewModel.ciContext.createCGImage(ciImage, from: ciImage.extent) else {
                    return
                }
                let image = UIImage(cgImage: cgImage)
                Task { @MainActor [weak model] in
                    guard let model, !model.hasImage else { return }
                    H264ThumbnailPreviewModel.decodedImages.setObject(
                        image,
                        forKey: model.data as NSData,
                        cost: cgImage.bytesPerRow * cgImage.height
                    )
                    model.image = image
                    model.hasImage = true
                    model.status = "低流量預覽已就緒"
                }
            },
            decompressionOutputRefCon: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        )
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: &callback,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else { return false }
        callbackRecord = callback
        decodeSession = session
        return true
    }

    private func makeFormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        guard sps.count >= 4, pps.count >= 2 else { return nil }
        var description: CMVideoFormatDescription?
        var sizes = [sps.count, pps.count]
        let status = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                guard let spsBase = spsBytes.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsBytes.bindMemory(to: UInt8.self).baseAddress else { return OSStatus(-1) }
                var pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: &pointers,
                    parameterSetSizes: &sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description
                )
            }
        }
        return status == noErr ? description : nil
    }

    private func makeSampleBuffer(nals: [Data], formatDescription: CMVideoFormatDescription) -> CMSampleBuffer? {
        var avcc = Data()
        for nal in nals {
            guard let first = nal.first else { continue }
            let type = first & 0x1F
            guard (1...23).contains(type), type != 7, type != 8, type != 9 else { continue }
            guard nal.count <= 8 * 1024 * 1024 else { return nil }
            let count = UInt32(nal.count)
            avcc.append(UInt8((count >> 24) & 0xFF))
            avcc.append(UInt8((count >> 16) & 0xFF))
            avcc.append(UInt8((count >> 8) & 0xFF))
            avcc.append(UInt8(count & 0xFF))
            avcc.append(nal)
        }
        guard !avcc.isEmpty, avcc.count <= 8 * 1024 * 1024 else { return nil }
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        let copied = avcc.withUnsafeBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return OSStatus(-1) }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var size = avcc.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }

    deinit {
        if let decodeSession {
            VTDecompressionSessionWaitForAsynchronousFrames(decodeSession)
            VTDecompressionSessionInvalidate(decodeSession)
        }
    }
}

@MainActor
final class AxonLiveStreamModel: ObservableObject {
    nonisolated deinit {} // See AGENTS.md: isolated deinit crash before iOS 26.4

    @Published private(set) var status = "尚未開始"
    @Published private(set) var isStarting = false { didSet { updateScreenAwake() } }
    @Published private(set) var isRunning = false { didSet { updateScreenAwake() } }
    @Published private(set) var hasVideo = false
    // Diagnostics change with every packet or frame and are not shown live.
    // Publishing them would rebuild the whole page at the video frame rate.
    private(set) var frameCount = 0
    private(set) var receivedPacketCount = 0
    private(set) var receivedByteCount: Int64 = 0
    private(set) var receivedNALCount = 0
    private(set) var spsCount = 0
    private(set) var ppsCount = 0
    private(set) var idrCount = 0

    private let udpReceiver = RTPDatagramReceiver()
    // RTP and Annex-B parsing is deliberately kept off the main actor. The
    // parser owns its mutable assembler state on one serial queue and only
    // sends completed access units/metrics back to this UI model.
    private let parseWorker = H264StreamParseWorker()
    private let deliveryGate = H264FrameDeliveryGate()
    private var renderer = H264VideoRenderer()
    private var streamingTask: Task<Void, Never>?
    private var startupDiagnosticTask: Task<Void, Never>?
    private var remoteDiagnosticTask: Task<Void, Never>?
    private var startupTimeoutTask: Task<Void, Never>?
    private var wifiWatchdogTask: Task<Void, Never>?
    private var body4DataWatchdogTask: Task<Void, Never>?
    private var body4LastByteAt: Date?
    private var body4LastFrameAt: Date?
    private var lastBody3Diagnostic: String?
    private var lastBody4Diagnostic: String?
    private var activeSource: Source?
    private var streamGeneration: UInt64 = 0
    private let screenAwakeOwner = "live-\(UUID().uuidString)"

    /// Auto-lock would background the App, ending both this stream and the
    /// Apple Watch preview, so hold the screen only while a stream is active.
    private func updateScreenAwake() {
        if isStarting || isRunning {
            EvidenceScreenAwake.hold(screenAwakeOwner)
        } else {
            EvidenceScreenAwake.release(screenAwakeOwner)
        }
    }

    enum Source {
        case body3
        case body4
    }

    var statusIcon: String {
        if isDiagnosticFailure { return "exclamationmark.triangle.fill" }
        if isStarting { return "arrow.triangle.2.circlepath" }
        if isRunning { return hasVideo ? "video.fill" : "hourglass" }
        return status.hasPrefix("無法") || status.hasPrefix("即時畫面失敗") ? "exclamationmark.triangle.fill" : "video"
    }

    var statusColor: Color {
        if isDiagnosticFailure { return Theme.red }
        if isStarting { return Theme.blue }
        if isRunning { return hasVideo ? Theme.green : Theme.muted }
        return status.hasPrefix("無法") || status.hasPrefix("即時畫面失敗") ? Theme.red : Theme.muted
    }

    var transportSummary: String {
        switch activeSource {
        case .body3 where receivedPacketCount > 0:
            return "已收到 \(receivedPacketCount) 個 RTP 封包（\(byteCountDescription)）"
        case .body4 where receivedByteCount > 0:
            return "已收到 \(byteCountDescription) H.264 資料"
        default:
            return ""
        }
    }

    var shouldShowMetrics: Bool {
        isStarting || isRunning || receivedByteCount > 0 || receivedNALCount > 0
    }

    var metricsSummary: String {
        "資料 \(byteCountDescription) · NAL \(receivedNALCount) · SPS \(spsCount) · PPS \(ppsCount) · IDR \(idrCount) · 解碼 \(frameCount)"
    }

    private var byteCountDescription: String {
        ByteCountFormatter.string(fromByteCount: receivedByteCount, countStyle: .file)
    }

    private var isDiagnosticFailure: Bool {
        status.hasPrefix("未收到") ||
            status.hasPrefix("設備端尚未輸出") ||
            status.hasPrefix("即時畫面逾時") ||
            status.hasPrefix("即時畫面中斷") ||
            status.contains("20 秒") ||
            status.contains("尚未取得可解碼") ||
            status.contains("尚未收到第一個 IDR")
    }

    fileprivate func attach(surface: H264VideoSurface, role: H264SurfaceRole = .inline) {
        renderer.attach(surface: surface, role: role)
    }

    fileprivate func detach(surface: H264VideoSurface, role: H264SurfaceRole = .inline) {
        renderer.detach(surface: surface, role: role)
    }

    func startBody3(using manager: Body3Manager) {
        guard !isStarting, !isRunning else { return }
        guard let address = WiFiAddress.localIPv4Address() else {
            status = "無法取得 iPhone 的 Wi-Fi IP，請確認已加入攝影機 Wi-Fi。"
            return
        }

        prepare(source: .body3)
        isStarting = true
        status = "正在監聽 RTP 5004（\(address)）"
        scheduleStartupTimeout(for: .body3) { manager.stopLiveView() }
        scheduleStartupDiagnostic(for: .body3)
        startWiFiWatchdog(for: .body3) { manager.stopLiveView() }

        streamingTask = Task { [weak self, weak manager] in
            guard let self, let manager else { return }
            let streamModel = self
            do {
                let generation = self.streamGeneration
                let parseWorker = self.parseWorker
                let deliveryGate = self.deliveryGate
                try await self.udpReceiver.start(localAddress: address, port: 5004) { [weak streamModel] packet in
                    let packetBytes = packet.count
                    let accepted = parseWorker.appendRTP(packet, generation: generation) { [weak streamModel] batch in
                        // Do not enqueue a MainActor task for every RTP
                        // fragment. The decoder only needs complete access
                        // units, and bounding those tasks prevents an inbound
                        // camera burst from retaining unbounded H.264 data.
                        guard !batch.accessUnits.isEmpty,
                              deliveryGate.reserve(generation: generation) else {
                            return
                        }
                        Task { @MainActor [weak streamModel] in
                            defer { deliveryGate.finish(generation: generation) }
                            streamModel?.applyRTP(
                                batch,
                                packetBytes: packetBytes,
                                generation: generation
                            )
                        }
                    }
                    if !accepted {
                        Task { @MainActor [weak streamModel] in
                            streamModel?.handleParserBackpressure(for: .body3, generation: generation)
                        }
                    }
                }
                try await manager.startLiveView(targetAddress: address, port: 5004)
                guard !Task.isCancelled else { return }
                self.isStarting = false
                self.isRunning = true
                self.status = "正在等待攝影機 H.264 畫面（\(address):5004）"
                self.cancelStartupTimeout()
                // Root startup can be waiting for ax-extd/Wi-Fi readiness.
                // Do not open a diagnostic PTY on the same constrained SSH
                // connection until that startup channel has finished.
                self.scheduleBody3DeviceDiagnostic(using: manager, targetAddress: address)
            } catch {
                guard !Task.isCancelled else { return }
                self.udpReceiver.stop()
                manager.stopLiveView()
                self.fail(error)
            }
        }
    }

    func startBody4(using manager: Body4Manager) {
        guard !isStarting, !isRunning else { return }
        guard WiFiAddress.localIPv4Address() != nil else {
            status = "iPhone 未加入攝影機 Wi-Fi，無法啟動即時畫面。"
            return
        }

        prepare(source: .body4)
        isStarting = true
        status = "正在建立 SSH H.264 串流"
        scheduleStartupTimeout(for: .body4) { manager.stopLiveView() }
        scheduleStartupDiagnostic(for: .body4)
        startWiFiWatchdog(for: .body4) { manager.stopLiveView() }

        streamingTask = Task { [weak self, weak manager] in
            guard let self, let manager else { return }
            do {
                let feed = try await manager.startLiveView()
                guard !Task.isCancelled else {
                    manager.stopLiveView()
                    return
                }
                self.isStarting = false
                self.isRunning = true
                self.status = "正在等待攝影機 H.264 畫面"
                self.cancelStartupTimeout()
                // Body 4 firmware can reject a second authenticated SSH TCP
                // connection while the FIFO reader is active. Keep the live
                // path to its single management transport; no background
                // diagnostic may open another SSH client here.
                self.scheduleBody4DataWatchdog(using: manager)

                for try await chunk in feed {
                    guard !Task.isCancelled else { break }
                    let generation = self.streamGeneration
                    let parseWorker = self.parseWorker
                    self.recordIncomingBody4Bytes(chunk.count, generation: generation)
                    let deliveryGate = self.deliveryGate
                    var accepted = false
                    while !accepted && !Task.isCancelled {
                        accepted = parseWorker.appendAnnexB(chunk, generation: generation) { [weak self] batch in
                            guard !batch.accessUnits.isEmpty,
                                  deliveryGate.reserve(generation: generation) else {
                                return
                            }
                            Task { @MainActor [weak self] in
                                defer { deliveryGate.finish(generation: generation) }
                                self?.applyAnnexB(
                                    batch,
                                    generation: generation
                                )
                            }
                        }
                        if !accepted {
                            // Preserve the complete raw chunk. Waiting for a
                            // parser slot is safe; dropping it would split an
                            // Annex-B NAL and force a decoder reset.
                            try await Task.sleep(for: .milliseconds(8))
                        }
                    }
                }
                if !Task.isCancelled, self.isRunning {
                    self.streamGeneration &+= 1
                    manager.stopLiveView()
                    self.isRunning = false
                    self.status = "即時畫面已結束"
                }
            } catch {
                guard !Task.isCancelled else { return }
                manager.stopLiveView()
                self.fail(error)
            }
        }
    }

    func stopBody3(using manager: Body3Manager) {
        guard activeSource == .body3 else { return }
        stopLocalStream()
        manager.stopLiveView()
    }

    func stopBody4(using manager: Body4Manager) {
        guard activeSource == .body4 else { return }
        stopLocalStream()
        manager.stopLiveView()
    }

    private func prepare(source: Source) {
        streamingTask?.cancel()
        startupDiagnosticTask?.cancel()
        startupDiagnosticTask = nil
        remoteDiagnosticTask?.cancel()
        remoteDiagnosticTask = nil
        startupTimeoutTask?.cancel()
        startupTimeoutTask = nil
        wifiWatchdogTask?.cancel()
        wifiWatchdogTask = nil
        body4DataWatchdogTask?.cancel()
        body4DataWatchdogTask = nil
        body4LastByteAt = nil
        body4LastFrameAt = nil
        lastBody3Diagnostic = nil
        lastBody4Diagnostic = nil
        udpReceiver.stop()
        streamGeneration &+= 1
        frameCount = 0
        receivedPacketCount = 0
        receivedByteCount = 0
        receivedNALCount = 0
        spsCount = 0
        ppsCount = 0
        idrCount = 0
        hasVideo = false
        renderer.reset()
        activeSource = source
    }

    private func stopLocalStream() {
        // Stop the local decoder and UDP receiver before closing the remote stream.
        streamGeneration &+= 1
        renderer.reset()
        udpReceiver.stop()
        streamingTask?.cancel()
        streamingTask = nil
        startupDiagnosticTask?.cancel()
        startupDiagnosticTask = nil
        remoteDiagnosticTask?.cancel()
        remoteDiagnosticTask = nil
        startupTimeoutTask?.cancel()
        startupTimeoutTask = nil
        wifiWatchdogTask?.cancel()
        wifiWatchdogTask = nil
        body4DataWatchdogTask?.cancel()
        body4DataWatchdogTask = nil
        body4LastByteAt = nil
        body4LastFrameAt = nil
        lastBody3Diagnostic = nil
        lastBody4Diagnostic = nil
        isStarting = false
        isRunning = false
        hasVideo = false
        frameCount = 0
        receivedPacketCount = 0
        receivedByteCount = 0
        receivedNALCount = 0
        spsCount = 0
        ppsCount = 0
        idrCount = 0
        activeSource = nil
        status = "即時畫面已停止"
    }

    private func fail(_ error: Error) {
        streamGeneration &+= 1
        renderer.reset()
        udpReceiver.stop()
        streamingTask = nil
        startupDiagnosticTask?.cancel()
        startupDiagnosticTask = nil
        remoteDiagnosticTask?.cancel()
        remoteDiagnosticTask = nil
        startupTimeoutTask?.cancel()
        startupTimeoutTask = nil
        wifiWatchdogTask?.cancel()
        wifiWatchdogTask = nil
        body4DataWatchdogTask?.cancel()
        body4DataWatchdogTask = nil
        body4LastByteAt = nil
        body4LastFrameAt = nil
        lastBody3Diagnostic = nil
        lastBody4Diagnostic = nil
        isStarting = false
        isRunning = false
        hasVideo = false
        activeSource = nil
        status = "即時畫面失敗：\(error.localizedDescription)"
    }

    private func applyRTP(
        _ batch: H264ParseBatch,
        packetBytes: Int,
        generation: UInt64
    ) {
        guard activeSource == .body3, generation == streamGeneration else { return }
        receivedPacketCount += 1
        receivedByteCount += Int64(packetBytes)
        if !hasVideo, receivedPacketCount == 1 {
            status = "已收到 RTP 封包，正在解碼 H.264"
        }
        updateMetrics(
            nalCount: batch.metrics.nalCount,
            spsCount: batch.metrics.spsCount,
            ppsCount: batch.metrics.ppsCount,
            idrCount: batch.metrics.idrCount
        )
        for accessUnit in batch.accessUnits {
            present(accessUnit)
        }
    }

    private func applyAnnexB(
        _ batch: H264ParseBatch,
        generation: UInt64
    ) {
        guard activeSource == .body4, generation == streamGeneration else { return }
        updateMetrics(
            nalCount: batch.metrics.nalCount,
            spsCount: batch.metrics.spsCount,
            ppsCount: batch.metrics.ppsCount,
            idrCount: batch.metrics.idrCount
        )
        for accessUnit in batch.accessUnits {
            present(accessUnit)
        }
    }

    private func recordIncomingBody4Bytes(_ count: Int, generation: UInt64) {
        guard activeSource == .body4, generation == streamGeneration, count > 0 else { return }
        receivedByteCount += Int64(count)
        body4LastByteAt = Date()
        if !hasVideo, receivedByteCount == Int64(count) {
            status = "已收到 H.264 資料，正在解碼"
        }
    }

    private func present(_ accessUnit: H264AccessUnit) {
        guard renderer.enqueue(accessUnit) else { return }
        startupDiagnosticTask?.cancel()
        startupDiagnosticTask = nil
        frameCount += 1
        if activeSource == .body4 {
            body4LastFrameAt = Date()
        }
        if !hasVideo { hasVideo = true }
        if status != "即時畫面傳輸中" { status = "即時畫面傳輸中" }
    }

    private func updateMetrics(nalCount: Int, spsCount: Int, ppsCount: Int, idrCount: Int) {
        receivedNALCount = nalCount
        self.spsCount = spsCount
        self.ppsCount = ppsCount
        self.idrCount = idrCount
    }

    private func handleParserBackpressure(for source: Source, generation: UInt64) {
        guard activeSource == source, generation == streamGeneration else { return }
        // Dropping an arbitrary NAL would corrupt the current access unit.
        // Clear the local decoder once and wait for the next SPS/PPS/IDR.
        guard status != "畫面資料量過高，正在等待下一個可解碼的關鍵影格。" else { return }
        renderer.reset()
        hasVideo = false
        status = "畫面資料量過高，正在等待下一個可解碼的關鍵影格。"
    }

    private func scheduleStartupDiagnostic(for source: Source) {
        startupDiagnosticTask?.cancel()
        startupDiagnosticTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.activeSource == source,
                  self.isStarting || self.isRunning,
                  !self.hasVideo else {
                return
            }
            // Body 4's root startup script intentionally waits up to 20
            // seconds for the device's shared-memory socket. Do not replace
            // its pending result with a generic timeout exactly as that
            // device-side check is completing.
            if source == .body4, self.isStarting {
                self.status = "正在等待設備端 shared-memory socket 與 GStreamer 就緒"
                return
            }
            // Keep the device-side PID/FIFO/GStreamer diagnosis visible; a
            // generic 20-second message would hide the useful failure reason.
            if source == .body4, self.status.hasPrefix("設備端尚未輸出 H.264") {
                return
            }
            self.status = self.firstFrameDiagnostic(for: source, afterTwentySeconds: true)
        }
    }

    private func scheduleBody4DeviceDiagnostic(using manager: Body4Manager) {
        remoteDiagnosticTask?.cancel()
        remoteDiagnosticTask = Task { @MainActor [weak self, weak manager] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled,
                  let self,
                  let manager,
                  self.activeSource == .body4,
                  self.isStarting || self.isRunning,
                  self.receivedByteCount == 0 else {
                return
            }
            guard let detail = await manager.liveViewDiagnostic() else { return }
            guard !Task.isCancelled,
                  self.activeSource == .body4,
                  self.isStarting || self.isRunning,
                  self.receivedByteCount == 0 else {
                return
            }
            self.lastBody4Diagnostic = detail
            self.status = "設備端尚未輸出 H.264：\(detail)"
        }
    }

    private func scheduleBody3DeviceDiagnostic(using manager: Body3Manager, targetAddress: String) {
        remoteDiagnosticTask?.cancel()
        remoteDiagnosticTask = Task { @MainActor [weak self, weak manager] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled,
                  let self,
                  let manager,
                  self.activeSource == .body3,
                  self.isStarting || self.isRunning,
                  self.receivedPacketCount == 0 else { return }
            guard let detail = await manager.liveViewDiagnostic(), !detail.isEmpty else { return }
            guard !Task.isCancelled,
                  self.activeSource == .body3,
                  self.isStarting || self.isRunning,
                  self.receivedPacketCount == 0 else { return }
            self.lastBody3Diagnostic = detail
            self.status = "Body 3 尚未收到 RTP（\(targetAddress):5004）：\(detail)"
        }
    }

    private func scheduleBody4DataWatchdog(using manager: Body4Manager) {
        body4DataWatchdogTask?.cancel()
        body4DataWatchdogTask = Task { @MainActor [weak self, weak manager] in
            // A blocked FIFO reader otherwise leaves the UI in an endless
            // "waiting" state. Give the device a bounded startup window.
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled, let self, let manager,
                  self.activeSource == .body4, self.isRunning else { return }

            if self.receivedByteCount == 0 {
                let detail = self.lastBody4Diagnostic.map { " 設備端診斷：\($0)" } ?? ""
                let message = "即時畫面逾時：15 秒內未收到任何 H.264 資料。設備端 GStreamer/FIFO/SSH 串流未輸出。\(detail)"
                self.stopForLiveFailure(message, manager: manager)
                return
            }

            if self.frameCount == 0 {
                let detail = self.lastBody4Diagnostic.map { " 設備端診斷：\($0)" } ?? ""
                let message = "即時畫面無法解碼：15 秒內收到 \(self.byteCountDescription)，但沒有可顯示影格。\(self.firstFrameDiagnostic(for: .body4, afterTwentySeconds: false))\(detail)"
                self.stopForLiveFailure(message, manager: manager)
                return
            }

            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, self.activeSource == .body4, self.isRunning else { return }
                if let lastByteAt = self.body4LastByteAt,
                   Date().timeIntervalSince(lastByteAt) >= 10 {
                    let detail = self.lastBody4Diagnostic.map { " 設備端診斷：\($0)" } ?? ""
                    let message = "即時畫面中斷：已超過 10 秒未收到 H.264 資料（目前 \(self.byteCountDescription)）。設備端串流或 SSH channel 可能已停止。\(detail)"
                    self.stopForLiveFailure(message, manager: manager)
                    return
                }
                if let lastFrameAt = self.body4LastFrameAt,
                   Date().timeIntervalSince(lastFrameAt) >= 10 {
                    let detail = self.renderer.diagnostic.map { " 解碼器：\($0)" } ?? ""
                    let message = "即時畫面凍結：10 秒沒有新的解碼影格（已收 \(self.byteCountDescription)）。\(detail)"
                    self.stopForLiveFailure(message, manager: manager)
                    return
                }
            }
        }
    }

    private func stopForLiveFailure(_ message: String, manager: Body4Manager) {
        stopLocalStream()
        manager.stopLiveView()
        status = message
    }

    private func firstFrameDiagnostic(for source: Source, afterTwentySeconds: Bool) -> String {
        let prefix = afterTwentySeconds ? "20 秒仍未顯示第一張畫面：" : ""
        if isStarting {
            switch source {
            case .body3:
                return "\(prefix)Body 3 設備端直播指令尚未完成，請確認 SSH 與 Wi-Fi 仍連線。"
            case .body4:
                return "\(prefix)Body 4 SSH 串流啟動尚未完成，請確認 shared-memory socket 與 GStreamer。"
            }
        }

        switch source {
        case .body3 where receivedPacketCount == 0:
            let detail = lastBody3Diagnostic.map { " 設備端診斷：\($0)" } ?? ""
            return "\(prefix)未收到 RTP 封包，請確認設備直播服務、Wi-Fi IPv4 與 UDP 路由。\(detail)"
        case .body3 where receivedNALCount == 0:
            return "\(prefix)已收到 \(receivedPacketCount) 個 RTP 封包，但沒有可解析的 H.264 NAL。"
        case .body4 where receivedByteCount == 0:
            return "\(prefix)未收到 Body 4 H.264 資料，設備端串流尚未輸出。"
        case .body4 where receivedNALCount == 0:
            return "\(prefix)已收到 \(byteCountDescription) 資料，但缺少 Annex-B H.264 start code。"
        default:
            if spsCount == 0 || ppsCount == 0 {
                return "\(prefix)尚未取得完整 SPS/PPS（SPS \(spsCount)、PPS \(ppsCount)）。"
            }
            if idrCount == 0 {
                return "\(prefix)尚未收到第一個 IDR 關鍵影格。"
            }
            return "\(prefix)\(renderer.diagnostic ?? "尚未取得可解碼的完整 H.264 影格")"
        }
    }

    private func scheduleStartupTimeout(for source: Source, stop: @escaping () -> Void) {
        startupTimeoutTask?.cancel()
        startupTimeoutTask = Task { @MainActor [weak self] in
            // Body 4 may spend 20 seconds waiting for the shared-memory
            // socket, plus a short interactive-root-shell handshake.
            let timeout: UInt64 = source == .body4 ? 35_000_000_000 : 25_000_000_000
            try? await Task.sleep(nanoseconds: timeout)
            guard !Task.isCancelled,
                  let self,
                  self.activeSource == source,
                  self.isStarting else {
                return
            }
            self.streamingTask?.cancel()
            self.udpReceiver.stop()
            self.startupDiagnosticTask?.cancel()
            self.remoteDiagnosticTask?.cancel()
            self.isStarting = false
            self.isRunning = false
            self.hasVideo = false
            self.activeSource = nil
            if source == .body4, self.status.hasPrefix("設備端尚未輸出 H.264") {
                stop()
                return
            }
            self.status = self.firstFrameDiagnostic(for: source, afterTwentySeconds: true)
            stop()
        }
    }

    private func cancelStartupTimeout() {
        startupTimeoutTask?.cancel()
        startupTimeoutTask = nil
    }

    private func startWiFiWatchdog(for source: Source, stop: @escaping () -> Void) {
        wifiWatchdogTask?.cancel()
        wifiWatchdogTask = Task { @MainActor [weak self] in
            var consecutiveMissingAddresses = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled,
                      let self,
                      self.activeSource == source,
                      self.isStarting || self.isRunning else {
                    return
                }
                if WiFiAddress.localIPv4Address() != nil {
                    consecutiveMissingAddresses = 0
                    continue
                }
                consecutiveMissingAddresses += 1
                // iOS can briefly remove the en0 IPv4 address while deciding
                // whether a no-internet camera AP should remain selected. Do
                // not tear down a healthy SSH stream on a one-second blip.
                guard consecutiveMissingAddresses >= 5 else { continue }
                self.streamingTask?.cancel()
                self.udpReceiver.stop()
                self.startupDiagnosticTask?.cancel()
                self.remoteDiagnosticTask?.cancel()
                self.startupTimeoutTask?.cancel()
                self.isStarting = false
                self.isRunning = false
                self.hasVideo = false
                self.activeSource = nil
                self.status = "iPhone 已離開攝影機 Wi-Fi，已停止即時畫面。"
                stop()
                return
            }
        }
    }
}

private enum H264SurfaceRole {
    case inline
    case fullscreen
}

private struct H264VideoSurfaceView: UIViewRepresentable {
    @ObservedObject var stream: AxonLiveStreamModel
    let role: H264SurfaceRole

    final class Coordinator {
        weak var stream: AxonLiveStreamModel?
        let role: H264SurfaceRole

        nonisolated deinit {} // See AGENTS.md: isolated deinit crash before iOS 26.4

        init(stream: AxonLiveStreamModel, role: H264SurfaceRole) {
            self.stream = stream
            self.role = role
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(stream: stream, role: role)
    }

    func makeUIView(context: Context) -> H264VideoSurface {
        let surface = H264VideoSurface()
        context.coordinator.stream?.attach(surface: surface, role: role)
        return surface
    }

    func updateUIView(_ surface: H264VideoSurface, context: Context) {
        context.coordinator.stream?.attach(surface: surface, role: role)
    }

    static func dismantleUIView(_ surface: H264VideoSurface, coordinator: Coordinator) {
        // Detach before invalidating the native layer. If the full-screen
        // view disappears, the renderer then falls back to its inline layer
        // instead of retaining a stale AVSampleBufferDisplayLayer.
        coordinator.stream?.detach(surface: surface, role: coordinator.role)
        surface.invalidate()
    }
}

fileprivate final class H264VideoSurface: UIView {
    nonisolated deinit {} // See AGENTS.md: isolated deinit crash before iOS 26.4

    let displayLayer = AVSampleBufferDisplayLayer()
    private(set) var isInvalidated = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureDisplayLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureDisplayLayer()
    }

    private func configureDisplayLayer() {
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        layer.addSublayer(displayLayer)
    }

    func activate() {
        isInvalidated = false
    }

    func invalidate() {
        isInvalidated = true
        flush()
    }

    func flush() {
        // Keep shutdown on the AVSampleBufferDisplayLayer API for every
        // supported OS. On iOS 17, flushing sampleBufferRenderer while SwiftUI
        // dismantles this UIView can race the native renderer and crash.
        displayLayer.flushAndRemoveImage()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        displayLayer.frame = bounds
    }
}

@MainActor
private final class H264VideoRenderer {
    nonisolated deinit {} // See AGENTS.md: isolated deinit crash before iOS 26.4

    // SPS/PPS normally measure tens to hundreds of bytes. Do not hand an
    // unbounded, malformed parameter set from a camera stream to CoreMedia.
    private let maximumParameterSetBytes = 128 * 1024
    private let maximumAccessUnitBytes = 8 * 1024 * 1024
    private let maximumNALBytes = 8 * 1024 * 1024
    private let maximumNALsPerAccessUnit = 2048
    private weak var inlineSurface: H264VideoSurface?
    private weak var fullscreenSurface: H264VideoSurface?
    private var sps = Data()
    private var pps = Data()
    private var formatDescription: CMVideoFormatDescription?
    private var hasDisplayedFirstIDR = false
    private var lastPresentationTimestamp: CMTime?
    private(set) var diagnostic: String?
    private var surface: H264VideoSurface? {
        fullscreenSurface ?? inlineSurface
    }

    var isAttached: Bool { surface != nil }

    func attach(surface: H264VideoSurface, role: H264SurfaceRole) {
        switch role {
        case .inline:
            inlineSurface = surface
        case .fullscreen:
            fullscreenSurface = surface
        }
        surface.activate()
    }

    func detach(surface: H264VideoSurface, role: H264SurfaceRole) {
        switch role {
        case .inline:
            if inlineSurface === surface { inlineSurface = nil }
        case .fullscreen:
            if fullscreenSurface === surface { fullscreenSurface = nil }
        }
    }

    func reset() {
        EvidenceWatchRelay.shared.resetStream()
        sps = Data()
        pps = Data()
        formatDescription = nil
        hasDisplayedFirstIDR = false
        lastPresentationTimestamp = nil
        diagnostic = nil
        // A decoder reset is part of normal recovery (for example after a
        // dropped parser batch), so keep the currently attached UIView valid.
        surface?.flush()
    }

    func enqueue(_ accessUnit: H264AccessUnit) -> Bool {
        guard accessUnit.nals.count <= maximumNALsPerAccessUnit else {
            diagnostic = "H.264 影格包含過多 NAL，已丟棄以保護 App"
            return false
        }

        // Validate and bound the complete access unit before passing any of it
        // to CoreMedia. Camera firmware errors can otherwise turn a corrupted
        // length into a very large CMBlockBuffer allocation or native decoder
        // failure.
        var validNALs: [Data] = []
        validNALs.reserveCapacity(accessUnit.nals.count)
        var accessUnitBytes = 0
        for nal in accessUnit.nals {
            guard isUsableNAL(nal),
                  nal.count <= maximumAccessUnitBytes,
                  accessUnitBytes <= maximumAccessUnitBytes - nal.count else {
                continue
            }
            accessUnitBytes += nal.count
            validNALs.append(nal)
        }
        guard !validNALs.isEmpty, accessUnitBytes <= maximumAccessUnitBytes else {
            diagnostic = "H.264 影格資料格式或大小無效，已丟棄"
            return false
        }

        for nal in validNALs {
            switch nal[0] & 0x1F {
            case 7:
                guard isUsableParameterSet(nal, type: 7) else {
                    diagnostic = "收到無效的 H.264 SPS 參數集"
                    continue
                }
                if sps != nal {
                    sps = nal
                    formatDescription = nil
                }
            case 8:
                guard isUsableParameterSet(nal, type: 8) else {
                    diagnostic = "收到無效的 H.264 PPS 參數集"
                    continue
                }
                if pps != nal {
                    pps = nal
                    formatDescription = nil
                }
            default:
                break
            }
        }

        let hasVCL = validNALs.contains {
            let type = ($0.first ?? 0) & 0x1F
            return type == 1 || type == 5
        }
        let hasIDR = validNALs.contains { ($0.first ?? 0) & 0x1F == 5 }
        guard hasVCL else {
            diagnostic = "尚未收到可顯示的 H.264 影格"
            return false
        }
        guard hasDisplayedFirstIDR || hasIDR else {
            diagnostic = "尚未收到第一個 IDR 關鍵影格"
            return false
        }
        guard let formatDescription = makeFormatDescription() else {
            diagnostic = "尚未取得完整 H.264 SPS/PPS 參數集"
            return false
        }

        var avcc = Data()
        avcc.reserveCapacity(accessUnitBytes)
        for nal in validNALs {
            let type = nal[0] & 0x1F
            guard type != 7, type != 8, type != 9 else { continue }
            let count = nal.count
            avcc.append(UInt8((count >> 24) & 0xFF))
            avcc.append(UInt8((count >> 16) & 0xFF))
            avcc.append(UInt8((count >> 8) & 0xFF))
            avcc.append(UInt8(count & 0xFF))
            avcc.append(nal)
        }
        guard !avcc.isEmpty, let sampleBuffer = makeSampleBuffer(
            data: avcc,
            formatDescription: formatDescription,
            timestamp: normalizedTimestamp(accessUnit.timestamp)
        ) else {
            diagnostic = "無法建立 H.264 解碼影格"
            return false
        }

        guard let surface else {
            diagnostic = "畫面元件尚未準備完成"
            return false
        }
        guard !surface.isInvalidated else {
            diagnostic = "畫面元件已離開，略過過期影格"
            return false
        }
        let displayLayer = surface.displayLayer
        if displayLayer.status == .failed {
            diagnostic = displayLayer.error?.localizedDescription ?? "iOS H.264 解碼器發生錯誤"
            displayLayer.flushAndRemoveImage()
            return false
        }
        guard displayLayer.isReadyForMoreMediaData else {
            diagnostic = "iOS H.264 解碼器仍在處理前一個影格"
            return false
        }
        EvidenceWatchRelay.shared.offer(sampleBuffer, isKeyframe: hasIDR)
        displayLayer.enqueue(sampleBuffer)
        if hasIDR { hasDisplayedFirstIDR = true }
        diagnostic = nil
        return true
    }

    private func makeFormatDescription() -> CMVideoFormatDescription? {
        if let formatDescription { return formatDescription }
        guard isUsableParameterSet(sps, type: 7),
              isUsableParameterSet(pps, type: 8) else {
            return nil
        }

        var description: CMFormatDescription?
        var sizes = [sps.count, pps.count]
        let status: OSStatus = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                guard let spsBase = spsBytes.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsBytes.bindMemory(to: UInt8.self).baseAddress else {
                    return -1
                }
                var pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: &pointers,
                    parameterSetSizes: &sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description
                )
            }
        }
        guard status == noErr, let description else { return nil }
        formatDescription = description
        return description
    }

    private func isUsableParameterSet(_ nal: Data, type: UInt8) -> Bool {
        guard nal.count <= maximumParameterSetBytes,
              nal.count >= 2,
              let header = nal.first,
              header & 0x80 == 0,
              header & 0x1F == type else {
            return false
        }
        // SPS includes profile, constraints and level; PPS has at least a
        // NAL header plus one coded parameter byte.
        return type == 7 ? nal.count >= 4 : nal.count >= 2
    }

    private func isUsableNAL(_ nal: Data) -> Bool {
        guard nal.count >= 2,
              nal.count <= maximumNALBytes,
              let header = nal.first,
              header & 0x80 == 0 else {
            return false
        }
        let type = header & 0x1F
        return (1...23).contains(type)
    }

    private func normalizedTimestamp(_ candidate: CMTime) -> CMTime {
        // Raw camera feeds can restart or wrap their RTP clock. The display
        // layer is more stable when timestamps are valid and monotonic.
        guard candidate.isValid, candidate.timescale > 0, candidate.value >= 0 else {
            return nextTimestamp()
        }
        if let lastPresentationTimestamp,
           CMTimeCompare(candidate, lastPresentationTimestamp) <= 0 {
            return nextTimestamp(after: lastPresentationTimestamp)
        }
        lastPresentationTimestamp = candidate
        return candidate
    }

    private func nextTimestamp(after previous: CMTime? = nil) -> CMTime {
        let base = previous ?? lastPresentationTimestamp
        let timescale: Int32 = max(30, base?.timescale ?? 30)
        let value = (base?.value ?? -1) + 1
        let next = CMTime(value: value, timescale: timescale)
        lastPresentationTimestamp = next
        return next
    }

    private func makeSampleBuffer(
        data: Data,
        formatDescription: CMVideoFormatDescription,
        timestamp: CMTime
    ) -> CMSampleBuffer? {
        guard !data.isEmpty, data.count <= maximumAccessUnitBytes else {
            return nil
        }
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        let replaceStatus = data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else {
                return OSStatus(-1)
            }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: data.count
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: timestamp,
            decodeTimeStamp: .invalid
        )
        var sampleSize = data.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }
        // Annex-B from the camera has no host-clock relationship. Let the
        // sample-buffer renderer show each decoded access unit immediately;
        // otherwise it can hold a valid frame behind an unrelated timebase and
        // appear to freeze while SSH bytes keep arriving.
        markForImmediateDisplay(sampleBuffer)
        return sampleBuffer
    }

    private func markForImmediateDisplay(_ sampleBuffer: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true
        ),
        let attachment = (attachments as NSArray).firstObject as? NSMutableDictionary else {
            return
        }
        attachment[kCMSampleAttachmentKey_DisplayImmediately] = true
    }
}

private struct H264AccessUnit: @unchecked Sendable {
    let nals: [Data]
    let timestamp: CMTime
}

private struct H264ParseMetrics: Sendable {
    let nalCount: Int
    let spsCount: Int
    let ppsCount: Int
    let idrCount: Int
}

private struct H264ParseBatch: @unchecked Sendable {
    let accessUnits: [H264AccessUnit]
    let metrics: H264ParseMetrics
}

/// Bounds MainActor delivery independently from parsing. H.264 access units
/// can be large, and creating an unbounded sequence of UI tasks retains each
/// one until the display layer catches up.
private final class H264FrameDeliveryGate: @unchecked Sendable {
    nonisolated deinit {} // See AGENTS.md: isolated deinit crash before iOS 26.4

    private let lock = NSLock()
    private nonisolated let maximumPendingDeliveries = 4
    private nonisolated(unsafe) var generation: UInt64?
    private nonisolated(unsafe) var pendingDeliveries = 0

    nonisolated func reserve(generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if self.generation != generation {
            self.generation = generation
            pendingDeliveries = 0
        }
        guard pendingDeliveries < maximumPendingDeliveries else { return false }
        pendingDeliveries += 1
        return true
    }

    nonisolated func finish(generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard self.generation == generation else { return }
        pendingDeliveries = max(0, pendingDeliveries - 1)
    }
}

/// Serializes H.264 parsing away from the main actor. Keeping one queue for
/// both transports also preserves packet order while the UI is rendering a
/// previous access unit.
private final class H264StreamParseWorker: @unchecked Sendable {
    nonisolated deinit {} // See AGENTS.md: isolated deinit crash before iOS 26.4

    private let queue = DispatchQueue(label: "com.axonview.h264-parser", qos: .userInitiated)
    private let backlogLock = NSLock()
    // A display-layer frame may contain several megabytes of H.264. Keep the
    // parser queue deliberately bounded, but large enough that a brief
    // display-layer stall does not split the raw Annex-B stream. Dropping one
    // arbitrary chunk loses a NAL and can leave the decoder frozen until an
    // unpredictable later IDR.
    private let maximumPendingJobs = 12
    private nonisolated(unsafe) var pendingJobs = 0
    private nonisolated(unsafe) var resetBeforeNextJob = false
    private nonisolated(unsafe) var generation: UInt64?
    private nonisolated(unsafe) var rtpAssembler = H264RTPAssembler()
    private nonisolated(unsafe) var annexBAssembler = H264AnnexBAssembler()
    private nonisolated(unsafe) var body4FrameTime: Int64 = 0

    /// Returns false once parsing falls behind. The caller can then discard
    /// the damaged partial frame rather than allowing raw H.264 buffers to
    /// grow without bound and trigger an iOS memory termination.
    @discardableResult
    nonisolated func appendRTP(
        _ packet: Data,
        generation: UInt64,
        completion: @escaping @Sendable (H264ParseBatch) -> Void
    ) -> Bool {
        guard reserveJob() else { return false }
        queue.async {
            let shouldReset = self.consumeResetRequest()
            defer { self.finishJob() }
            guard self.prepare(for: generation, forceReset: shouldReset) else { return }
            // Some Body 3 firmware builds omit RTP's marker bit on the last
            // single-NAL or FU-A packet. Repair only that known malformed case
            // so an access unit is delivered immediately instead of waiting
            // for a later timestamp change.
            let accessUnits = self.rtpAssembler.append(
                Body3RTPPacketNormalizer.repairFinalMarkerIfNeeded(packet)
            )
            completion(H264ParseBatch(
                accessUnits: accessUnits,
                metrics: H264ParseMetrics(
                    nalCount: self.rtpAssembler.nalCount,
                    spsCount: self.rtpAssembler.spsCount,
                    ppsCount: self.rtpAssembler.ppsCount,
                    idrCount: self.rtpAssembler.idrCount
                )
            ))
        }
        return true
    }

    @discardableResult
    nonisolated func appendAnnexB(
        _ data: Data,
        generation: UInt64,
        completion: @escaping @Sendable (H264ParseBatch) -> Void
    ) -> Bool {
        guard reserveJob() else { return false }
        queue.async {
            let shouldReset = self.consumeResetRequest()
            defer { self.finishJob() }
            guard self.prepare(for: generation, forceReset: shouldReset) else { return }
            let frames = self.annexBAssembler.append(data)
            let accessUnits = frames.map { nals in
                defer { self.body4FrameTime += 1 }
                return H264AccessUnit(
                    nals: nals,
                    timestamp: CMTime(value: self.body4FrameTime, timescale: 30)
                )
            }
            completion(H264ParseBatch(
                accessUnits: accessUnits,
                metrics: H264ParseMetrics(
                    nalCount: self.annexBAssembler.nalCount,
                    spsCount: self.annexBAssembler.spsCount,
                    ppsCount: self.annexBAssembler.ppsCount,
                    idrCount: self.annexBAssembler.idrCount
                )
            ))
        }
        return true
    }

    private nonisolated func reserveJob() -> Bool {
        backlogLock.lock()
        defer { backlogLock.unlock() }
        guard pendingJobs < maximumPendingJobs else {
            // Any skipped raw chunk can split a NAL. Reset before consuming
            // the next queued unit so decoding resumes only at a new keyframe.
            resetBeforeNextJob = true
            return false
        }
        pendingJobs += 1
        return true
    }

    private nonisolated func consumeResetRequest() -> Bool {
        backlogLock.lock()
        defer { backlogLock.unlock() }
        let reset = resetBeforeNextJob
        resetBeforeNextJob = false
        return reset
    }

    private nonisolated func finishJob() {
        backlogLock.lock()
        pendingJobs = max(0, pendingJobs - 1)
        backlogLock.unlock()
    }

    @discardableResult
    private nonisolated func prepare(for generation: UInt64, forceReset: Bool) -> Bool {
        // Jobs already queued from a prior live session can execute after a
        // new session starts. Never let an old job reset the new assembler.
        if let currentGeneration = self.generation, generation < currentGeneration {
            return false
        }
        guard forceReset || self.generation != generation else { return true }
        self.generation = generation
        rtpAssembler = H264RTPAssembler()
        annexBAssembler = H264AnnexBAssembler()
        body4FrameTime = 0
        return true
    }
}

private struct H264RTPAssembler {
    private(set) var nalCount = 0
    private(set) var spsCount = 0
    private(set) var ppsCount = 0
    private(set) var idrCount = 0
    private var expectedSequence: UInt16?
    private var activeTimestamp: UInt32?
    private var nals: [Data] = []
    private var hasVCL = false
    private var sps = Data()
    private var pps = Data()
    private var fragmentedNAL: Data?
    private var fragmentedTimestamp: UInt32?
    private var frameBytes = 0
    private let maximumNALsPerFrame = 4096

    // A malformed RTP stream can omit a marker bit or keep extending a
    // fragmented NAL forever. Bound both the fragment and the access unit so
    // bad device data cannot grow an iPhone process until it is terminated.
    private let maximumFragmentedNALBytes = 8 * 1024 * 1024
    private let maximumFrameBytes = 8 * 1024 * 1024

    nonisolated init() {}

    mutating func append(_ packet: Data) -> [H264AccessUnit] {
        guard let parsed = RTPPacket(packet) else { return [] }
        var output: [H264AccessUnit] = []

        if let activeTimestamp, activeTimestamp != parsed.timestamp {
            output.append(contentsOf: finishActiveFrame())
            self.activeTimestamp = parsed.timestamp
        } else if activeTimestamp == nil {
            self.activeTimestamp = parsed.timestamp
        }

        let hasGap = expectedSequence.map { $0 != parsed.sequence } ?? false
        expectedSequence = parsed.sequence &+ 1
        if hasGap {
            fragmentedNAL = nil
            fragmentedTimestamp = nil
        }

        for nal in extractNALs(from: parsed.payload, timestamp: parsed.timestamp, hasGap: hasGap) {
            record(nal)
        }

        if parsed.marker {
            output.append(contentsOf: finishActiveFrame())
            activeTimestamp = nil
        }
        return output
    }

    private mutating func extractNALs(from payload: Data, timestamp: UInt32, hasGap: Bool) -> [Data] {
        guard let first = payload.first else { return [] }
        let type = first & 0x1F
        if (1...23).contains(type) {
            guard payload.count <= maximumFragmentedNALBytes else {
                discardActiveFrame()
                return []
            }
            return [payload]
        }

        if type == 24 {
            var result: [Data] = []
            var offset = 1
            while offset + 2 <= payload.count {
                let size = Int(payload[offset]) << 8 | Int(payload[offset + 1])
                offset += 2
                guard size > 0, size <= maximumFragmentedNALBytes,
                      offset + size <= payload.count else { break }
                result.append(payload.subdata(in: offset..<(offset + size)))
                offset += size
            }
            return result
        }

        guard type == 28, payload.count >= 2, !hasGap else { return [] }
        let fuHeader = payload[1]
        let isStart = fuHeader & 0x80 != 0
        let isEnd = fuHeader & 0x40 != 0
        if isStart {
            let header = (first & 0xE0) | (fuHeader & 0x1F)
            let fragment = Data([header]) + payload.dropFirst(2)
            guard fragment.count <= maximumFragmentedNALBytes else {
                discardActiveFrame()
                return []
            }
            fragmentedNAL = fragment
            fragmentedTimestamp = timestamp
        } else if fragmentedTimestamp == timestamp, var fragmentedNAL {
            let fragmentBytes = payload.count - 2
            guard fragmentBytes >= 0,
                  fragmentedNAL.count + fragmentBytes <= maximumFragmentedNALBytes else {
                self.fragmentedNAL = nil
                self.fragmentedTimestamp = nil
                return []
            }
            fragmentedNAL.append(payload.dropFirst(2))
            self.fragmentedNAL = fragmentedNAL
        } else {
            return []
        }

        if isEnd, fragmentedTimestamp == timestamp, let nal = fragmentedNAL {
            self.fragmentedNAL = nil
            self.fragmentedTimestamp = nil
            return [nal]
        }
        return []
    }

    private mutating func record(_ nal: Data) {
        guard let first = nal.first else { return }
        guard nals.count < maximumNALsPerFrame else {
            discardActiveFrame()
            return
        }
        guard frameBytes + nal.count <= maximumFrameBytes else {
            discardActiveFrame()
            return
        }
        frameBytes += nal.count
        nalCount += 1
        switch first & 0x1F {
        case 7:
            sps = nal
            spsCount += 1
        case 8:
            pps = nal
            ppsCount += 1
        case 5:
            idrCount += 1
        default: break
        }
        if (first & 0x1F) == 1 || (first & 0x1F) == 5 { hasVCL = true }
        nals.append(nal)
    }

    private mutating func finishActiveFrame() -> [H264AccessUnit] {
        defer {
            nals = []
            hasVCL = false
            fragmentedNAL = nil
            fragmentedTimestamp = nil
            frameBytes = 0
        }
        guard hasVCL, let timestamp = activeTimestamp else { return [] }
        var frame = nals
        let isIDR = frame.contains { ($0.first ?? 0) & 0x1F == 5 }
        if isIDR, !sps.isEmpty, !frame.contains(where: { ($0.first ?? 0) & 0x1F == 7 }) {
            frame.insert(sps, at: 0)
        }
        if isIDR, !pps.isEmpty, !frame.contains(where: { ($0.first ?? 0) & 0x1F == 8 }) {
            frame.insert(pps, at: min(frame.count, 1))
        }
        return [H264AccessUnit(nals: frame, timestamp: CMTime(value: Int64(timestamp), timescale: 90_000))]
    }

    private mutating func discardActiveFrame() {
        nals.removeAll(keepingCapacity: false)
        hasVCL = false
        frameBytes = 0
        fragmentedNAL = nil
        fragmentedTimestamp = nil
    }
}

private enum Body3RTPPacketNormalizer {
    static func repairFinalMarkerIfNeeded(_ packet: Data) -> Data {
        guard packet.count >= 13,
              packet[0] >> 6 == 2,
              packet[1] & 0x80 == 0 else {
            return packet
        }

        var payloadOffset = 12 + Int(packet[0] & 0x0F) * 4
        guard payloadOffset < packet.count else { return packet }
        if packet[0] & 0x10 != 0 {
            guard payloadOffset + 4 <= packet.count else { return packet }
            let extensionLength = Int(packet[payloadOffset + 2]) << 8 | Int(packet[payloadOffset + 3])
            payloadOffset += 4 + extensionLength * 4
        }

        let padding = packet[0] & 0x20 != 0 ? Int(packet[packet.count - 1]) : 0
        // A malformed RTP padding byte can be larger than the datagram. Do
        // not subtract it before validating or Swift's checked Int arithmetic
        // traps, taking down the app before the packet can be discarded.
        guard padding <= packet.count else { return packet }
        let payloadEnd = packet.count - padding
        guard padding < packet.count, payloadOffset < payloadEnd else { return packet }

        let nalType = packet[payloadOffset] & 0x1F
        let isFinalPacket: Bool
        switch nalType {
        case 1...5:
            isFinalPacket = true
        case 28 where payloadOffset + 1 < payloadEnd:
            isFinalPacket = packet[payloadOffset + 1] & 0x40 != 0
        default:
            isFinalPacket = false
        }
        guard isFinalPacket else { return packet }

        var repaired = packet
        repaired[1] |= 0x80
        return repaired
    }
}

private struct RTPPacket {
    let sequence: UInt16
    let timestamp: UInt32
    let marker: Bool
    let payload: Data

    init?(_ data: Data) {
        guard data.count >= 12, data[0] >> 6 == 2 else { return nil }
        let csrcCount = Int(data[0] & 0x0F)
        var offset = 12 + (4 * csrcCount)
        guard offset <= data.count else { return nil }
        if data[0] & 0x10 != 0 {
            guard offset + 4 <= data.count else { return nil }
            let extensionWords = Int(data[offset + 2]) << 8 | Int(data[offset + 3])
            offset += 4 + (extensionWords * 4)
        }
        let padding = data[0] & 0x20 != 0 ? Int(data[data.count - 1]) : 0
        // Validate padding before calculating `end`; otherwise a corrupt RTP
        // datagram can trigger an Int underflow and crash the process.
        guard padding <= data.count else { return nil }
        let end = data.count - padding
        guard offset < end else { return nil }
        sequence = UInt16(data[2]) << 8 | UInt16(data[3])
        timestamp = UInt32(data[4]) << 24 | UInt32(data[5]) << 16 | UInt32(data[6]) << 8 | UInt32(data[7])
        marker = data[1] & 0x80 != 0
        payload = data.subdata(in: offset..<end)
    }
}

struct H264AnnexBAssembler {
    private(set) var nalCount = 0
    private(set) var spsCount = 0
    private(set) var ppsCount = 0
    private(set) var idrCount = 0
    private var buffer = Data()
    private var frames = H264AccessUnitBuilder()
    private let maximumBufferedBytes = 4 * 1024 * 1024
    private let maximumFramesPerAppend = 256

    nonisolated init() {}

    mutating func append(_ data: Data) -> [[Data]] {
        guard data.count <= maximumBufferedBytes else {
            buffer = Data(data.suffix(3))
            frames = H264AccessUnitBuilder()
            return []
        }
        // Do not temporarily double the retained raw stream when a camera
        // sends a large chunk immediately after an incomplete NAL.
        if buffer.count + data.count > maximumBufferedBytes {
            buffer = Data(buffer.suffix(3))
            frames = H264AccessUnitBuilder()
        }
        buffer.append(data)
        let markers = startCodes(in: buffer)
        guard !markers.isEmpty else {
            // Retain only a possible split 00 00 01/00 00 00 01 prefix. This
            // avoids accumulating arbitrary non-Annex-B data forever.
            if buffer.count > 3 { buffer = Data(buffer.suffix(3)) }
            return []
        }
        if markers[0].offset > 0 {
            // `Data.removeFirst` can preserve a non-zero collection startIndex.
            // The scanner below intentionally uses zero-based integer offsets,
            // so always materialize a new Data value after consuming bytes.
            buffer = Data(buffer.dropFirst(markers[0].offset))
        }

        let adjustedMarkers = startCodes(in: buffer)
        guard adjustedMarkers.count >= 2 else {
            // A corrupt feed can contain a start code followed by no next
            // delimiter. Bound that incomplete NAL so it cannot cause a
            // memory-pressure termination on iPhone.
            if buffer.count > maximumBufferedBytes {
                buffer = Data(buffer.suffix(3))
                frames = H264AccessUnitBuilder()
            }
            return []
        }
        var output: [[Data]] = []
        for index in 0..<(adjustedMarkers.count - 1) {
            guard output.count < maximumFramesPerAppend else {
                buffer = Data(buffer.suffix(3))
                frames = H264AccessUnitBuilder()
                return output
            }
            let start = adjustedMarkers[index].offset + adjustedMarkers[index].length
            let end = adjustedMarkers[index + 1].offset
            guard start < end else { continue }
            appendNAL(buffer.subdata(in: start..<end), into: &output)
        }
        buffer = Data(buffer.dropFirst(adjustedMarkers[adjustedMarkers.count - 1].offset))
        return output
    }

    mutating func finish() -> [[Data]] {
        let markers = startCodes(in: buffer)
        guard !markers.isEmpty else {
            buffer.removeAll(keepingCapacity: false)
            return []
        }
        if markers[0].offset > 0 {
            buffer = Data(buffer.dropFirst(markers[0].offset))
        }

        let adjustedMarkers = startCodes(in: buffer)
        var output: [[Data]] = []
        for index in adjustedMarkers.indices {
            guard output.count < maximumFramesPerAppend else { break }
            let start = adjustedMarkers[index].offset + adjustedMarkers[index].length
            let end = index + 1 < adjustedMarkers.count ? adjustedMarkers[index + 1].offset : buffer.count
            guard start < end else { continue }
            appendNAL(buffer.subdata(in: start..<end), into: &output)
        }
        output.append(contentsOf: frames.finish())
        buffer.removeAll(keepingCapacity: false)
        return output
    }

    private mutating func appendNAL(_ nal: Data, into output: inout [[Data]]) {
        guard let first = nal.first else { return }
        nalCount += 1
        switch first & 0x1F {
        case 7: spsCount += 1
        case 8: ppsCount += 1
        case 5: idrCount += 1
        default: break
        }
        output.append(contentsOf: frames.append(nal))
    }

    private func startCodes(in data: Data) -> [(offset: Int, length: Int)] {
        var results: [(offset: Int, length: Int)] = []
        var index = 0
        while index + 3 <= data.count {
            if index + 4 <= data.count,
               data[index] == 0, data[index + 1] == 0, data[index + 2] == 0, data[index + 3] == 1 {
                results.append((index, 4))
                index += 4
            } else if data[index] == 0, data[index + 1] == 0, data[index + 2] == 1 {
                results.append((index, 3))
                index += 3
            } else {
                index += 1
            }
        }
        return results
    }
}

private struct H264AccessUnitBuilder {
    private var current: [Data] = []
    private var currentBytes = 0
    private var hasVCL = false
    private var sps = Data()
    private var pps = Data()
    private let maximumFrameBytes = 8 * 1024 * 1024
    private let maximumNalsPerFrame = 2048

    mutating func append(_ nal: Data) -> [[Data]] {
        guard let first = nal.first else { return [] }
        let type = first & 0x1F
        var output: [[Data]] = []

        if type == 9 {
            output.append(contentsOf: finish())
            return output
        }
        if type == 7 || type == 8 {
            output.append(contentsOf: finish())
            guard nal.count <= 1 * 1024 * 1024 else { return output }
            if type == 7 { sps = nal } else { pps = nal }
            return output
        }
        guard type == 1 || type == 5 else {
            if !current.isEmpty,
               current.count < maximumNalsPerFrame,
               currentBytes + nal.count <= maximumFrameBytes {
                current.append(nal)
                currentBytes += nal.count
            }
            return output
        }

        let firstSlice = H264BitReader.firstMacroblock(in: nal)
        let startsFrame = firstSlice == 0 || (firstSlice == nil && hasVCL)
        if startsFrame { output.append(contentsOf: finish()) }
        guard current.count < maximumNalsPerFrame,
              currentBytes + nal.count <= maximumFrameBytes else {
            current = []
            currentBytes = 0
            hasVCL = false
            return output
        }
        current.append(nal)
        currentBytes += nal.count
        hasVCL = true
        return output
    }

    mutating func finish() -> [[Data]] {
        defer {
            current = []
            currentBytes = 0
            hasVCL = false
        }
        guard hasVCL else { return [] }
        var nals = current
        let isIDR = nals.contains { ($0.first ?? 0) & 0x1F == 5 }
        if isIDR, !sps.isEmpty { nals.insert(sps, at: 0) }
        if isIDR, !pps.isEmpty { nals.insert(pps, at: min(nals.count, 1)) }
        return [nals]
    }
}

private struct H264BitReader {
    private var bytes: [UInt8]
    private var bitOffset = 0

    init(_ data: Data) {
        var output: [UInt8] = []
        var zeroes = 0
        for byte in data.dropFirst() {
            if zeroes >= 2, byte == 3 {
                zeroes = 0
                continue
            }
            output.append(byte)
            zeroes = byte == 0 ? zeroes + 1 : 0
        }
        bytes = output
    }

    static func firstMacroblock(in nal: Data) -> Int? {
        var reader = H264BitReader(nal)
        return reader.readUnsignedExpGolomb()
    }

    private mutating func readBit() -> UInt8? {
        guard bitOffset < bytes.count * 8 else { return nil }
        defer { bitOffset += 1 }
        return (bytes[bitOffset / 8] >> (7 - (bitOffset % 8))) & 1
    }

    private mutating func readUnsignedExpGolomb() -> Int? {
        var zeroes = 0
        while let bit = readBit(), bit == 0 {
            zeroes += 1
            if zeroes > 30 { return nil }
        }
        guard zeroes <= 30 else { return nil }
        var value = 1
        for _ in 0..<zeroes {
            guard let bit = readBit() else { return nil }
            value = (value << 1) | Int(bit)
        }
        return value - 1
    }
}

private nonisolated final class RTPDatagramReceiver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.axonview.rtp", qos: .userInitiated)
    // Body 3 sends native IPv4 RTP directly to the phone. A POSIX datagram
    // socket is deliberately used here instead of Network.framework's
    // connection listener: it binds INADDR_ANY, which accepts packets arriving
    // on the Wi-Fi interface even when Network.framework selects a different
    // scoped path for the same port.
    private let stateLock = NSLock()
    private var socketFD: Int32?
    private var generation = UUID()

    func start(
        localAddress: String,
        port: UInt16,
        onDatagram: @escaping @Sendable (Data) -> Void
    ) async throws {
        stop()
        guard port >= 1024 else { throw LiveViewError.invalidPort }
        _ = localAddress
        // The previous loop runs on this serial queue and closes its own
        // socket when it ends. Wait for that before binding the port again.
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            throw LiveViewError.receiverBindFailed(errno: errno)
        }
        var reuse: Int32 = 1
        _ = withUnsafePointer(to: &reuse) {
            Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, $0, socklen_t(MemoryLayout<Int32>.size))
        }
        var receiveBuffer: Int32 = 1024 * 1024
        _ = withUnsafePointer(to: &receiveBuffer) {
            Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVBUF, $0, socklen_t(MemoryLayout<Int32>.size))
        }
        var timeout = timeval(tv_sec: 0, tv_usec: 200_000)
        _ = withUnsafePointer(to: &timeout) {
            Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let bindError = errno
            Darwin.close(fd)
            throw LiveViewError.receiverBindFailed(errno: bindError)
        }

        stateLock.lock()
        let token = UUID()
        generation = token
        socketFD = fd
        stateLock.unlock()
        // The loop owns the descriptor, so it must run even if this object is
        // released first.
        queue.async {
            self.receiveLoop(fd: fd, generation: token, onDatagram: onDatagram)
        }
    }

    func stop() {
        stateLock.lock()
        defer { stateLock.unlock() }
        generation = UUID()
        // Only wake the receive loop. Closing here would let iOS hand the same
        // number to another file or socket while the loop may still use it.
        if let fd = socketFD { _ = Darwin.shutdown(fd, SHUT_RDWR) }
        socketFD = nil
    }

    private func receiveLoop(
        fd: Int32,
        generation token: UUID,
        onDatagram: @escaping @Sendable (Data) -> Void
    ) {
        defer {
            stateLock.lock()
            if socketFD == fd, generation == token { socketFD = nil }
            Darwin.close(fd)
            stateLock.unlock()
        }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while isCurrent(fd: fd, generation: token) {
            var source = sockaddr_storage()
            var sourceLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = buffer.withUnsafeMutableBytes { bytes in
                withUnsafeMutablePointer(to: &source) { sourcePointer in
                    sourcePointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(fd, bytes.baseAddress, bytes.count, 0, $0, &sourceLength)
                    }
                }
            }
            if count > 0 {
                onDatagram(Data(buffer[0..<count]))
                continue
            }
            if count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                break
            }
        }
    }

    private func isCurrent(fd: Int32, generation token: UUID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return socketFD == fd && generation == token
    }
}

private enum WiFiAddress {
    static func localIPv4Address() -> String? {
        var interfacePointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfacePointer) == 0, let first = interfacePointer else { return nil }
        defer { freeifaddrs(interfacePointer) }

        var candidates: [(name: String, address: String)] = []

        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(pointer.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let address = pointer.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                address,
                socklen_t(address.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 else {
                continue
            }
            let ip = String(cString: host)
            guard !ip.hasPrefix("127.") else { continue }
            let name = String(cString: pointer.pointee.ifa_name)
            // en0 is the normal iPhone Wi-Fi interface. Keep bridge/en1 as
            // fallbacks for hotspot and newer device network layouts, while
            // excluding cellular (pdp_ip*), VPN (utun*), and loopback paths.
            guard name == "en0" || name == "en1" || name.hasPrefix("bridge") else { continue }
            candidates.append((name: name, address: ip))
        }
        return candidates.first(where: { $0.name == "en0" })?.address
            ?? candidates.first(where: { $0.name == "en1" })?.address
            ?? candidates.first(where: { $0.name.hasPrefix("bridge") })?.address
    }
}

private enum LiveViewError: LocalizedError {
    case invalidPort
    case receiverStopped
    case receiverPortMismatch
    case receiverBindFailed(errno: Int32)
    case parserOverloaded

    var errorDescription: String? {
        switch self {
        case .invalidPort: "無效的 RTP 連接埠。"
        case .receiverStopped: "即時畫面接收器已停止。"
        case .receiverPortMismatch: "iPhone 無法綁定 Body 3 RTP 接收埠。"
        case .receiverBindFailed(let code): "Body 3 UDP 接收器無法建立或綁定（errno \(code)）：\(String(cString: strerror(code)))。"
        case .parserOverloaded: "H.264 資料量超過 iPhone 即時處理速度，已安全停止；請重新啟動即時畫面。"
        }
    }
}

private nonisolated final class ContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false

    func resume<T>(_ continuation: CheckedContinuation<T, Error>, with result: Result<T, Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard !didResume else { return }
        didResume = true
        continuation.resume(with: result)
    }
}
