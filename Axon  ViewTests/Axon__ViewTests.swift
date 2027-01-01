//
//  Axon__ViewTests.swift
//  Axon  ViewTests
//
//  Created by 小白 on 2026/7/25.
//

import AVFoundation
import CoreVideo
import NIOCore
import Testing
import UIKit
@testable import Citadel
@testable import EvidenceVideo

struct Axon__ViewTests {

    @Test func watchPreviewNeedsLiveRequestAndNeverRepliesWithStaleImage() {
        var cache = EvidenceWatchPreviewCache()
        let now = Date(timeIntervalSince1970: 1000)
        let image = Data([0xFF, 0xD8, 0xFF, 0xD9])
        #expect(cache.request(at: now)["jpeg"] == nil)
        cache.setAllowed(true)
        #expect(!cache.wantsFrames(at: now))
        cache.store(image, at: now)
        #expect(cache.request(at: now)["jpeg"] == nil)
        cache.store(image, at: now)
        #expect(cache.request(at: now.addingTimeInterval(1))["jpeg"] as? Data == image)
        #expect(cache.request(at: now.addingTimeInterval(3))["jpeg"] == nil)
        #expect(!cache.wantsFrames(at: now.addingTimeInterval(6)))
    }

    @Test func watchPreviewRevocationResetAndBoundsDiscardCachedImage() {
        var cache = EvidenceWatchPreviewCache()
        let now = Date()
        let image = Data([1, 2, 3])
        cache.setAllowed(true)
        _ = cache.request(at: now)
        cache.store(Data(count: EvidenceWatchPreviewCache.maximumBytes + 1), at: now)
        #expect(cache.request(at: now)["jpeg"] == nil)
        cache.store(image, at: now)
        cache.clearFrame()
        #expect(cache.request(at: now)["jpeg"] == nil)
        cache.store(image, at: now)
        cache.setAllowed(false)
        #expect(!cache.wantsFrames(at: now))
        cache.setAllowed(true)
        #expect(cache.request(at: now)["jpeg"] == nil)
        cache.store(image, at: now)
        cache.endRequests()
        #expect(!cache.wantsFrames(at: now))
        #expect(cache.request(at: now)["jpeg"] == nil)
        #expect(cache.wantsFrames(at: now))
    }

    @Test func watchPreviewSkipsKnownPictureWithoutExtendingLease() {
        var cache = EvidenceWatchPreviewCache()
        let now = Date(timeIntervalSince1970: 1000)
        cache.setAllowed(true)
        _ = cache.request(at: now)
        cache.store(Data([1]), at: now)
        let first = cache.request(at: now)
        let id = first["id"] as? Int
        #expect(id != nil)
        #expect(first["age"] as? Double == 0)
        let repeated = cache.request(at: now.addingTimeInterval(1), after: id)
        #expect(repeated["unchanged"] as? Bool == true)
        #expect(repeated["jpeg"] == nil)
        cache.store(Data([2]), at: now.addingTimeInterval(2))
        let next = cache.reply(at: now.addingTimeInterval(2), after: id)
        #expect(next["jpeg"] as? Data == Data([2]))
        #expect(next["id"] as? Int != id)
        // Only a request renews the lease (last one was at +1 second).
        #expect(!cache.wantsFrames(at: now.addingTimeInterval(4)))
        cache.setAllowed(false, deniedStatus: "locked")
        #expect(cache.request(at: now)["status"] as? String == "locked")
        #expect(!cache.wantsFrames(at: now))
    }

    @Test func watchRelayAnswersIdleAndDeniedRequestsImmediately() async {
        let relay = EvidenceWatchRelay()
        let start = ContinuousClock.now
        relay.setAllowed(true)
        #expect(await relay.requestPreview()["status"] != nil)
        relay.setAllowed(false)
        #expect(await relay.requestPreview()["status"] != nil)
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    @Test func thumbnailQueueStaysBoundedAndKeepsNewestRows() {
        struct Row: Identifiable { let id: String }
        var queue = AxonThumbnailQueue<Row>(capacity: 3)
        for id in ["a", "b", "b", "c", "d"] { queue.enqueue(Row(id: id)) }
        #expect(queue.waiting.map(\.id) == ["b", "c", "d"])
        #expect(!queue.isPending("a"))
        #expect(queue.startNext()?.id == "b")
        #expect(queue.startNext() == nil)
        queue.enqueue(Row(id: "b"))
        #expect(queue.waiting.map(\.id) == ["c", "d"])
        queue.finishInFlight()
        #expect(!queue.isPending("b"))
        #expect(queue.startNext()?.id == "c")
        queue.removeAll()
        #expect(!queue.isPending("c") && queue.startNext() == nil)
    }

    @MainActor @Test func screenStaysAwakeUntilEveryOwnerReleases() {
        EvidenceScreenAwake.hold("test-live")
        EvidenceScreenAwake.hold("test-download")
        EvidenceScreenAwake.release("test-download")
        #expect(UIApplication.shared.isIdleTimerDisabled)
        EvidenceScreenAwake.release("test-live")
        #expect(EvidenceScreenAwake.owners.isEmpty)
        #expect(!UIApplication.shared.isIdleTimerDisabled)
    }

    @MainActor @Test func watchJPEGFitsPreviewBounds() throws {
        var created: CVPixelBuffer?
        let result = CVPixelBufferCreate(kCFAllocatorDefault, 1280, 720,
            kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
        #expect(result == kCVReturnSuccess)
        let buffer = try #require(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        if let address = CVPixelBufferGetBaseAddress(buffer) {
            memset(address, 127, CVPixelBufferGetDataSize(buffer))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let data = try #require(EvidenceWatchFrameEncoder().encode(buffer))
        let image = try #require(UIImage(data: data))
        #expect(image.size.width == 320)
        #expect(image.size.height == 180)
        #expect(data.count <= EvidenceWatchPreviewCache.maximumBytes)
    }

    @Test func execCompletionAllowsPeerToCloseFirst() async throws {
        var performed = false
        var closes = 0
        try await SSHExecChannelLifecycle.run(perform: {
            performed = true
        }, close: {
            closes += 1
            throw ChannelError.alreadyClosed
        })
        #expect(performed)
        #expect(closes == 1)
    }

    @Test func execCompletionPreservesOriginalFailureAndCancellation() async {
        for original: Error in [ChannelError.eof, SSHClient.CommandFailed(exitCode: 7), CancellationError()] {
            var closes = 0
            do {
                try await SSHExecChannelLifecycle.run(perform: {
                    throw original
                }, close: {
                    closes += 1
                    throw ChannelError.alreadyClosed
                })
                Issue.record("Command failure must not become success")
            } catch {
                #expect(String(reflecting: error) == String(reflecting: original))
            }
            #expect(closes == 1)
        }
    }

    @Test func execCompletionDoesNotIgnoreOtherCloseFailures() async {
        do {
            try await SSHExecChannelLifecycle.run(perform: {}, close: {
                throw ChannelError.inputClosed
            })
            Issue.record("Only an already-closed cleanup is benign")
        } catch {
            #expect((error as? ChannelError) == .inputClosed)
        }
    }

    @Test func body3CompletedPartialIsVerifiedHashedAndSaved() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let temporary = folder.appendingPathComponent("video.part")
        let destination = folder.appendingPathComponent("video.mp4")
        try Data("abc".utf8).write(to: temporary)
        let result = try Body3DownloadCompletion.finish(
            temporary: temporary, destination: destination, expectedBytes: 3
        )
        #expect(result.bytes == 3)
        #expect(result.localURL == destination)
        #expect(result.sha256 == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(try Data(contentsOf: destination) == Data("abc".utf8))
        #expect(!FileManager.default.fileExists(atPath: temporary.path))
    }

    @Test func body3OnlyRecoversTypedEOFWithExactlyAllBytes() {
        for error in [ChannelError.alreadyClosed, .inputClosed, .eof] {
            #expect(Body3DownloadCompletion.canFinishAfterStreamError(
                error, receivedBytes: 19_100_000, expectedBytes: 19_100_000,
                localBytes: 19_100_000, hasStandardError: false
            ))
            for (received, local, stderr): (Int64, Int64, Bool) in [
                (19_099_999, 19_099_999, false), (19_100_001, 19_100_001, false),
                (19_100_000, 19_099_999, false), (19_100_000, 19_100_000, true)
            ] {
                #expect(!Body3DownloadCompletion.canFinishAfterStreamError(
                    error, receivedBytes: received, expectedBytes: 19_100_000,
                    localBytes: local, hasStandardError: stderr
                ))
            }
        }
        for error: Error in [ChannelError.ioOnClosedChannel, SSHClient.CommandFailed(exitCode: 1),
                             CocoaError(.fileWriteOutOfSpace), CancellationError()] {
            #expect(!Body3DownloadCompletion.canFinishAfterStreamError(
                error, receivedBytes: 3, expectedBytes: 3, localBytes: 3, hasStandardError: false
            ))
        }
    }

    @Test func body3IncompleteOrOversizedPartialCannotReplaceCompletedVideo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let temporary = folder.appendingPathComponent("video.part")
        let destination = folder.appendingPathComponent("video.mp4")
        try Data("previous".utf8).write(to: destination)
        try Data("abc".utf8).write(to: temporary)
        for expected: Int64 in [-1, 2, 4] {
            #expect(throws: CocoaError.self) {
                try Body3DownloadCompletion.finish(
                    temporary: temporary, destination: destination, expectedBytes: expected
                )
            }
            #expect(try Data(contentsOf: destination) == Data("previous".utf8))
            #expect(try Data(contentsOf: temporary) == Data("abc".utf8))
        }
    }

    @Test func body3LocalSaveFailureKeepsCompletePartialForRetry() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let temporary = folder.appendingPathComponent("video.part")
        let destination = folder.appendingPathComponent("missing/video.mp4")
        try Data("abc".utf8).write(to: temporary)
        #expect(throws: (any Error).self) {
            try Body3DownloadCompletion.finish(
                temporary: temporary, destination: destination, expectedBytes: 3
            )
        }
        #expect(try Data(contentsOf: temporary) == Data("abc".utf8))
    }

    @Test func body3UsesHostnameDespiteConflictingPersistentSerial() {
        let output = "HOSTNAME|X60TEST001\r\nSERIAL|X60TEST002\r\nAXON_DEVICE\r\n"
        #expect(Body3ConfigurationDecoder.serialNumber(from: output) == "X60TEST001")
        #expect(Body3ConfigurationDecoder.hostname(from: output) == "X60TEST001")
        #expect(Body3ConfigurationDecoder.serialNumber(from: "SERIAL|X60TEST002\n") == nil)
    }

    @Test func body3MediaListAcceptsPTYCRLFAndPreservesQuotedPaths() throws {
        let output = "\u{1B}[32mMEDIA_SCAN|START\u{1B}[0m\r\n" +
            "FILE|123|1720000000|/data/evidences/older/video.mp4\r\n" +
            "FILE|456|1720000001|/data/evidences/event one's/video.mp4\r\n" +
            "MEDIA_SCAN|DONE|2\r\n~ # "
        let files = try Body3MediaListing.parse(output)
        #expect(files.count == 2)
        #expect(files[0].size == 456)
        #expect(files[0].remotePath == "/data/evidences/event one's/video.mp4")
        #expect(files[1].remotePath == "/data/evidences/older/video.mp4")
    }

    @Test func body3MediaListRejectsTruncationAndUnsafeRows() throws {
        #expect(throws: Body3SSHError.self) {
            try Body3MediaListing.parse("FILE|123|1720000000|/data/evidences/a/video.mp4\r\n")
        }
        #expect(throws: Body3SSHError.self) {
            try Body3MediaListing.parse("MEDIA_SCAN|DONE|1\n")
        }
        for path in ["/etc/passwd", "/data/evidences/../secret.mp4"] {
            #expect(throws: Body3SSHError.self) {
                try Body3MediaListing.parse("FILE|1|1|\(path)\nMEDIA_SCAN|DONE|1\n")
            }
        }
        #expect(throws: Body3SSHError.self) {
            try Body3MediaListing.parse("MEDIA_SCAN|ERROR|STAT_FAILED\r\n")
        }
        #expect(try Body3MediaListing.parse("MEDIA_SCAN|DONE|0\r\n").isEmpty)
    }

    @Test func body3LiveFailureSurvivesPTYLineEndings() {
        #expect(Body3Command.liveViewFailure(in: "LIVEVIEW_FAILED|WIFI_NOT_READY\r\n") == "設備 Wi-Fi 尚未就緒")
        #expect(Body3Command.liveViewFailure(in: "LIVEVIEW_OK\r\n") == nil)
    }

    @Test func licenseKeysNormalizeWithoutPersistingFormattingMistakes() {
        let compact = "axonej5p2f2qurz9hsa"
        #expect(LicenseKeyFormat.normalized(compact) == "AXON-EJ5P2-F2QUR-Z9HSA")
        #expect(LicenseKeyFormat.isValid(compact))
        #expect(LicenseKeyFormat.isValid("AXON-EJ5P2-F2QUR-Z9HSA"))
        #expect(!LicenseKeyFormat.isValid("AXON-OOOOO-11111-Z9HSA"))
    }

    @Test func minimumAppVersionUsesNumericComponentComparison() {
        #expect(LicenseVersion.isOlder("1.0", than: "1.0.1"))
        #expect(!LicenseVersion.isOlder("1.10", than: "1.2"))
        #expect(!LicenseVersion.isOlder("2.0", than: "2.0.0"))
    }

    @Test func cachedSingleCameraEntitlementMigratesToCameraAllowlist() throws {
        let legacy = Data(#"{"active":true,"licenseStatus":"active","termKind":"permanent","expiresAt":null,"camera":{"model":"BODY 4","serial":"D01LEGACY1"},"serverTime":0,"minimumAppVersion":null,"supportURL":null,"announcements":[]}"#.utf8)
        let entitlement = try JSONDecoder().decode(LicenseEntitlement.self, from: legacy)
        let expected = try #require(LicenseCameraIdentity(model: "BODY 4", serial: "D01LEGACY1"))

        #expect(entitlement.cameras == [expected])

        let encoded = try JSONEncoder().encode(entitlement)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect((object["cameras"] as? [[String: Any]])?.count == 1)
        #expect(object["camera"] != nil)
    }

    @Test func multiCameraEntitlementRoundTripsAllRegisteredDevices() throws {
        let body3 = try #require(LicenseCameraIdentity(model: "BODY 3", serial: "X60TEST456"))
        let body4 = try #require(LicenseCameraIdentity(model: "BODY 4", serial: "D01TEST123"))
        let secondBody4 = try #require(LicenseCameraIdentity(model: "BODY 4", serial: "D01SECOND789"))
        let cameras = [body3, body4, secondBody4]
        let entitlement = LicenseEntitlement(
            active: true,
            licenseStatus: "active",
            termKind: "permanent",
            expiresAt: nil,
            cameras: cameras,
            serverTime: Date(),
            minimumAppVersion: nil,
            supportURL: nil,
            announcements: []
        )

        let decoded = try JSONDecoder().decode(
            LicenseEntitlement.self,
            from: JSONEncoder().encode(entitlement)
        )
        #expect(decoded.cameras == cameras)
    }

    @MainActor @Test func finiteExpiryOverridesStalePermanentTermAndShowsLocalTime() throws {
        let camera = try #require(LicenseCameraIdentity(model: "BODY 4", serial: "D01TEST123"))
        let expiry = try #require(ISO8601DateFormatter().date(from: "2026-09-30T09:56:00Z"))
        let entitlement = LicenseEntitlement(
            active: true,
            licenseStatus: "active",
            termKind: "permanent",
            expiresAt: expiry,
            cameras: [camera],
            serverTime: Date(),
            minimumAppVersion: nil,
            supportURL: nil,
            announcements: []
        )

        #expect(LicenseService.expirationSummary(for: entitlement, timeZone: TimeZone(secondsFromGMT: 8 * 60 * 60)!) == "到期時間 2026年9月30日 17:56")
    }

    @Test func annexBParserRebasesBufferAcrossSplitStartCodes() {
        let stream = Data([
            0x00, 0x00, 0x00, 0x01, 0x09, 0x10,
            0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x80, 0x0A,
            0x00, 0x00, 0x00, 0x01, 0x68, 0xCE,
            0x00, 0x00, 0x00, 0x01, 0x65, 0x80,
            0x00, 0x00, 0x00, 0x01, 0x09, 0x10
        ])
        let chunkSizes = [1, 2, 3, 5, 7]
        var parser = H264AnnexBAssembler()
        var accessUnits: [[Data]] = []
        var offset = 0
        var chunkIndex = 0

        while offset < stream.count {
            let length = min(chunkSizes[chunkIndex % chunkSizes.count], stream.count - offset)
            accessUnits.append(contentsOf: parser.append(stream.subdata(in: offset..<(offset + length))))
            offset += length
            chunkIndex += 1
        }
        accessUnits.append(contentsOf: parser.finish())

        #expect(accessUnits.count == 1)
        #expect(accessUnits[0].map { ($0.first ?? 0) & 0x1F } == [7, 8, 5])
    }

    @Test func preciseScannerUsesActualIPv4SubnetBoundaries() {
        let slash25 = IPv4SubnetScanPlan.hostAddresses(
            localAddress: "192.168.10.130",
            prefixLength: 25
        )
        #expect(slash25.first == "192.168.10.129")
        #expect(slash25.last == "192.168.10.254")
        #expect(!slash25.contains("192.168.10.130"))
        #expect(!slash25.contains("192.168.10.1"))

        let slash30 = IPv4SubnetScanPlan.hostAddresses(
            localAddress: "10.20.30.1",
            prefixLength: 30
        )
        #expect(slash30 == ["10.20.30.2"])

        let linkLocal = IPv4SubnetScanPlan.hostAddresses(
            localAddress: "169.254.50.3",
            prefixLength: 16
        )
        #expect(linkLocal.first == "169.254.50.1")
        #expect(linkLocal.last == "169.254.50.254")
        #expect(!linkLocal.contains("169.254.0.1"))
    }

    @MainActor
    @Test func visibleMediaRowsCanRequestBoundedRemoteThumbnails() {
        let body3 = Body3Manager()
        let body4 = Body4Manager()
        let path = "/data/evidences/test-evidence/video.mp4"

        #expect(body3.shouldLoadInlineThumbnail(for: Body3MediaFile(
            remotePath: path,
            size: 1,
            modifiedAt: nil
        )))
        #expect(body4.shouldLoadInlineThumbnail(for: Body4MediaFile(
            remotePath: path,
            size: 1,
            modifiedAt: nil
        )))
    }

    @Test func interruptedDownloadUsesStablePartialFileAndExactOffset() {
        let path = "/data/evidences/example/video.mp4"
        let firstName = AxonResumableDownload.partialFileName(for: path)
        let secondName = AxonResumableDownload.partialFileName(for: path)

        #expect(firstName == secondName)
        #expect(firstName.hasSuffix(".part"))
        #expect(firstName != AxonResumableDownload.partialFileName(for: path + ".other"))

        let quotedPath = "'/data/evidences/example/video.mp4'"
        #expect(AxonResumableDownload.streamCommand(quotedRemotePath: quotedPath, offset: 0) == "cat -- \(quotedPath)")
        let resumed = AxonResumableDownload.streamCommand(quotedRemotePath: quotedPath, offset: 1_048_576)
        #expect(resumed.contains("tail -c +1048577"))
        #expect(resumed.contains("skip=1048576"))
    }

    @Test func remoteMP4DeletionTargetsOnlyItsEvidenceFolder() throws {
        let nested = try #require(AxonRemoteMediaDeletion.target(
            for: "/data/evidences/event-123/video.mp4"
        ))
        #expect(nested == AxonRemoteDeletionTarget(
            path: "/data/evidences/event-123",
            removesDirectory: true
        ))
        let nestedCommand = try #require(AxonRemoteMediaDeletion.command(
            for: "/data/evidences/event-123/video.mp4"
        ))
        #expect(nestedCommand.contains("rm -rf -- '/data/evidences/event-123'"))

        let rootFile = try #require(AxonRemoteMediaDeletion.target(
            for: "/data/evidences/video.mp4"
        ))
        #expect(rootFile.path == "/data/evidences/video.mp4")
        #expect(!rootFile.removesDirectory)
        #expect(AxonRemoteMediaDeletion.target(for: "/etc/video.mp4") == nil)
        #expect(AxonRemoteMediaDeletion.target(for: "/data/evidences/../etc/video.mp4") == nil)
    }

    @Test func downloadedVideosUseFlatStableFileNames() {
        let remotePath = "/data/evidences/event-123/video.mp4"
        let fileName = AxonLocalDownloadStore.flatFileName(for: remotePath)
        #expect(fileName == "event-123_video.mp4")
        #expect(!fileName.contains("/"))
        #expect(fileName.hasSuffix(".mp4"))
        #expect(AxonLocalDownloadStore.rootDirectory(for: "Body4") ==
                FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
    }

    @Test func localVideoThumbnailGeneratorExtractsFirstFrame() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mp4")
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 64,
                AVVideoHeightKey: 64
            ]
        )
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64
            ]
        )
        #expect(writer.canAdd(input))
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        while !input.isReadyForMoreMediaData {
            try await Task.sleep(for: .milliseconds(10))
        }
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(pixelBuffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        if let baseAddress = CVPixelBufferGetBaseAddress(buffer) {
            memset(baseAddress, 0x7F, CVPixelBufferGetDataSize(buffer))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        #expect(adaptor.append(buffer, withPresentationTime: .zero))
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)

        let image = try await AxonVideoThumbnailGenerator.firstFrameThrowing(for: url)
        #expect(image.size.width > 0)
        #expect(image.size.height > 0)

        // Exercise the same compressed H.264 -> VideoToolbox -> bounded JPEG
        // path used for Watch replies, without requiring a paired device.
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())
        var compressed: CMSampleBuffer?
        // AVAssetReader can emit zero-sample timing markers before the frame.
        for _ in 0..<8 {
            guard let next = output.copyNextSampleBuffer() else { break }
            if CMSampleBufferGetNumSamples(next) > 0 {
                compressed = next
                break
            }
        }
        let sample = try #require(compressed)
        #expect(CMSampleBufferIsValid(sample))
        #expect(CMSampleBufferGetNumSamples(sample) > 0)
        _ = try #require(CMSampleBufferGetFormatDescription(sample))
        let relay = EvidenceWatchRelay()
        relay.setAllowed(true)
        _ = await relay.requestPreview()
        relay.offer(sample, isKeyframe: true)
        CMSampleBufferInvalidate(sample) // Watch queue owns independent metadata.
        let reply = await relay.requestPreview()
        _ = reader.status // Keep the compressed reader alive through decode.
        let jpeg = try #require(reply["jpeg"] as? Data, "\(reply["status"] as? String ?? "No status")")
        #expect(UIImage(data: jpeg) != nil)
        #expect(jpeg.count <= EvidenceWatchPreviewCache.maximumBytes)
        // A Watch that already has this picture waits for a new one, and a
        // stopped stream must release that wait at once.
        let knownID = try #require(reply["id"] as? Int)
        let holdStart = ContinuousClock.now
        async let held = relay.requestPreview(after: knownID)["jpeg"] == nil
        try await Task.sleep(for: .milliseconds(200))
        relay.resetStream()
        #expect(await held)
        let heldFor = ContinuousClock.now - holdStart
        #expect(heldFor >= .milliseconds(190) && heldFor < .milliseconds(1500))
        #expect(await relay.requestPreview()["jpeg"] == nil)
        relay.setAllowed(false)
        #expect(await relay.requestPreview()["jpeg"] == nil)
    }

}
