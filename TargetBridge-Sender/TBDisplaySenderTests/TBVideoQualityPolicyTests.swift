import XCTest
import CoreMedia
import CoreVideo
import VideoToolbox
@testable import TargetBridge

final class TBVideoQualityPolicyTests: XCTestCase {
    func testLowLatencyMirrorLeavesRoomForMotionWithoutIncreasingBandwidth() {
        let mirror = TBDisplayProfile.lowLatency.settings
        let preset = mirror.capturePreset
        var settings = TBCustomVideoSettings()
        XCTAssertEqual(mirror.captureSource, .desktopMirror)
        XCTAssertTrue(preset.prioritizeSpeed)
        XCTAssertFalse(settings.prefersLowLatencyRateControl(for: preset, codecType: kCMVideoCodecType_H264),
                       "The Catalina receiver must be able to initialize H.264 hardware decoding")
        XCTAssertTrue(settings.prefersLowLatencyRateControl(for: .gigabit1080p60, codecType: kCMVideoCodecType_H264))
        XCTAssertFalse(settings.prefersLowLatencyRateControl(for: preset, codecType: kCMVideoCodecType_HEVC))
        XCTAssertNil(settings.maximumFrameQP(for: preset))
        XCTAssertEqual(settings.targetBitRate(for: preset), 80_000_000)
        XCTAssertEqual(settings.reservationMbps(for: preset), 100)
        XCTAssertEqual(settings.maximumFrameQP(for: .compatible1080p30), 18)

        settings.enabled = true
        settings.maximumQP = 14
        XCTAssertFalse(settings.prefersLowLatencyRateControl(for: preset, codecType: kCMVideoCodecType_H264))
        XCTAssertEqual(settings.maximumFrameQP(for: preset), 14, "Respect explicit detail settings")
        settings.prioritizeMotion = true
        settings.maximumQP = 0
        XCTAssertTrue(settings.prefersLowLatencyRateControl(for: preset, codecType: kCMVideoCodecType_H264))
        XCTAssertNil(settings.maximumFrameQP(for: preset))
    }

    func testHybridUsesHardwareMotionBudgetAndRGBSource() throws {
        var settings = TBCustomVideoSettings()
        settings.enabled = true; settings.color = .hybrid; settings.codec = .hevc
        settings.bitrateMbps = 400; settings.maximumQP = 10
        XCTAssertEqual(settings.targetBitRate(for: .gigabit1080p60), 120_000_000)
        XCTAssertEqual(settings.reservationMbps(for: .gigabit1080p60), 200)
        XCTAssertNil(settings.maximumFrameQP(for: .gigabit1080p60))
        XCTAssertEqual(settings.codecType(for: .gigabit1080p60, receiverHEVC: false, senderHEVC: false), kCMVideoCodecType_H264)
        XCTAssertEqual(settings.effectiveColor.pixelFormat, kCVPixelFormatType_32BGRA)
        XCTAssertEqual(try JSONDecoder().decode(TBCustomVideoSettings.self, from: JSONEncoder().encode(settings)), settings)
    }

    func testCustomSettingsDefaultsBoundsAndCodecSelection() throws {
        var settings = TBCustomVideoSettings()
        XCTAssertEqual(settings.targetBitRate(for: .gigabit1080p60), 120_000_000)
        settings.enabled = true
        settings.bitrateMbps = 900
        settings.maximumQP = -1
        XCTAssertEqual(settings.normalized.bitrateMbps, 400)
        XCTAssertEqual(settings.normalized.maximumQP, 10)
        XCTAssertEqual(settings.reservationMbps(for: .compatible1080p30), 500)
        settings.codec = .hevc
        XCTAssertNil(settings.codecType(for: .compatible1080p30, receiverHEVC: false, senderHEVC: true))
        settings.color = .rgb444
        XCTAssertNotNil(settings.codecType(for: .compatible1080p30, receiverHEVC: false, senderHEVC: false))
        XCTAssertEqual(settings.effectiveColor.pixelFormat, kCVPixelFormatType_32BGRA)
        XCTAssertEqual(try JSONDecoder().decode(TBCustomVideoSettings.self, from: JSONEncoder().encode(settings)), settings)
        settings.enabled = false
        XCTAssertEqual(settings.effectiveColor, .standard)
    }

    func testLosslessRGBFrameRateChoiceDrivesPresetAndReservation() throws {
        var settings = TBCustomVideoSettings()
        settings.enabled = true
        settings.color = .rgb444
        // The 30 fps default keeps the measured-compression budget it shipped with.
        XCTAssertEqual(settings.rgb444FrameRate, .fps30)
        XCTAssertEqual(settings.reservationMbps(for: .compatible1080p30), 200)
        XCTAssertEqual(TBRGB444FrameRate.fps30.capturePreset, .compatible1080p30)

        settings.rgb444FrameRate = .fps60
        XCTAssertEqual(settings.reservationMbps(for: .legacy1080p60), 700)
        XCTAssertEqual(TBRGB444FrameRate.fps60.capturePreset, .legacy1080p60)
        XCTAssertEqual(TBRGB444FrameRate.fps60.expectedFrameRate, 60)
        // A 60 fps reservation must not change how 4:2:0 modes are budgeted.
        settings.color = .standard
        XCTAssertEqual(settings.reservationMbps(for: .legacy1080p60), 200)

        let decoded = try JSONDecoder().decode(TBCustomVideoSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.rgb444FrameRate, .fps60)
    }

    func testLosslessRGBSettingsFromOlderBuildsStillDecode() throws {
        // Builds before the frame-rate choice persisted no rgb444FrameRate key.
        let legacy = #"{"enabled":true,"bitrateMbps":160,"codec":"automatic","color":"rgb444","maximumQP":18,"prioritizeMotion":false}"#
        let settings = try JSONDecoder().decode(TBCustomVideoSettings.self, from: Data(legacy.utf8))
        XCTAssertEqual(settings.rgb444FrameRate, .fps30)
        XCTAssertEqual(settings.reservationMbps(for: .compatible1080p30), 200)
    }

    func testGigabitTrialKeepsH264AndLetsRateControlProtectFrameRate() {
        XCTAssertEqual(TBVideoQualityPolicy.codec(for: .gigabit1080p60, receiverHEVC: true, senderHEVC: true), kCMVideoCodecType_H264)
        XCTAssertNil(TBVideoQualityPolicy.maximumFrameQP(for: .gigabit1080p60))
        XCTAssertFalse(TBVideoQualityPolicy.ladder.contains(.gigabit1080p60))
        var policy = TBVideoQualityPolicy(panelWidth: 1920, panelHeight: 1080, receiverHEVC: true, senderHEVC: true, now: 0)
        for time in 0...150 {
            XCTAssertNil(policy.consume(metrics(time, poor: true), preset: .gigabit1080p60, now: Double(time)))
        }
    }

    func testOptionalLowLatencyFallbackAndFinalFailure() {
        var attempts: [Bool] = []
        let fallback = TBVideoQualityPolicy.createEncoder(preferLowLatency: true) { enabled in
            attempts.append(enabled)
            return enabled ? kVTPropertyNotSupportedErr : noErr
        }
        XCTAssertEqual(attempts, [true, false])
        XCTAssertEqual(fallback.status, noErr)
        XCTAssertFalse(fallback.lowLatency)
        attempts = []
        let accepted = TBVideoQualityPolicy.createEncoder(preferLowLatency: true) { enabled in
            attempts.append(enabled); return noErr
        }
        XCTAssertEqual(attempts, [true])
        XCTAssertTrue(accepted.lowLatency)
        let failure = TBVideoQualityPolicy.createEncoder(preferLowLatency: false) { _ in kVTVideoEncoderNotAvailableNowErr }
        XCTAssertEqual(failure.status, kVTVideoEncoderNotAvailableNowErr)
    }

    func testRejectedHigherBitRateFallsBackWithoutExceedingSmallerReservations() {
        var attempts: [Int] = []
        let fallback = TBVideoQualityPolicy.configureBitRate(preset: .gigabit1080p60, requested: 120_000_000) { value in
            attempts.append(value); return value > 80_000_000 ? kVTParameterErr : noErr
        }
        XCTAssertEqual(attempts, [120_000_000, 80_000_000])
        XCTAssertEqual(fallback.status, noErr)
        XCTAssertEqual(fallback.bitRate, 80_000_000)
        attempts = []
        let restricted = TBVideoQualityPolicy.configureBitRate(preset: .gigabit1080p60, requested: 40_000_000) { value in
            attempts.append(value); return kVTParameterErr
        }
        XCTAssertEqual(attempts, [40_000_000])
        XCTAssertEqual(restricted.status, kVTParameterErr)
    }

    func testWrappedBGRAHasExplicitSRGBAnd709Metadata() throws {
        var source: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &source), noErr)
        let pixels = try XCTUnwrap(source)
        TBVideoQualityPolicy.attachSDRColorContract(to: pixels)
        func attachment(_ key: CFString) -> CFTypeRef? {
            CVBufferCopyAttachment(pixels, key, nil)
        }
        XCTAssertTrue(CFEqual(try XCTUnwrap(attachment(kCVImageBufferColorPrimariesKey)), kCVImageBufferColorPrimaries_ITU_R_709_2))
        XCTAssertTrue(CFEqual(try XCTUnwrap(attachment(kCVImageBufferTransferFunctionKey)), kCVImageBufferTransferFunction_sRGB))
        XCTAssertTrue(CFEqual(try XCTUnwrap(attachment(kCVImageBufferYCbCrMatrixKey)), kCVImageBufferYCbCrMatrix_ITU_R_709_2))
        XCTAssertNotNil(attachment(kCVImageBufferCGColorSpaceKey))
    }
    func testMirrorDiagnosticsUseBackingPixelsRatherThanLooksLikeResolution() {
        let retina = TBCaptureGeometry(desktopWidth: 1920, desktopHeight: 1080,
            sourceWidth: 3840, sourceHeight: 2160, streamWidth: 1920, streamHeight: 1080,
            panelWidth: 1920, panelHeight: 1080)
        XCTAssertTrue(retina.sourceIsScaled)
        XCTAssertFalse(retina.receiverIsScaled)
        XCTAssertEqual(retina.hintKey, "sender.capture.geometry.source_scaled")
        XCTAssertEqual(retina.values["source"], "3840 × 2160")
    }

    func testMirrorDiagnosticsSeparateNativeCaptureFromReceiverResizing() {
        let native = TBCaptureGeometry(desktopWidth: 1920, desktopHeight: 1080,
            sourceWidth: 1920, sourceHeight: 1080, streamWidth: 1920, streamHeight: 1080,
            panelWidth: 1920, panelHeight: 1080)
        XCTAssertFalse(native.sourceIsScaled)
        XCTAssertFalse(native.receiverIsScaled)
        XCTAssertEqual(native.hintKey, "sender.capture.geometry.matched")
        let resized = TBCaptureGeometry(desktopWidth: 2560, desktopHeight: 1440,
            sourceWidth: 2560, sourceHeight: 1440, streamWidth: 2560, streamHeight: 1440,
            panelWidth: 1920, panelHeight: 1080)
        XCTAssertFalse(resized.sourceIsScaled)
        XCTAssertTrue(resized.receiverIsScaled)
        XCTAssertEqual(resized.hintKey, "sender.capture.geometry.output_scaled")
    }

    func metrics(_ time: Int, poor: Bool, hardware: Int = 1) -> TBMonitorReceiverMetrics {
        TBMonitorReceiverMetrics(hardwareDecode: hardware, raw: false, received: UInt64(time * 60), uploaded: UInt64(time * 60), submitted: UInt64(time * (poor ? 20 : 60)), sinceSubmitMs: 0, audioBytes: 0, decodeErrors: 0)
    }

    func testConservativeRecommendationAndCodecFallbackForAllPresets() {
        XCTAssertEqual(TBVideoQualityPolicy(panelWidth: 1920, panelHeight: 1080, receiverHEVC: false, senderHEVC: true, now: 0).recommended, .legacy1080p60)
        XCTAssertEqual(TBVideoQualityPolicy(panelWidth: 5120, panelHeight: 2880, receiverHEVC: true, senderHEVC: true, now: 0).recommended, .standard1440p)
        XCTAssertEqual(TBVideoQualityPolicy(panelWidth: 5120, panelHeight: 2880, receiverHEVC: false, senderHEVC: true, now: 0).recommended, .legacy1080p60)
        for preset in TBDisplayCapturePreset.allCases {
            XCTAssertEqual(TBVideoQualityPolicy.codec(for: preset, receiverHEVC: false, senderHEVC: true), kCMVideoCodecType_H264)
            XCTAssertEqual(TBVideoQualityPolicy.codec(for: preset, receiverHEVC: true, senderHEVC: false), kCMVideoCodecType_H264)
        }
        XCTAssertEqual(TBDisplayCapturePreset.compatible1080p30.expectedFrameRate, 30)
    }

    func testSustainedOverloadAndCooldown() {
        var policy = TBVideoQualityPolicy(panelWidth: 5120, panelHeight: 2880, receiverHEVC: true, senderHEVC: true, now: 0)
        for time in 0..<30 { XCTAssertNil(policy.consume(metrics(time, poor: true), preset: .standard1440p, now: Double(time))) }
        XCTAssertEqual(policy.consume(metrics(30, poor: true), preset: .standard1440p, now: 30), .legacy1080p60)
        for time in 31..<60 { XCTAssertNil(policy.consume(metrics(time, poor: true), preset: .legacy1080p60, now: Double(time))) }
        XCTAssertEqual(policy.consume(metrics(60, poor: true), preset: .legacy1080p60, now: 60), .compatible1080p30)
    }

    func testStaticDesktopAndStaleSamplesDoNotDegrade() {
        var policy = TBVideoQualityPolicy(panelWidth: 1920, panelHeight: 1080, receiverHEVC: false, senderHEVC: true, now: 0)
        for time in 0...150 { XCTAssertNil(policy.consume(metrics(0, poor: true), preset: .legacy1080p60, now: Double(time))) }
        XCTAssertNil(policy.consume(metrics(200, poor: true), preset: .legacy1080p60, now: 200))
    }

    func testRecoveryWaitsTwoStableMinutesAndOnlyProbesOnce() {
        var policy = TBVideoQualityPolicy(panelWidth: 5120, panelHeight: 2880, receiverHEVC: true, senderHEVC: true, now: 0)
        _ = policy.consume(metrics(0, poor: false), preset: .legacy1080p60, now: 0)
        for time in 1...120 { XCTAssertNil(policy.consume(metrics(time, poor: false), preset: .legacy1080p60, now: Double(time))) }
        XCTAssertEqual(policy.consume(metrics(121, poor: false), preset: .legacy1080p60, now: 121), .standard1440p)
        for time in 122...400 { XCTAssertNil(policy.consume(metrics(time, poor: false), preset: .legacy1080p60, now: Double(time))) }
    }

    // Synthetic pixels only: no screen capture, display changes or Receiver.
    // Compare real encode/decode output to the previous 1080p policy, so a
    // configuration that builds successfully but damages thin lines fails.
    func test1080pDesktopEncodingPreservesThinLinesWithinTheExistingBudget() throws {
        let previous = try encodeThinLines(updated: false)
        let current = try encodeThinLines(updated: true)
        XCTAssertGreaterThan(current.samples, 0)
        XCTAssertEqual(current.frames, 60)
        XCTAssertLessThanOrEqual(current.meanSquaredError, previous.meanSquaredError * 1.1 + 0.01)
        XCTAssertLessThan(current.bytes, 100_000_000 / 8)
        print("1080p synthetic thin lines: previous MSE=\(previous.meanSquaredError), current MSE=\(current.meanSquaredError); \(current.frames) frames, \(current.bytes) bytes")
    }

    private final class EncodedFrames {
        let lock = NSLock()
        var frames: [CMSampleBuffer] = []
        var status: OSStatus = noErr
    }

    private final class DecodedError {
        let lock = NSLock()
        let width: Int
        let height: Int
        var samples = 0
        var squaredError: Double = 0
        var status: OSStatus = noErr
        init(width: Int, height: Int) { self.width = width; self.height = height }
    }

    private struct EncodingResult {
        var samples: Int
        var frames: Int
        var bytes: Int
        var meanSquaredError: Double
    }

    private static func thinLineLuma(_ x: Int, _ y: Int) -> UInt8 {
        switch (x / 48 + y / 32) % 3 {
        case 0: return x % 48 < 2 || y % 32 < 2 ? 24 : 224
        case 1: return x % 16 == 0 || y % 8 == 0 ? 220 : 45
        default: return x % 13 < 2 || y % 11 < 2 ? 60 : 150
        }
    }

    private func encodeThinLines(updated: Bool) throws -> EncodingResult {
        let preset = TBDisplayCapturePreset.legacy1080p60
        let width = preset.width, height = preset.height
        var source: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &source), noErr)
        let pixels = try XCTUnwrap(source)
        CVPixelBufferLockBaseAddress(pixels, [])
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, 0)).assumingMemoryBound(to: UInt8.self)
        for y in 0..<height { for x in 0..<width { luma[y * stride + x] = Self.thinLineLuma(x, y) } }
        memset(CVPixelBufferGetBaseAddressOfPlane(pixels, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(pixels, 1) * height / 2)
        CVPixelBufferUnlockBaseAddress(pixels, [])

        let encoded = EncodedFrames()
        var encoder: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: { ref, _, status, _, frame in
                guard let ref else { return }
                let state = Unmanaged<EncodedFrames>.fromOpaque(ref).takeUnretainedValue()
                state.lock.lock(); defer { state.lock.unlock() }
                if status != noErr { state.status = status }
                if let frame { state.frames.append(frame) }
            }, refcon: Unmanaged.passUnretained(encoded).toOpaque(), compressionSessionOut: &encoder)
        guard createStatus == noErr else { throw XCTSkip("No synthetic H.264 hardware encoder: \(createStatus)") }
        let session = try XCTUnwrap(encoder)
        defer { VTCompressionSessionInvalidate(session) }
        func set(_ key: CFString, _ value: Any) {
            XCTAssertEqual(VTSessionSetProperty(session, key: key, value: value as CFTypeRef), noErr, "\(key)")
        }
        set(kVTCompressionPropertyKey_RealTime, true)
        set(kVTCompressionPropertyKey_ProfileLevel, updated ? TBVideoQualityPolicy.h264Profile(for: preset) : kVTProfileLevel_H264_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, preset.expectedFrameRate)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, preset.maxKeyFrameInterval)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, preset.maxKeyFrameIntervalDuration)
        // Some hardware rejects zero delay; production also treats it as optional.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: preset.maxFrameDelayCount))
        set(kVTCompressionPropertyKey_AverageBitRate, updated ? preset.averageBitRate : 50_000_000)
        let bytesPerSecond = preset.videoProtectionMbps * 1_000_000 / 8 * 0.9
        set(kVTCompressionPropertyKey_DataRateLimits, [bytesPerSecond * 0.25, 0.25, bytesPerSecond, 1])
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, preset.prioritizeSpeed)
        if updated, let maximumQP = TBVideoQualityPolicy.maximumFrameQP(for: preset) {
            let status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: NSNumber(value: maximumQP))
            XCTAssertTrue(status == noErr || status == kVTPropertyNotSupportedErr)
        }
        XCTAssertEqual(VTCompressionSessionPrepareToEncodeFrames(session), noErr)
        for index in 0..<60 {
            XCTAssertEqual(VTCompressionSessionEncodeFrame(session, imageBuffer: pixels,
                presentationTimeStamp: CMTime(value: Int64(index), timescale: 60), duration: CMTime(value: 1, timescale: 60),
                frameProperties: nil, sourceFrameRefcon: nil, infoFlagsOut: nil), noErr)
        }
        XCTAssertEqual(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid), noErr)
        XCTAssertEqual(encoded.status, noErr)
        let first = try XCTUnwrap(encoded.frames.first), last = try XCTUnwrap(encoded.frames.last)
        let stats = DecodedError(width: width, height: height)
        var decoder: VTDecompressionSession?
        var callback = VTDecompressionOutputCallbackRecord(decompressionOutputCallback: { ref, _, status, _, image, _, _ in
            guard let ref else { return }
            let state = Unmanaged<DecodedError>.fromOpaque(ref).takeUnretainedValue()
            state.lock.lock(); defer { state.lock.unlock() }
            if status != noErr { state.status = status }
            guard let image else { return }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return }
            let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<state.height { for x in 0..<state.width {
                let error = Int(bytes[y * rowBytes + x]) - Int(TBVideoQualityPolicyTests.thinLineLuma(x, y))
                state.squaredError += Double(error * error)
            } }
            state.samples += state.width * state.height
        }, decompressionOutputRefCon: Unmanaged.passUnretained(stats).toOpaque())
        XCTAssertEqual(VTDecompressionSessionCreate(allocator: nil,
            formatDescription: try XCTUnwrap(CMSampleBufferGetFormatDescription(first)), decoderSpecification: nil,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] as CFDictionary,
            outputCallback: &callback, decompressionSessionOut: &decoder), noErr)
        let decompressor = try XCTUnwrap(decoder)
        defer { VTDecompressionSessionInvalidate(decompressor) }
        for frame in [first, last] {
            XCTAssertEqual(VTDecompressionSessionDecodeFrame(decompressor, sampleBuffer: frame, flags: [], frameRefcon: nil, infoFlagsOut: nil), noErr)
        }
        XCTAssertEqual(VTDecompressionSessionWaitForAsynchronousFrames(decompressor), noErr)
        XCTAssertEqual(stats.status, noErr)
        XCTAssertEqual(stats.samples, width * height * 2)
        return EncodingResult(samples: stats.samples, frames: encoded.frames.count,
            bytes: encoded.frames.reduce(0) { $0 + CMSampleBufferGetTotalSampleSize($1) },
            meanSquaredError: stats.squaredError / Double(max(1, stats.samples)))
    }
}
