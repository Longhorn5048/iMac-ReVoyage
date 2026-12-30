import Foundation
import CoreMedia
import VideoToolbox
import CoreVideo

enum TBVideoCodecChoice: String, Codable, CaseIterable {
    case automatic, h264, hevc
}

enum TBVideoColorMode: String, Codable, CaseIterable {
    case standard, hybrid, rgb444
    var pixelFormat: OSType {
        self != .standard ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }
}

/// Lossless RGB has no hardware encoder: every frame is zlib-compressed on the
/// CPU, so the achievable rate is bounded by core speed, not by the link. The
/// 60 fps choice lifts the capture and pacing caps so a fast machine, a mostly
/// static desktop, or future dirty-region updates can reach it, while the sender
/// keeps dropping frames whenever it cannot keep up.
enum TBRGB444FrameRate: Int, Codable, CaseIterable, Identifiable {
    case fps30 = 30
    case fps60 = 60
    var id: Int { rawValue }
    var expectedFrameRate: Int { rawValue }
    /// Capture and pacing preset used while this rate is selected.
    var capturePreset: TBDisplayCapturePreset { self == .fps60 ? .legacy1080p60 : .compatible1080p30 }
}

struct TBCustomVideoSettings: Codable, Equatable {
    var enabled = false
    var bitrateMbps = 160
    var codec: TBVideoCodecChoice = .automatic
    var color: TBVideoColorMode = .standard
    var maximumQP = 18 // 0 leaves the encoder's quantizer adaptive.
    var prioritizeMotion = false
    var rgb444FrameRate: TBRGB444FrameRate = .fps30

    /// Measured 1080p desktop lossless compression on the reference sender is
    /// ~1.9 MB per frame at ~59 ms, so 60 fps is a best-effort target rather than
    /// a sustained rate. This reservation is a whole-link budget, not a target.
    static let rgb444SixtyFpsReservationMbps = 700.0

    init() {}

    /// Settings are persisted in user defaults and pushed to the receiver, so a
    /// build that predates a field must still decode: every key is optional and
    /// falls back to the current default. Adding a field must never invalidate a
    /// user's saved picture settings.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        bitrateMbps = try container.decodeIfPresent(Int.self, forKey: .bitrateMbps) ?? 160
        codec = try container.decodeIfPresent(TBVideoCodecChoice.self, forKey: .codec) ?? .automatic
        color = try container.decodeIfPresent(TBVideoColorMode.self, forKey: .color) ?? .standard
        maximumQP = try container.decodeIfPresent(Int.self, forKey: .maximumQP) ?? 18
        prioritizeMotion = try container.decodeIfPresent(Bool.self, forKey: .prioritizeMotion) ?? false
        rgb444FrameRate = try container.decodeIfPresent(TBRGB444FrameRate.self, forKey: .rgb444FrameRate) ?? .fps30
    }

    var normalized: Self {
        var result = self
        result.bitrateMbps = min(400, max(20, bitrateMbps))
        result.maximumQP = maximumQP == 0 ? 0 : min(40, max(10, maximumQP))
        return result
    }
    func targetBitRate(for preset: TBDisplayCapturePreset) -> Int {
        effectiveColor == .hybrid ? 120_000_000 : enabled ? normalized.bitrateMbps * 1_000_000 : preset.averageBitRate
    }
    func reservationMbps(for preset: TBDisplayCapturePreset) -> Double {
        if effectiveColor == .hybrid { return 200 }
        if enabled, effectiveColor == .rgb444, normalized.rgb444FrameRate == .fps60 {
            return Self.rgb444SixtyFpsReservationMbps
        }
        return enabled ? Double(normalized.bitrateMbps) * 1.25 : preset.videoProtectionMbps
    }
    func maximumFrameQP(for preset: TBDisplayCapturePreset) -> Int? {
        effectiveColor == .hybrid ? nil : enabled ? (normalized.maximumQP == 0 ? nil : normalized.maximumQP) : TBVideoQualityPolicy.maximumFrameQP(for: preset)
    }
    func prefersLowLatencyRateControl(for preset: TBDisplayCapturePreset, codecType: CMVideoCodecType) -> Bool {
        guard codecType == kCMVideoCodecType_H264 else { return false }
        if enabled { return color == .hybrid || prioritizeMotion }
        // The low-latency encoder can start successfully while Catalina's
        // VideoToolbox decoder rejects its H.264 stream on the legacy iMac.
        return preset == .gigabit1080p60
    }
    func codecType(for preset: TBDisplayCapturePreset, receiverHEVC: Bool, senderHEVC: Bool) -> CMVideoCodecType? {
        if enabled {
            if color == .hybrid { return kCMVideoCodecType_H264 }
            if color == .rgb444 { return kCMVideoCodecType_H264 } // RGB bypasses VideoToolbox.
            if codec == .h264 { return kCMVideoCodecType_H264 }
            if codec == .hevc { return receiverHEVC && senderHEVC ? kCMVideoCodecType_HEVC : nil }
        }
        return TBVideoQualityPolicy.codec(for: preset, receiverHEVC: receiverHEVC, senderHEVC: senderHEVC)
    }
    var effectiveColor: TBVideoColorMode { enabled ? color : .standard }
}

/// Compare backing pixels, not desktop points: a Retina mode that looks like
/// 1080p can still render 4K pixels before ScreenCaptureKit scales the image.
struct TBCaptureGeometry: Equatable {
    let desktopWidth: Int, desktopHeight: Int
    let sourceWidth: Int, sourceHeight: Int
    let streamWidth: Int, streamHeight: Int
    let panelWidth: Int, panelHeight: Int

    var sourceIsScaled: Bool { sourceWidth != streamWidth || sourceHeight != streamHeight }
    var receiverIsScaled: Bool { streamWidth != panelWidth || streamHeight != panelHeight }
    var hintKey: String {
        if receiverIsScaled { return "sender.capture.geometry.output_scaled" }
        if sourceIsScaled { return "sender.capture.geometry.source_scaled" }
        return "sender.capture.geometry.matched"
    }

    var values: [String: String] {
        ["desktop": "\(desktopWidth) × \(desktopHeight)",
         "source": "\(sourceWidth) × \(sourceHeight)",
         "stream": "\(streamWidth) × \(streamHeight)",
         "panel": "\(panelWidth) × \(panelHeight)"]
    }
}

/// Conservative quality changes use elapsed time and counter deltas. Static
/// desktops and a single delayed sample do not count as receiver overload.
struct TBVideoQualityPolicy {
    static let ladder: [TBDisplayCapturePreset] = [.compatible1080p30, .legacy1080p60, .standard1440p]
    private var previous: (time: Double, metrics: TBMonitorReceiverMetrics)?
    private var badSince: Double?
    private var goodSince: Double?
    private var changedAt: Double
    private var recoveryUsed = false
    let recommended: TBDisplayCapturePreset

    init(panelWidth: Int, panelHeight: Int, receiverHEVC: Bool, senderHEVC: Bool, now: Double) {
        recommended = panelWidth >= 2560 && panelHeight >= 1440 && receiverHEVC && senderHEVC
            ? .standard1440p : .legacy1080p60
        changedAt = now
    }

    static func codec(for preset: TBDisplayCapturePreset, receiverHEVC: Bool, senderHEVC: Bool) -> CMVideoCodecType {
        if preset.width == 1920 { return kCMVideoCodecType_H264 }
        return receiverHEVC && senderHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
    }

    // H.264 High is supported by the Catalina decoder. Its desktop-detail
    // tools do not require frame reordering, which stays disabled separately.
    static func h264Profile(for preset: TBDisplayCapturePreset) -> CFString {
        preset.width == 1920
            ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_H264_Main_AutoLevel
    }

    static func maximumFrameQP(for preset: TBDisplayCapturePreset) -> Int? {
        // At 60 Hz let rate control trade detail for motion. A hard QP cap
        // can force VideoToolbox to skip frames during a busy scene.
        preset == .compatible1080p30 ? 18 : nil
    }

    /// Keep the hardware requirement in both attempts. A failed optional
    /// low-latency mode must not prevent an otherwise compatible connection.
    static func createEncoder(preferLowLatency: Bool, create: (Bool) -> OSStatus)
        -> (status: OSStatus, lowLatency: Bool) {
        if preferLowLatency {
            let status = create(true)
            if status == noErr { return (status, true) }
        }
        return (create(false), false)
    }

    /// Some encoders reject a higher target. Fall back inside the reservation,
    /// and let congestion recovery use the accepted target as its ceiling.
    static func configureBitRate(preset: TBDisplayCapturePreset, requested: Int, allowFallback: Bool = true, set: (Int) -> OSStatus)
        -> (status: OSStatus, bitRate: Int) {
        let status = set(requested)
        guard allowFallback, status != noErr, preset == .gigabit1080p60, requested > 80_000_000 else {
            return (status, requested)
        }
        return (set(80_000_000), 80_000_000)
    }

    static func attachSDRColorContract(to pixels: CVPixelBuffer) {
        CVBufferSetAttachment(pixels, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        if let color = CGColorSpace(name: CGColorSpace.sRGB) {
            CVBufferSetAttachment(pixels, kCVImageBufferCGColorSpaceKey, color, .shouldPropagate)
        }
    }

    mutating func consume(_ metrics: TBMonitorReceiverMetrics, preset: TBDisplayCapturePreset,
                          now: Double) -> TBDisplayCapturePreset? {
        guard metrics.isValid, now.isFinite else { return nil }
        defer { previous = (now, metrics) }
        guard let previous, let index = Self.ladder.firstIndex(of: preset), now > previous.time,
              now - previous.time <= 5, metrics.received >= previous.metrics.received,
              metrics.submitted >= previous.metrics.submitted, metrics.decodeErrors >= previous.metrics.decodeErrors else {
            badSince = nil; goodSince = nil; return nil
        }
        let received = metrics.received - previous.metrics.received
        let submitted = metrics.submitted - previous.metrics.submitted
        let errors = metrics.decodeErrors - previous.metrics.decodeErrors
        // Counter freshness alone is not latency. Require real arriving frames
        // and sustained poor presentation or decode failures before reducing.
        guard received >= 5 else { badSince = nil; goodSince = nil; return nil }
        let softwareAtHighResolution = metrics.hardwareDecode == 0 && preset.width > 1920
        let struggling = errors > 0 || Double(submitted) / Double(received) < 0.65 || softwareAtHighResolution
        if struggling {
            goodSince = nil
            if badSince == nil { badSince = now }
            if index > 0, now - changedAt >= 30, now - (badSince ?? now) >= 10 {
                changedAt = now; badSince = nil
                return Self.ladder[index - 1]
            }
        } else {
            badSince = nil
            if goodSince == nil { goodSince = now }
            // At most one recovery probe per connection prevents oscillation.
            if !recoveryUsed, index < (Self.ladder.firstIndex(of: recommended) ?? 0),
               now - changedAt >= 120, now - (goodSince ?? now) >= 120 {
                recoveryUsed = true; changedAt = now; goodSince = nil
                return Self.ladder[index + 1]
            }
        }
        return nil
    }
}
