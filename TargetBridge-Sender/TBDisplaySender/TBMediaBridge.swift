import Foundation
import Network
import AppKit
import Observation
import Security

private final class TBMediaTransport: @unchecked Sendable {
    enum Event: Sendable { case connected, registry(TBMediaRegistry), status(TBMediaStatus), unavailable(camera: Bool, microphone: Bool), failed(String) }
    // Also serializes native camera queues and HAL writes across reconnects.
    static let queue = DispatchQueue(label: "com.revoyage.sender.media", qos: .userInitiated)
    let connection: NWConnection
    let event: @Sendable (Event) -> Void
    private var buffer = Data()
    private var handshake: TBMediaHandshake
    private var authenticated: Bool { handshake.authenticated }
    private var supportsBandwidthLimit = false
    private var cancelled = false
    private var deadline = ProcessInfo.processInfo.systemUptime + 8
    private var timer: DispatchSourceTimer?
    private var cameraEnabled = false
    private var microphoneEnabled = false
    private var cameraRetryAfter = 0.0
    private var microphoneRetryAfter = 0.0
    private var cameraBlockedSince: Double?
    private var lastCameraDelivery = 0.0
    private var lastMicrophoneDelivery = 0.0
    private var cameraUnavailable = false
    private var microphoneUnavailable = false
    private var allowed = TBMediaSelection()
    private var requested = TBMediaSelection()
    private var demandTimer: DispatchSourceTimer?
    private var cameraMbps = 25.0
    private var activity: NSObjectProtocol?
    private var sequenceGate = TBMediaSequenceGate()

    init(host: String, localIP: String?, key: String, event: @escaping @Sendable (Event) -> Void) throws {
        self.event = event
        handshake = try TBMediaHandshake(key: key)
        let (dialHost, parameters) = try TBWiredConnection.dial(host: host, localIP: localIP)
        connection = NWConnection(host: dialHost, port: NWEndpoint.Port(rawValue: TBMediaProtocol.port)!, using: parameters)
    }
    func start() {
        Self.queue.async { [self] in
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.cancelled else { return }
                switch state {
                case .ready: self.receive()
                case .failed: self.fail("connection_failed")
                default: break
                }
            }
            connection.start(queue: Self.queue)
            let timer = DispatchSource.makeTimerSource(queue: Self.queue)
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler { [weak self] in
                guard let self, !self.cancelled else { return }
                if ProcessInfo.processInfo.systemUptime > self.deadline { self.fail("connection_timeout"); return }
                if self.authenticated { self.send(.heartbeat) }
            }
            self.timer = timer; timer.resume()
        }
    }
    func stop() { Self.queue.async { [self] in finish() } }
    private func finish() {
        guard !cancelled else { return }; cancelled = true
        demandTimer?.cancel(); demandTimer = nil; endActivity()
        timer?.cancel(); timer = nil; connection.stateUpdateHandler = nil; connection.cancel()
        buffer.removeAll(); tb_virtual_camera_stop(); tb_virtual_microphone_stop()
    }
    private func fail(_ error: String) { guard !cancelled else { return }; finish(); event(.failed(error)) }
    private func send(_ type: TBMediaPacket, _ payload: Data = Data()) {
        guard !cancelled else { return }
        connection.send(content: TBMediaProtocol.packet(type, payload), completion: .contentProcessed { [weak self] error in
            if error != nil { self?.fail("connection_failed") }
        })
    }
    // Opting a device in never starts capture. Only active OS readers can do so.
    func configure(camera: String?, microphone: String?, cameraMbps: Double) {
        Self.queue.async { [self] in
            guard authenticated, !cancelled else { return }
            allowed = TBMediaSelection(camera: camera, microphone: microphone)
            self.cameraMbps = cameraMbps
            if allowed.isEmpty {
                demandTimer?.cancel(); demandTimer = nil
            } else if demandTimer == nil {
                let poll = DispatchSource.makeTimerSource(queue: Self.queue)
                poll.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200), leeway: .milliseconds(20))
                poll.setEventHandler { [weak self] in self?.refreshDemand() }
                demandTimer = poll
                poll.resume()
                activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                   reason: "ReVoyage on-demand media")
            }
            refreshDemand()
            if allowed.isEmpty { endActivity() }
        }
    }
    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
    }
    private func refreshDemand() {
        guard !cancelled else { return }
        let video = allowed.camera == nil ? 0 : tb_virtual_camera_demand()
        let audio = allowed.microphone == nil ? 0 : tb_virtual_microphone_demand()
        let now = ProcessInfo.processInfo.systemUptime
        // An unreadable property is never consent to capture. Keep polling
        // independently so a missing extension cannot disarm the other input.
        var next = allowed.requested(cameraReaders: video, microphoneReaders: audio)
        // Heartbeats only prove the control connection is alive. Allow time
        // for the first frame even at the minimum camera bandwidth (1 Mbps).
        if cameraEnabled && now - lastCameraDelivery > 4 { cameraRetryAfter = now + 2 }
        if microphoneEnabled && now - lastMicrophoneDelivery > 4 { microphoneRetryAfter = now + 2 }
        if video == 0 { cameraRetryAfter = 0 }
        if audio == 0 { microphoneRetryAfter = 0 }
        if now < cameraRetryAfter { next.camera = nil }
        if now < microphoneRetryAfter { next.microphone = nil }
        if !sequenceGate.awaitingConfiguration {
            if next.camera != nil && requested.camera == nil && tb_virtual_camera_start() != 0 {
                cameraRetryAfter = now + 2
                next.camera = nil
            }
            if next.microphone != nil && requested.microphone == nil && tb_virtual_microphone_start() != 0 {
                microphoneRetryAfter = now + 2
                next.microphone = nil
            }
        }
        let cameraFailed = video < 0 || now < cameraRetryAfter
        let microphoneFailed = audio < 0 || now < microphoneRetryAfter
        if cameraFailed != cameraUnavailable || microphoneFailed != microphoneUnavailable {
            cameraUnavailable = cameraFailed
            microphoneUnavailable = microphoneFailed
            event(.unavailable(camera: cameraFailed, microphone: microphoneFailed))
        }
        switch requested.transition(to: next, awaiting: sequenceGate.awaitingConfiguration) {
        case .none: return
        case .cancel:
            // Never accept an activation ACK after the reader left.
            fail("disconnected"); return
        case .configure: break
        }
        guard supportsBandwidthLimit || next.camera == nil || cameraMbps == 25 else { fail("bandwidth_unsupported"); return }
        if next.camera == nil { tb_virtual_camera_stop(); cameraBlockedSince = nil }
        if next.microphone == nil { tb_virtual_microphone_stop() }
        cameraEnabled = false; microphoneEnabled = false
        requested = next
        sequenceGate.beginConfiguration()
        deadline = ProcessInfo.processInfo.systemUptime + (next.isEmpty ? 3 : 130)
        do {
            send(.request, try JSONEncoder().encode(TBMediaRequest(cameraID: next.camera, microphoneID: next.microphone,
                                                                    cameraMbps: supportsBandwidthLimit ? cameraMbps : nil)))
        } catch { fail("invalid_media") }
    }
    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self, !self.cancelled else { return }
            if let data {
                self.buffer.append(data)
                do {
                    while let (type, payload) = try TBMediaProtocol.drain(&self.buffer) { try self.handle(type, payload) }
                } catch { self.fail("invalid_media"); return }
            }
            if error != nil || complete { self.fail("connection_failed"); return }
            self.receive()
        }
    }
    private func handle(_ type: TBMediaPacket, _ data: Data) throws {
        if !authenticated {
            if let reply = try handshake.receive(type, data) { send(.authentication, reply) }
            if authenticated { deadline = ProcessInfo.processInfo.systemUptime + 8; event(.connected) }
            return
        }
        switch type {
        case .registry:
            guard data.count <= 65_536 else { throw TBMediaProtocol.Failure.invalidPacket }
            let registry = try JSONDecoder().decode(TBMediaRegistry.self, from: data)
            guard registry.isValid else { throw TBMediaProtocol.Failure.invalidPacket }; supportsBandwidthLimit = registry.supportsBandwidthLimit == true; event(.registry(registry))
        case .status:
            let status = try JSONDecoder().decode(TBMediaStatus.self, from: data)
            guard sequenceGate.awaitingConfiguration, data.count <= 8192, status.isValid, !status.cameraActive || requested.camera != nil,
                  !status.microphoneActive || requested.microphone != nil else { throw TBMediaProtocol.Failure.invalidPacket }
            if status.error != "permission_pending" {
                // Samples queued before the command ACK belong to the previous
                // capture generation; the ACK starts a fresh sequence domain.
                // The receiver stops both capture sessions before reporting
                // an open failure, but keeps the control connection usable.
                if status.error == "device_busy" || status.error == "capture_failed" {
                    let retry = ProcessInfo.processInfo.systemUptime + 2
                    if requested.camera != nil { cameraRetryAfter = retry; tb_virtual_camera_stop() }
                    if requested.microphone != nil { microphoneRetryAfter = retry; tb_virtual_microphone_stop() }
                    requested = TBMediaSelection()
                    cameraBlockedSince = nil
                    sequenceGate.reset()
                    deadline = ProcessInfo.processInfo.systemUptime + 8
                    event(.status(status))
                    refreshDemand()
                    return
                }
                if !status.error.isEmpty { fail(status.error); return }
                guard status.cameraActive == (requested.camera != nil), status.microphoneActive == (requested.microphone != nil)
                else { throw TBMediaProtocol.Failure.invalidPacket }
                sequenceGate.reset()
                cameraEnabled = status.cameraActive; microphoneEnabled = status.microphoneActive
                lastCameraDelivery = ProcessInfo.processInfo.systemUptime
                lastMicrophoneDelivery = lastCameraDelivery
                if !cameraEnabled { tb_virtual_camera_stop() }; if !microphoneEnabled { tb_virtual_microphone_stop() }
                deadline = ProcessInfo.processInfo.systemUptime + 8
            }
            event(.status(status))
            refreshDemand()
        case .heartbeat:
            guard data.isEmpty else { throw TBMediaProtocol.Failure.invalidPacket }
            if !sequenceGate.awaitingConfiguration { deadline = ProcessInfo.processInfo.systemUptime + 8 }
        case .jpeg:
            guard try sequenceGate.acceptJPEG(data) else { return }
            if cameraEnabled {
                let image = data.dropFirst(8)
                let result = image.withUnsafeBytes { tb_virtual_camera_push_jpeg($0.bindMemory(to: UInt8.self).baseAddress, image.count) }
                if result < 0 { throw TBMediaProtocol.Failure.invalidPacket }
                // A single full queue is normal. A stuck sink otherwise drops
                // every subsequent frame while reporting an active camera.
                if result == 0 {
                    cameraBlockedSince = nil
                    lastCameraDelivery = ProcessInfo.processInfo.systemUptime
                }
                else {
                    let now = ProcessInfo.processInfo.systemUptime
                    if let since = cameraBlockedSince {
                        if now - since >= 1 {
                            cameraRetryAfter = now + 2
                            refreshDemand()
                        }
                    } else { cameraBlockedSince = now }
                }
            }
        case .pcm:
            guard try sequenceGate.acceptPCM(data) else { return }
            if microphoneEnabled {
                let pcm = data.dropFirst(8)
                let result = pcm.withUnsafeBytes { tb_virtual_microphone_push_pcm($0.bindMemory(to: UInt8.self).baseAddress, pcm.count) }
                if result == 0 {
                    lastMicrophoneDelivery = ProcessInfo.processInfo.systemUptime
                } else {
                    microphoneRetryAfter = ProcessInfo.processInfo.systemUptime + 2
                    refreshDemand()
                }
            }
        default: throw TBMediaProtocol.Failure.invalidPacket
        }
    }
}

@MainActor @Observable
final class TBMediaBridge {
    static let shared = TBMediaBridge()
    var host = TBDisplaySenderService.shared.sessions.first(where: \.isConnected)?.receiverIP
        ?? UserDefaults.standard.string(forKey: "com.revoyage.sender.receiverStorageHost.v1")
        ?? UserDefaults.standard.string(forKey: "com.revoyage.sender.pairing-host.v2") ?? ""
    private(set) var state = "disconnected"
    private(set) var devices: [TBMediaDevice] = []
    private(set) var cameras: [TBMediaDevice] = []
    private(set) var microphones: [TBMediaDevice] = []
    private(set) var cameraID: String?
    private(set) var microphoneID: String?
    private(set) var cameraUnavailable = false
    private(set) var microphoneUnavailable = false
    private(set) var cameraActive = false
    private(set) var microphoneActive = false
    private(set) var cameraPermission = "notDetermined"
    private(set) var microphonePermission = "notDetermined"
    @ObservationIgnored private var transport: TBMediaTransport?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var bandwidthInterface = ""
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var delay = 0.5
    @ObservationIgnored private var sleeping = false
    @ObservationIgnored private var inactive = false
    @ObservationIgnored private var locked = false
    private static let selectionKey = "com.revoyage.sender.mediaSelection.v1"
    private struct SavedDevices: Codable {
        let host: String
        let identity: String?
        let camera: String?
        let microphone: String?
    }
    private var saved: SavedDevices?
    private var canResume: Bool { !sleeping && !inactive && !locked && TBConsoleSession.allowsCapture }
    var hasSelection: Bool { saved != nil }


    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.selectionKey),
           let choice = try? JSONDecoder().decode(SavedDevices.self, from: data),
           !choice.host.isEmpty, choice.camera != nil || choice.microphone != nil {
            saved = choice
            host = choice.host
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            _ = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch name {
                    case NSWorkspace.willSleepNotification: self.sleeping = true
                    case NSWorkspace.didWakeNotification: self.sleeping = false
                    case NSWorkspace.sessionDidResignActiveNotification: self.inactive = true
                    default: self.inactive = false
                    }
                    self.updateAvailability()
                }
            }
        }
        for value in [true, false] {
            let name = Notification.Name(value ? "com.apple.screenIsLocked" : "com.apple.screenIsUnlocked")
            _ = DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.locked = value
                    self?.updateAvailability()
                }
            }
        }
        scheduleRestore()
    }

    private func updateAvailability() {
        if sleeping || inactive || locked { pause() }
        else { scheduleRestore() }
    }

    // Only restore an explicit choice. Never substitute the first device of
    // the same kind when the receiver publishes a different inventory.
    private func scheduleRestore(waitForRelease: Bool = false) {
        guard let choice = saved, transport == nil, retry == nil,
              !sleeping, !inactive, !locked else { return }
        let attempt = generation
        let wait = delay
        delay = min(15, delay * 2)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            // The iMac's Stop Sharing control closes TCP as well. Never
            // restart that capture for a reader that has not released it.
            if waitForRelease {
                while !Task.isCancelled {
                    let idle = await withCheckedContinuation { continuation in
                        TBMediaTransport.queue.async {
                            continuation.resume(returning:
                                (choice.camera == nil || tb_virtual_camera_demand() == 0) &&
                                (choice.microphone == nil || tb_virtual_microphone_demand() == 0))
                        }
                    }
                    if idle { break }
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            guard let self, !Task.isCancelled, self.generation == attempt else { return }
            self.retry = nil
            guard self.canResume else { self.scheduleRestore(); return }
            if let id = choice.identity, let session = TBDisplaySenderService.shared.sessions.first(where: {
                $0.isConnected && TBReceiverPairingCredential.verifiedIdentity(forReceiver: $0.receiverIP) == id
            }) { self.host = session.receiverIP }
            self.connect()
        }
    }

    func connect() {
        pause()
        guard canResume else { scheduleRestore(); return }
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { state = "receiver_required"; return }
        if let choice = saved {
            let identity = TBReceiverPairingCredential.verifiedIdentity(forReceiver: host)
            if choice.host != host && (identity == nil || choice.identity != identity) {
                forgetSelection()
            } else if let expected = choice.identity, identity != expected {
                state = "device_missing"
                return
            }
        }
        let key = TBReceiverPairingCredential.localConnectionCode
        self.host = host; state = "connecting"; let attempt = generation
        let transport: TBMediaTransport
        do {
            let link = try TBWiredConnection.select(host: host, localIP: TBDisplaySenderService.shared.wiredLocalIP(forReceiver: host), links: TBWiredConnection.currentLinks())
            bandwidthInterface = link.name
            transport = try TBMediaTransport(host: host, localIP: link.ip, key: key, event: { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.generation == attempt else { return }
                switch event {
                case .connected: self.state = "connected"
                case .registry(let registry):
                    self.devices = registry.devices; self.cameraPermission = registry.cameraPermission
                    self.cameras = registry.devices.filter { $0.kind == "camera" }
                    self.microphones = registry.devices.filter { $0.kind == "microphone" }
                    self.microphonePermission = registry.microphonePermission
                    self.delay = 0.5
                    if let choice = self.saved {
                        let video = self.cameras.first { $0.id == choice.camera }?.id
                        let audio = self.microphones.first { $0.id == choice.microphone }?.id
                        if video != self.cameraID || audio != self.microphoneID {
                            self.apply(camera: video, microphone: audio)
                        }
                        if video != choice.camera || audio != choice.microphone { self.state = "device_missing" }
                        else if self.state == "device_missing" { self.state = "connected" }
                    }
                case .status(let status):
                    if status.error == "permission_pending" { self.state = "permission_pending"; return }
                    self.cameraActive = status.cameraActive
                    self.microphoneActive = status.microphoneActive
                    self.state = status.error.isEmpty ? "connected" : status.error
                case .unavailable(let camera, let microphone):
                    self.cameraUnavailable = camera
                    self.microphoneUnavailable = microphone
                case .failed(let error):
                    let remoteClose = error == "connection_failed" && !self.devices.isEmpty
                    self.pause()
                    self.state = error
                    if ["disconnected", "connection_timeout", "connection_failed"].contains(error) {
                        self.scheduleRestore(waitForRelease: remoteClose)
                    }
                }
            }
        }) } catch {
            state = error as? TBWiredConnection.Failure == .linkTooSlow ? "link_too_slow" : "wired_required"
            scheduleRestore(); return
        }
        self.transport = transport; transport.start()
    }
    func configure(camera: String?, microphone: String?) {
        guard transport != nil,
              camera == nil || devices.contains(where: { $0.id == camera && $0.kind == "camera" }),
              microphone == nil || devices.contains(where: { $0.id == microphone && $0.kind == "microphone" }) else { return }
        if camera == nil && microphone == nil { forgetSelection() }
        else {
            let choice = SavedDevices(host: host, identity: TBReceiverPairingCredential.verifiedIdentity(forReceiver: host),
                                      camera: camera, microphone: microphone)
            saved = choice
            UserDefaults.standard.set(try? JSONEncoder().encode(choice), forKey: Self.selectionKey)
        }
        apply(camera: camera, microphone: microphone)
    }

    private func apply(camera: String?, microphone: String?) {
        cameraID = camera; microphoneID = microphone
        let service = TBDisplaySenderService.shared
        let interface = bandwidthInterface
        let capacity = service.videoLinkCapacity(for: interface)
        let allocation = service.bandwidthAllocation(for: interface)
        transport?.configure(camera: camera, microphone: microphone, cameraMbps: allocation.cameraCeiling(capacity: capacity))
    }
    private func forgetSelection() {
        saved = nil
        UserDefaults.standard.removeObject(forKey: Self.selectionKey)
    }

    func disconnect() {
        forgetSelection()
        pause()
    }

    func pause() {
        retry?.cancel(); retry = nil
        generation = UUID(); transport?.stop(); transport = nil; devices = []; cameras = []; microphones = []
        cameraUnavailable = false; microphoneUnavailable = false
        cameraID = nil; microphoneID = nil; cameraActive = false; microphoneActive = false; state = "disconnected"
    }
}
