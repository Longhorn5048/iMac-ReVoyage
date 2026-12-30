// Appended to the production transport by test_media_bridge.sh. No physical devices.
enum TBWiredConnection {
    static func dial(host: String, localIP: String?) throws -> (NWEndpoint.Host, NWParameters) {
        (.ipv4(.loopback), .tcp)
    }
}
var rejectCamera = false, rejectMic = false, rejectPCM = false, blocked = false
var video: Int32 = 0, audio: Int32 = 0
func tb_virtual_camera_demand() -> Int32 { video }
func tb_virtual_microphone_demand() -> Int32 { audio }
func tb_virtual_camera_start() -> Int32 { precondition(video == 1); return rejectCamera ? -1 : 0 }
func tb_virtual_microphone_start() -> Int32 { precondition(audio == 1); return rejectMic ? -1 : 0 }
func tb_virtual_camera_stop() {}
func tb_virtual_microphone_stop() {}
func tb_virtual_camera_push_jpeg(_ bytes: UnsafePointer<UInt8>?, _ size: Int) -> Int32 { blocked ? 1 : 0 }
func tb_virtual_microphone_push_pcm(_ bytes: UnsafePointer<UInt8>?, _ size: Int) -> Int32 {
    defer { rejectPCM = false }
    return rejectPCM ? -1 : 0
}

private extension TBMediaTransport {
    func injectVideo(_ sequence: UInt8) throws {
        try handle(.jpeg, Data([0,0,0,0,0,0,0,sequence,1]))
    }
    // Inject a negative ACK at the same boundary as the real receiver.
    func failOpen(_ error: String, camera: Bool) throws {
        precondition(requested.isEmpty && !sequenceGate.awaitingConfiguration)
        video = camera ? 1 : 0
        audio = camera ? 0 : 1
        requested = allowed.requested(cameraReaders: video, microphoneReaders: audio)
        sequenceGate.beginConfiguration()
        let status = TBMediaStatus(schema: 1, cameraActive: false, microphoneActive: false, error: error)
        try handle(.status, JSONEncoder().encode(status))
        precondition(!cancelled && requested.isEmpty && !sequenceGate.awaitingConfiguration)
    }
}

let ready = DispatchSemaphore(value: 0)
let updated = DispatchSemaphore(value: 0)
var actual = [String]()
private let link = try TBMediaTransport(host: "127.0.0.1", localIP: nil, key: String(repeating: "0", count: 64)) { event in
    switch event {
    case .failed(let error): fatalError(error)
    case .registry: ready.signal()
    case .status(let status):
        actual.append(status.error.isEmpty ?
            (status.cameraActive ? "C" : "-") + (status.microphoneActive ? "M" : "-") : status.error)
        updated.signal()
    default: break
    }
}
link.start()
precondition(ready.wait(timeout: .now()+4) == .success)
func arm() { link.configure(camera: "fixture-camera", microphone: "fixture-microphone", cameraMbps: 25) }
arm()
precondition(updated.wait(timeout: .now()+0.5) == .timedOut)
for (v, a) in [(1,0), (1,1), (0,1), (0,0), (0,1), (0,0), (1,0)] {
    TBMediaTransport.queue.sync { video = Int32(v); audio = Int32(a) }
    precondition(updated.wait(timeout: .now()+3) == .success)
}
// Explicit disable must stop capture even if the virtual reader remains.
link.configure(camera: nil, microphone: nil, cameraMbps: 25)
precondition(updated.wait(timeout: .now()+3) == .success)
TBMediaTransport.queue.sync { video = 0 }
arm()
TBMediaTransport.queue.sync {
    precondition(actual == ["C-", "CM", "-M", "--", "-M", "--", "C-", "--"])
}
func expect(_ state: String) {
    precondition(updated.wait(timeout: .now()+4) == .success)
    TBMediaTransport.queue.sync { precondition(actual.last == state) }
}
// Missing or temporarily unavailable inputs can return without re-arming.
TBMediaTransport.queue.sync { video = -1; audio = 1 }
expect("-M")
TBMediaTransport.queue.sync { video = 1; rejectCamera = true }
precondition(updated.wait(timeout: .now()+0.5) == .timedOut)
TBMediaTransport.queue.sync { rejectCamera = false }
expect("CM")
TBMediaTransport.queue.sync { audio = -1 }
expect("C-")
TBMediaTransport.queue.sync { audio = 1; rejectMic = true }
precondition(updated.wait(timeout: .now()+0.5) == .timedOut)
TBMediaTransport.queue.sync { rejectMic = false; rejectPCM = true }
expect("CM")
expect("C-")
expect("CM")
// Persistent camera backpressure reopens the sink, transient drops do not.
try TBMediaTransport.queue.sync { blocked = true; try link.injectVideo(0) }
precondition(updated.wait(timeout: .now()+1.1) == .timedOut)
try TBMediaTransport.queue.sync { try link.injectVideo(1); blocked = false }
expect("-M")
expect("CM")
// No retry after the reader leaves.
TBMediaTransport.queue.sync { audio = 0; video = 0 }
expect("--")
TBMediaTransport.queue.sync { rejectCamera = true; video = 1 }
precondition(updated.wait(timeout: .now()+0.5) == .timedOut)
TBMediaTransport.queue.sync { video = 0; rejectCamera = false }
precondition(updated.wait(timeout: .now()+2.2) == .timedOut)
// The loopback service sends heartbeats but only one PCM packet and no
// video. Keep video flowing while audio stalls, then stall video alone.
try TBMediaTransport.queue.sync { try link.failOpen("device_busy", camera: true) }
expect("device_busy")
expect("C-")
TBMediaTransport.queue.sync { audio = 1 }
expect("CM")
for seq in 0..<3 {
    precondition(updated.wait(timeout: .now()+1) == .timedOut)
    try TBMediaTransport.queue.sync { try link.injectVideo(UInt8(seq)) }
}
expect("C-")
expect("CM")
TBMediaTransport.queue.sync { audio = 0 }
expect("C-")
precondition(updated.wait(timeout: .now()+2) == .timedOut)
expect("--")
expect("C-")
TBMediaTransport.queue.sync { video = 0 }
expect("--")
try TBMediaTransport.queue.sync { try link.failOpen("capture_failed", camera: false) }
expect("capture_failed")
expect("-M")
TBMediaTransport.queue.sync { audio = 0 }
expect("--")
try TBMediaTransport.queue.sync { try link.failOpen("device_busy", camera: false); audio = 0 }
expect("device_busy")
precondition(updated.wait(timeout: .now()+2.5) == .timedOut)
print("Transient open failures, stalled audio/video with live heartbeats and release during retry passed")
link.stop()
TBMediaTransport.queue.sync {}
