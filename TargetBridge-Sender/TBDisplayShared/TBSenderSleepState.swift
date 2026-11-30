import Foundation
import IOKit
import IOKit.pwr_mgt
import SystemConfiguration

/// Keeps recovery intent across transport failure, but never across user Stop.
struct TBSenderSleepState {
    private(set) var systemSleeping = false
    private(set) var screensSleeping = false
    private(set) var needsResume = false
    var isSleeping: Bool { systemSleeping || screensSleeping }

    mutating func sleep(system: Bool, activeSession: Bool) {
        if system { systemSleeping = true } else { screensSleeping = true }
        needsResume = needsResume || activeSession
    }

    /// Returns true only for a transition out of sleep; unlock notifications
    /// must not trigger a second restart or override a manual display-off.
    ///
    /// A system power-on also fires for background (dark) wakes, where the
    /// panels stay off. `displaysAwake == false` keeps the session asleep so
    /// the iMac is not lit for a picture that will not come.
    mutating func wake(system: Bool, displaysAwake: Bool = true) -> Bool {
        let wasSleeping = isSleeping
        if system { systemSleeping = false; screensSleeping = !displaysAwake }
        else { screensSleeping = false }
        return wasSleeping && !isSleeping
    }

    /// HID idle time keeps counting from the last real input, so input that
    /// is newer than the sleep can only come from the person waking the Mac.
    static func userActiveSinceSleep(hidIdle: TimeInterval, sinceSleep: TimeInterval) -> Bool {
        hidIdle.isFinite && sinceSleep.isFinite && hidIdle >= 0 && hidIdle < sinceSleep
    }

    /// Whether a wake is for a person. powerd's capability set is the direct
    /// answer: a background (dark) wake runs without the video capability.
    /// Fresh input stays as evidence for systems that do not publish it.
    static func wokeForUser(displaysAwake: Bool, fullWake: Bool?, userActive: Bool) -> Bool {
        displaysAwake && (fullWake == true || userActive)
    }

    /// `State:/IOKit/SystemPowerCapabilities` (kIOPMSystemPowerCapabilitiesKeySuffix).
    /// nil when powerd does not publish it.
    static func systemHasVideoCapability() -> Bool? {
        guard let value = SCDynamicStoreCopyValue(nil, "State:/IOKit/SystemPowerCapabilities" as CFString) as? NSNumber else {
            return nil
        }
        return value.intValue & 0x02 != 0 // kIOPMSystemPowerStateCapabilityVideo
    }

    mutating func resumed() { needsResume = false }
    mutating func cancelResume() { needsResume = false }
}

/// IOKit lets us finish the remote off request before acknowledging forced
/// system sleep. Never hold up sleep for more than two seconds.
/// https://developer.apple.com/library/archive/qa/qa1340/_index.html
@MainActor
final class TBSystemPowerObserver {
    var onWillSleep: ((@escaping @MainActor () -> Void) -> Void)?
    var onDidWake: (() -> Void)?
    nonisolated(unsafe) private var rootPort: io_connect_t = 0
    nonisolated(unsafe) private var notificationPort: IONotificationPortRef?
    nonisolated(unsafe) private var notifier: io_object_t = 0
    nonisolated(unsafe) private var pendingSleepID: Int?

    @discardableResult
    func start() -> Bool {
        guard rootPort == 0 else { return true }
        rootPort = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(),
            &notificationPort, { context, _, message, argument in
                guard let context else { return }
                let observer = Unmanaged<TBSystemPowerObserver>.fromOpaque(context).takeUnretainedValue()
                // The notification source below is attached to the main run loop.
                MainActor.assumeIsolated { observer.receive(message, id: Int(bitPattern: argument)) }
            }, &notifier)
        guard rootPort != 0, let notificationPort,
              let source = IONotificationPortGetRunLoopSource(notificationPort)?.takeUnretainedValue() else {
            return false
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return true
    }

    private func receive(_ message: UInt32, id: Int) {
        switch message {
        // IOMessage.h uses function-like macros that Swift cannot import.
        // iokit_common_msg(x) = 0xe0000000 | x.
        case 0xe0000270: // kIOMessageCanSystemSleep
            IOAllowPowerChange(rootPort, id)
        case 0xe0000280: // kIOMessageSystemWillSleep
            pendingSleepID = id
            let allow: @MainActor () -> Void = { [weak self] in self?.allowSleep(id) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { allow() }
            if let onWillSleep { onWillSleep(allow) } else { allow() }
        case 0xe0000300: // kIOMessageSystemHasPoweredOn
            onDidWake?()
        default: break
        }
    }

    private func allowSleep(_ id: Int) {
        guard pendingSleepID == id, rootPort != 0 else { return }
        pendingSleepID = nil
        IOAllowPowerChange(rootPort, id)
    }

    deinit {
        if let pendingSleepID, rootPort != 0 { IOAllowPowerChange(rootPort, pendingSleepID) }
        if let notificationPort {
            if let source = IONotificationPortGetRunLoopSource(notificationPort)?.takeUnretainedValue() {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            if notifier != 0 { IODeregisterForSystemPower(&notifier) }
            if rootPort != 0 { IOServiceClose(rootPort) }
            IONotificationPortDestroy(notificationPort)
        }
    }
}

/// A TCP connection may remain nominally ready while the peer has reaped it.
/// Bound each wake attempt rather than waiting for Network's eventual timeout.
struct TBSenderWakeRecovery {
    /// `sleptThrough`: the connection predates a system sleep. The Receiver
    /// drops a silent Sender after 10 s, so that socket is almost certainly
    /// dead, and a live one acknowledges the wake request well within 3 s.
    static func shouldReconnect(elapsed: Double, requiresPowerAck: Bool,
                                powerConfirmed: Bool, captureReady: Bool,
                                sleptThrough: Bool = false) -> Bool {
        (elapsed >= (sleptThrough ? 3 : 8) && requiresPowerAck && !powerConfirmed) ||
            (elapsed >= 12 && !captureReady)
    }
}
