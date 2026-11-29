import Foundation

/// A static desktop produces no new images, but the Receiver treats two
/// seconds without video as signal loss. Resend the latest image at 2 fps
/// whenever capture has gone quiet, whether or not ScreenCaptureKit reports
/// the pause as idle (CGDisplayStream never does).
/// Blank, suspended and stopped events must discard the cached image.
struct TBIdleFrameRefresh<Value> {
    static var interval: TimeInterval { 0.5 }

    private var latest: Value?
    private var lastFrameAt: TimeInterval = 0
    /// True while ScreenCaptureKit confirms that the display is unchanged.
    private(set) var isIdle = false

    mutating func capture(_ value: Value, now: TimeInterval) {
        latest = value
        lastFrameAt = now
        isIdle = false
    }

    mutating func idle(now: TimeInterval) -> Value? {
        isIdle = latest != nil
        return refresh(now: now)
    }

    mutating func refresh(now: TimeInterval) -> Value? {
        guard let latest, now.isFinite, now - lastFrameAt >= Self.interval else { return nil }
        lastFrameAt = now
        return latest
    }

    mutating func invalidate() { latest = nil; isIdle = false }
}
