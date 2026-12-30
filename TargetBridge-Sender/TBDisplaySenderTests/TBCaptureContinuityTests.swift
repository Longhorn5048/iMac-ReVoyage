import XCTest
import ScreenCaptureKit
import CoreAudio
@testable import TargetBridge

final class TBCaptureContinuityTests: XCTestCase {
    func testDisconnectBeforeSleepRetainsExplicitConnectionIntent() {
        var state = TBSenderSleepState()
        state.requestResume() // transport lost immediately before sleep notice
        state.sleep(system: true, activeSession: true)
        XCTAssertTrue(state.wake(system: true))
        XCTAssertTrue(state.needsResume)
        state.cancelResume() // explicit Stop must win over any late wake
        XCTAssertFalse(state.wake(system: true))
        XCTAssertFalse(state.needsResume)
    }
    func testCaptureWaitsForAnActiveLoggedInConsole() {
        var session = ["kCGSSessionOnConsoleKey": true, "kCGSessionLoginDoneKey": true]
        XCTAssertTrue(TBConsoleSession.allowsCapture(in: session)) // Unlocked may omit the lock key.
        session["CGSSessionScreenIsLocked"] = true
        XCTAssertFalse(TBConsoleSession.allowsCapture(in: session))
        session["CGSSessionScreenIsLocked"] = false
        session["kCGSSessionOnConsoleKey"] = false
        XCTAssertFalse(TBConsoleSession.allowsCapture(in: session))
        session["kCGSSessionOnConsoleKey"] = true
        session["kCGSessionLoginDoneKey"] = false
        XCTAssertFalse(TBConsoleSession.allowsCapture(in: session))
        XCTAssertFalse(TBConsoleSession.allowsCapture(in: nil))
    }

    func testLockReleasesOnceAndInvalidatesStartingOrRestartingCapture() {
        var capture = TBCaptureLifecycle()
        capture.request()
        guard case .start(let first) = capture.update(consoleAvailable: true, sleeping: false) else {
            return XCTFail("Expected the initial stream")
        }
        XCTAssertEqual(capture.update(consoleAvailable: false, sleeping: false), .release)
        XCTAssertNil(capture.generation, "An in-flight start must not publish a late frame")
        XCTAssertEqual(capture.update(consoleAvailable: false, sleeping: false, restart: true), .none)
        guard case .start(let second) = capture.update(consoleAvailable: true, sleeping: false) else {
            return XCTFail("Unlock must resume without a second connection")
        }
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(capture.update(consoleAvailable: true, sleeping: false), .none)
        guard case .start(let retry) = capture.update(consoleAvailable: true, sleeping: false, restart: true) else {
            return XCTFail("An unlocked capture can still recover")
        }
        XCTAssertNotEqual(second, retry)
        XCTAssertEqual(capture.update(consoleAvailable: false, sleeping: false), .release)
        XCTAssertNil(capture.generation)
    }

    func testWakeAtLoginWindowNeverStartsCaptureBeforeUnlock() {
        var capture = TBCaptureLifecycle()
        var power = TBSenderSleepState()
        capture.request()
        _ = capture.update(consoleAvailable: true, sleeping: false)
        for system in [false, true, false] {
            power.sleep(system: system, activeSession: true)
            XCTAssertEqual(capture.update(consoleAvailable: true, sleeping: power.isSleeping), .release)
            XCTAssertTrue(power.wake(system: system))
            XCTAssertEqual(capture.update(consoleAvailable: false, sleeping: power.isSleeping), .none)
            XCTAssertTrue(capture.requested)
            guard case .start = capture.update(consoleAvailable: true, sleeping: power.isSleeping) else {
                return XCTFail("Expected a new capture after unlock")
            }
            power.resumed()
        }
    }

    func testStopWhileLockedWinsOverUnlockAndDelayedWatchdog() {
        var capture = TBCaptureLifecycle()
        capture.request()
        XCTAssertEqual(capture.update(consoleAvailable: false, sleeping: false), .none)
        capture.cancel()
        XCTAssertEqual(capture.update(consoleAvailable: true, sleeping: false), .none)
        XCTAssertEqual(capture.update(consoleAvailable: true, sleeping: false, restart: true), .none)
        XCTAssertNil(capture.generation)
    }
    func testWakeRetriesContinueAfterOneMinuteAndBackOffWhileReceiverIsOffline() {
        var recovery = TBSenderWakeRecovery()
        var attempts: [Double] = []
        for second in 0...300 {
            let now = Double(second)
            if recovery.canAttempt(at: now) {
                attempts.append(now)
                recovery.beganAttempt(at: now)
                XCTAssertFalse(recovery.canAttempt(at: now + 0.5))
            }
        }
        XCTAssertEqual(Array(attempts.prefix(6)), [0, 1, 3, 7, 15, 30])
        XCTAssertEqual(attempts.last, 300, "A Receiver woken manually five minutes later must still be retried")
        XCTAssertLessThan(attempts.count, 30, "Do not hammer an offline Receiver")
    }

    func testUserStopCancelsPendingRetryAndInactiveSleepCannotRearmIt() {
        var state = TBSenderSleepState()
        var recovery = TBSenderWakeRecovery()
        state.sleep(system: true, activeSession: true)
        XCTAssertTrue(state.wake(system: true))
        recovery.beganAttempt(at: 0)
        state.cancelResume()
        XCTAssertFalse(state.needsResume && recovery.canAttempt(at: 600))
        state.sleep(system: true, activeSession: false)
        XCTAssertTrue(state.wake(system: true))
        XCTAssertFalse(state.needsResume)
    }

    func testSpeakerCatchesUpAfterMissedPollsWithoutDroppingPCM() {
        let gate = TBBoundedAudioSendGate()
        var pending = Data()
        var expected = Data()
        var received = Data()
        for tick in 1...600 {
            let pcm = Data(repeating: UInt8(truncatingIfNeeded: tick), count: 1920)
            expected.append(pcm)
            pending.append(pcm)
            // Skip two consecutive timer callbacks every half second.
            if (48...49).contains(tick % 50) { continue }
            let batch = TBiMacSpeakerPCMTransport.readBatch {
                if pending.count > 5 * 1920 { pending = Data(pending.suffix(1920)) }
                let packet = pending.prefix(1920)
                pending.removeFirst(packet.count)
                return Data(packet)
            }
            guard let batch, case .accepted(let token) = gate.reserve(
                bytes: batch.count, now: Double(tick) / 100) else {
                return XCTFail("Audio stalled at tick \(tick)")
            }
            received.append(batch)
            gate.release(token)
        }
        XCTAssertEqual(received, expected)
        XCTAssertTrue(pending.isEmpty)
    }

    func testSpeakerBatchIsBoundedAndStopsOnShortRead() {
        let full = Data(repeating: 1, count: 1920)
        let short = Data(repeating: 2, count: 128)
        var packets = [full, full, full, full, short, Data()]
        func pull() -> Data? { packets.removeFirst() }
        XCTAssertEqual(TBiMacSpeakerPCMTransport.readBatch(pullPacket: pull), full + full + full)
        XCTAssertEqual(TBiMacSpeakerPCMTransport.readBatch(pullPacket: pull), full + short)
        XCTAssertEqual(packets.count, 1)
        XCTAssertNil(TBiMacSpeakerPCMTransport.readBatch(pullPacket: pull))
        var calls = 0
        XCTAssertEqual(TBiMacSpeakerPCMTransport.readBatch {
            calls += 1
            return calls == 1 ? full : nil
        }, full)
    }

    func testSpeakerPCMPropertyListRoundTripAndInvalidPayloads() throws {
        let bytes = Data((0..<1920).map { UInt8($0 % 256) })
        let encoded = try PropertyListSerialization.data(fromPropertyList: bytes, format: .binary, options: 0)
        let received = try PropertyListSerialization.propertyList(from: encoded, options: [], format: nil)
        let pointerSize = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        XCTAssertEqual(TBiMacSpeakerPCMTransport.decode(received as CFPropertyList, pointerSize: pointerSize), bytes)
        XCTAssertEqual(TBiMacSpeakerPCMTransport.decode(Data() as CFData, pointerSize: pointerSize), Data())
        XCTAssertNil(TBiMacSpeakerPCMTransport.decode(nil, pointerSize: pointerSize))
        XCTAssertNil(TBiMacSpeakerPCMTransport.decode("not PCM" as CFString, pointerSize: pointerSize))
        XCTAssertNil(TBiMacSpeakerPCMTransport.decode(bytes as CFData, pointerSize: 1920))
        XCTAssertNil(TBiMacSpeakerPCMTransport.decode(Data(repeating: 0, count: 1924) as CFData, pointerSize: pointerSize))
        XCTAssertNil(TBiMacSpeakerPCMTransport.decode(Data(repeating: 0, count: 3) as CFData, pointerSize: pointerSize))
        XCTAssertNotEqual(TBiMacSpeakerPCMTransport.pull, 0x72767370, "Legacy rvsp bytes must never be interpreted as a CF object")
    }

    func testWakeRecoveryReplacesStaleTransportAndStalledCapture() {
        XCTAssertFalse(TBSenderWakeRecovery.shouldReconnect(elapsed: 7.9, requiresPowerAck: true, powerConfirmed: false, captureReady: true))
        XCTAssertTrue(TBSenderWakeRecovery.shouldReconnect(elapsed: 8, requiresPowerAck: true, powerConfirmed: false, captureReady: true))
        XCTAssertFalse(TBSenderWakeRecovery.shouldReconnect(elapsed: 8, requiresPowerAck: true, powerConfirmed: true, captureReady: false))
        XCTAssertTrue(TBSenderWakeRecovery.shouldReconnect(elapsed: 12, requiresPowerAck: true, powerConfirmed: true, captureReady: false))
        XCTAssertFalse(TBSenderWakeRecovery.shouldReconnect(elapsed: 60, requiresPowerAck: false, powerConfirmed: false, captureReady: true))
        XCTAssertTrue(TBSenderWakeRecovery.shouldReconnect(elapsed: 12, requiresPowerAck: false, powerConfirmed: false, captureReady: false))
    }

    func testOnlyExplicitIMacOutputSelectionAllowsRemotePlayback() {
        XCTAssertTrue(TBAudioOutputRoute(deviceUID: TBAudioOutputRoute.speakerUID).allowsReceiverAudio)
        for uid in ["BuiltInSpeakerDevice", "BuiltInHeadphoneDevice", "USB-output", "Bluetooth-output", "HDMI-output", "AirPlay", "MultiOutputDevice"] {
            XCTAssertFalse(TBAudioOutputRoute(deviceUID: uid).allowsReceiverAudio)
        }
        XCTAssertFalse(TBAudioOutputRoute(deviceUID: nil).allowsReceiverAudio)
        XCTAssertFalse(TBAudioOutputRoute(deviceUID: "re.voyage.imac.speaker.spoof").allowsReceiverAudio)
    }

    func testOutputSwitchCannotBeUndoneByCongestionRecoveryOrSendPendingAudio() {
        let gate = TBBoundedAudioSendGate()
        guard case .accepted(let token) = gate.reserve(bytes: 1920, now: 1) else { return XCTFail("initial audio") }
        XCTAssertTrue(gate.failOnce(now: 1.1))
        gate.setEnabled(false) // headphones selected while an older write is draining
        gate.release(token)
        XCTAssertFalse(gate.recoverWhenDrained(now: 2))
        if case .closed = gate.reserve(bytes: 1920, now: 2) {} else { XCTFail("external route must remain silent") }
        gate.setEnabled(true) // iMac speaker selected again
        guard case .accepted(let next) = gate.reserve(bytes: 1920, now: 3) else { return XCTFail("resume remote audio") }
        gate.release(next)
    }

    func testSystemSleepRetainsRecoveryIntentUntilCaptureResumes() {
        var state = TBSenderSleepState()
        state.sleep(system: true, activeSession: true)
        XCTAssertTrue(state.isSleeping)
        XCTAssertTrue(state.needsResume)
        XCTAssertTrue(state.wake(system: true))
        XCTAssertFalse(state.isSleeping)
        XCTAssertTrue(state.needsResume, "A lost TCP connection must not discard the session to resume")
        XCTAssertFalse(state.wake(system: true), "Repeated wake must not restart capture twice")
        state.resumed()
        XCTAssertFalse(state.needsResume)
    }

    func testScreenAndSystemSleepOverlapAndUserStopCancelsRecovery() {
        var state = TBSenderSleepState()
        state.sleep(system: false, activeSession: true)
        state.sleep(system: true, activeSession: false)
        XCTAssertFalse(state.wake(system: false), "A screen notification cannot resume a sleeping system")
        XCTAssertTrue(state.isSleeping)
        state.cancelResume()
        XCTAssertTrue(state.wake(system: true))
        XCTAssertFalse(state.needsResume, "Explicit Stop while asleep must stay stopped")
    }

    func testEveryDisplaySleepCycleParksPanelExactlyOnce() {
        var state = TBSenderSleepState()
        XCTAssertFalse(state.wake(system: false), "An unsolicited wake must not mark the display asleep")
        for _ in 0..<3 {
            XCTAssertTrue(state.sleep(system: false, activeSession: false))
            XCTAssertFalse(state.sleep(system: false, activeSession: false))
            XCTAssertTrue(state.screensSleeping)
            XCTAssertFalse(state.systemSleeping)
            XCTAssertFalse(state.wake(system: true), "A duplicate system wake cannot cancel display sleep")
            XCTAssertTrue(state.wake(system: false))
            XCTAssertFalse(state.wake(system: false))
            XCTAssertFalse(state.isSleeping)
            XCTAssertFalse(state.needsResume)
        }
    }

    func testDisplayWakeRestoresSessionIntentWithoutFakingSystemSleep() {
        var state = TBSenderSleepState()
        state.sleep(system: false, activeSession: true)
        XCTAssertTrue(state.needsResume)
        XCTAssertTrue(state.wake(system: false))
        XCTAssertFalse(state.screensSleeping)
        XCTAssertTrue(state.needsResume, "Parked capture must resume after a display wake")
        XCTAssertFalse(state.systemSleeping)
        state.cancelResume() // user Stop wins
        state.sleep(system: false, activeSession: false)
        XCTAssertTrue(state.wake(system: false))
        XCTAssertFalse(state.needsResume, "Stopped session stays stopped across display sleep")
    }

    func testConnectionDuringDisplaySleepResumesUnlessStopped() {
        var state = TBSenderSleepState()
        XCTAssertTrue(state.sleep(system: false, activeSession: false))
        XCTAssertFalse(state.sleep(system: false, activeSession: true))
        XCTAssertTrue(state.needsResume)
        state.cancelResume()
        XCTAssertTrue(state.wake(system: false))
        XCTAssertFalse(state.needsResume)
    }

    func testInactiveSleepDoesNotCreateAnAutomaticConnection() {
        var state = TBSenderSleepState()
        state.sleep(system: false, activeSession: false)
        XCTAssertTrue(state.wake(system: false))
        XCTAssertFalse(state.needsResume)
    }

    func testDirectMirrorKeepsLastChangeWithoutFurtherCallbacks() {
        var frames = TBIdleFrameRefresh<Int>()
        XCTAssertNil(frames.refresh(now: 0))
        frames.captureDirect(1, now: 0)
        frames.captureDirect(2, now: 0.1)
        XCTAssertNil(frames.refresh(now: 0.5))
        for tick in 2...180 {
            XCTAssertEqual(frames.refresh(now: Double(tick) / 2), 2)
            XCTAssertTrue(frames.isIdle)
        }
        frames.invalidate()
        XCTAssertFalse(frames.isIdle)
        XCTAssertNil(frames.refresh(now: 91))
        XCTAssertNil(frames.idle(now: 92))
        frames.captureDirect(3, now: 93)
        XCTAssertEqual(frames.refresh(now: 93.5), 3)
    }

    func testStaticDesktopIdleEventsRefreshBeforeReceiverVideoTimeoutForThirtySeconds() {
        var refresh = TBIdleFrameRefresh<Int>()
        refresh.capture(101, now: 0)
        XCTAssertNil(refresh.idle(now: 0.1))
        var lastPresentedAt = 0.0
        var refreshes = 0
        for tick in 1...1800 {
            let now = Double(tick) / 60
            if let image = refresh.refresh(now: now) {
                XCTAssertEqual(image, 101)
                XCTAssertLessThan(now - lastPresentedAt, 2, "Receiver must not mistake an unchanged desktop for signal loss")
                lastPresentedAt = now
                refreshes += 1
            }
        }
        XCTAssertGreaterThan(refreshes, 50)
        XCTAssertLessThanOrEqual(refreshes, 60, "Static refresh must stay within 2 fps")
        XCTAssertLessThan(30 - lastPresentedAt, 2)
    }

    func testChangedImageReplacesIdleImageAndSuspensionCannotResurrectOldContent() {
        var refresh = TBIdleFrameRefresh<String>()
        refresh.capture("first", now: 10)
        refresh.capture("changed", now: 10.2)
        XCTAssertNil(refresh.idle(now: 10.3))
        XCTAssertEqual(refresh.idle(now: 10.8), "changed")
        refresh.invalidate()
        XCTAssertNil(refresh.refresh(now: 11.8))
        XCTAssertNil(refresh.refresh(now: 50))
        refresh.capture("resumed", now: 51)
        XCTAssertNil(refresh.refresh(now: 52), "Live capture must not be replayed without a new idle confirmation")
        XCTAssertEqual(refresh.idle(now: 52), "resumed")
    }

    func testFailedPreflightDoesNotOverrideSuccessfulScreenCaptureKitAccess() {
        var access = TBScreenCaptureAccess()
        XCTAssertNil(access.diagnosticPermission(preflight: false))
        access.recordSuccess()
        XCTAssertEqual(access.diagnosticPermission(preflight: false), true)
        let encoderFailure = NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.failedToStart.rawValue)
        access.recordFailure(encoderFailure)
        XCTAssertEqual(access.diagnosticPermission(preflight: false), true)
        XCTAssertFalse(TBScreenCaptureAccess.isPermissionDenied(encoderFailure))
    }

    func testOnlyExplicitScreenCaptureDenialReportsMissingPermission() {
        var access = TBScreenCaptureAccess()
        let failure = NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        access.recordFailure(failure)
        XCTAssertEqual(access.diagnosticPermission(preflight: false), false)
        XCTAssertTrue(TBScreenCaptureAccess.isPermissionDenied(failure))
        XCTAssertFalse(TBScreenCaptureAccess.isPermissionDenied(NSError(domain: "Network", code: failure.code)))
        XCTAssertEqual(access.diagnosticPermission(preflight: true), true, "A new grant must replace the earlier denial")
    }
}
