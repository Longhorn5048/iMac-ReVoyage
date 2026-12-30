// Appended to TBMediaBridge.swift. Only loopback and in-memory readers.
// Do not touch Sender preferences, the display connection or real devices.
enum TBConsoleSession { static var allowsCapture = true }
enum TBDisplaySenderService {
    struct Session { let isConnected: Bool; let receiverIP: String }
    struct Settings {
        let sessions: [Session] = []
        func wiredLocalIP(forReceiver: String) -> String? { nil }
        func videoLinkCapacity(for: String) -> Double { 900 }
        func bandwidthAllocation(for: String) -> Settings { self }
        func cameraCeiling(capacity: Double) -> Double { 25 }
    }
    static let shared = Settings()
}
extension TBReceiverPairingCredential {
    static let localConnectionCode = String(repeating: "0", count: 64)
    static func verifiedIdentity(forReceiver: String) -> String? { nil }
}
extension TBWiredConnection {
    enum Failure: Error { case linkTooSlow }
    static func currentLinks() -> [String] { ["loopback"] }
    static func select(host: String, localIP: String?, links: [String]) throws -> (ip: String, name: String) {
        ("127.0.0.1", "lo0")
    }
}
private extension TBMediaTransport {
    func probeAndRelease() {
        Self.queue.sync {
            video = 1
            refreshDemand()
            // Hold the serial queue so a fast local ACK cannot win the race.
            precondition(sequenceGate.awaitingConfiguration)
            video = 0
            refreshDemand()
            precondition(cancelled)
        }
    }
}
private extension TBMediaBridge {
    func waitUntil(_ predicate: () -> Bool, line: Int = #line) async {
        for _ in 0..<160 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
        fatalError("Restore timeout at line \(line), state \(state)")
    }
    static func runTest() async {
        let first = TBMediaBridge()
        precondition(!first.hasSelection && first.transport == nil)
        first.host = "127.0.0.1"
        first.connect()
        await first.waitUntil { first.devices.count == 2 }
        first.configure(camera: "fixture-camera", microphone: "fixture-microphone")
        let old = first.transport!
        old.probeAndRelease()
        await first.waitUntil { first.transport !== old && first.cameraID != nil && first.microphoneID != nil }
        precondition(!first.cameraActive && !first.microphoneActive)
        TBMediaTransport.queue.sync { audio = 1 }
        await first.waitUntil { first.microphoneActive && !first.cameraActive }
        TBMediaTransport.queue.sync { audio = 0 }
        await first.waitUntil { !first.microphoneActive }
        first.pause()
        let restored = TBMediaBridge()
        await restored.waitUntil { restored.cameraID != nil && restored.microphoneID != nil }
        restored.locked = true
        restored.updateAvailability()
        precondition(restored.transport == nil && restored.hasSelection)
        restored.sleeping = true
        restored.locked = false
        restored.updateAvailability()
        precondition(restored.retry == nil)
        restored.sleeping = false
        restored.updateAvailability()
        await restored.waitUntil { restored.cameraID != nil && restored.microphoneID != nil }
        restored.configure(camera: nil, microphone: "fixture-microphone")
        restored.pause()
        let micOnly = TBMediaBridge()
        await micOnly.waitUntil { micOnly.microphoneID != nil }
        precondition(micOnly.cameraID == nil)
        micOnly.configure(camera: "fixture-camera", microphone: "fixture-microphone")
        micOnly.transport!.probeAndRelease()
        await micOnly.waitUntil { micOnly.retry != nil }
        micOnly.disconnect()
        try? await Task.sleep(for: .milliseconds(750))
        precondition(micOnly.transport == nil && micOnly.retry == nil)
        precondition(!TBMediaBridge().hasSelection)
        print("Short probe, next reader, launch, lock, wake, single opt-out and disconnect passed")
    }
}
Task { @MainActor in
    await TBMediaBridge.runTest()
    exit(0)
}
dispatchMain()
