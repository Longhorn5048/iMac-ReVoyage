import SwiftUI

struct TBMediaSettingsView: View {
    let language: TBDisplaySenderLanguage
    var body: some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                Text(TBDisplaySenderL10n.text("sender.media.title", language)).font(.headline)
                Text(TBDisplaySenderL10n.text("sender.media.hint", language)).font(.footnote).foregroundStyle(.secondary)
                TBMediaConnectionSettings(language: language)
                TBMediaCaptureSettings(language: language)
                TBMediaInstallationSettings(language: language)
            }
        }
    }
}

private struct TBMediaConnectionSettings: View {
    let language: TBDisplaySenderLanguage
    @State private var bridge = TBMediaBridge.shared
    private func text(_ key: String) -> String { TBDisplaySenderL10n.text("sender.media." + key, language) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField(text("host"), text: $bridge.host).textFieldStyle(.roundedBorder)
                    .disabled(bridge.state == "connecting" || !bridge.devices.isEmpty)
                Button(text("connect")) { bridge.connect() }.disabled(bridge.state == "connecting" || !bridge.devices.isEmpty)
                Button(text("disconnect")) { bridge.disconnect() }.disabled(bridge.state == "disconnected" && !bridge.hasSelection)
            }
            Text(text("state." + bridge.state)).font(.footnote).foregroundStyle(.secondary)
        }
    }
}

private struct TBMediaCaptureSettings: View {
    let language: TBDisplaySenderLanguage
    @State private var bridge = TBMediaBridge.shared
    @State private var selectedCamera = ""
    @State private var selectedMicrophone = ""
    private func text(_ key: String) -> String { TBDisplaySenderL10n.text("sender.media." + key, language) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !bridge.devices.isEmpty {
                HStack {
                    Picker(text("camera"), selection: $selectedCamera) {
                        Text(text("choose")).tag("")
                        ForEach(bridge.cameras) { item in Text(item.name).tag(item.id) }
                    }
                    .disabled(bridge.cameraID != nil)
                    if bridge.cameraID != nil {
                        Text(text(bridge.cameraActive ? "capturing" : "standby"))
                            .foregroundStyle(bridge.cameraActive ? Color.orange : Color.secondary)
                    }
                    Button(text(bridge.cameraID == nil ? "enable" : "disable")) {
                        bridge.configure(camera: bridge.cameraID == nil ? selectedCamera : nil, microphone: bridge.microphoneID)
                    }.disabled((bridge.cameraID == nil && selectedCamera.isEmpty))
                }
                HStack {
                    Picker(text("microphone"), selection: $selectedMicrophone) {
                        Text(text("choose")).tag("")
                        ForEach(bridge.microphones) { item in Text(item.name).tag(item.id) }
                    }
                    .disabled(bridge.microphoneID != nil)
                    if bridge.microphoneID != nil {
                        Text(text(bridge.microphoneActive ? "capturing" : "standby"))
                            .foregroundStyle(bridge.microphoneActive ? Color.orange : Color.secondary)
                    }
                    Button(text(bridge.microphoneID == nil ? "enable" : "disable")) {
                        bridge.configure(camera: bridge.cameraID, microphone: bridge.microphoneID == nil ? selectedMicrophone : nil)
                    }.disabled((bridge.microphoneID == nil && selectedMicrophone.isEmpty))
                }
                if bridge.cameraUnavailable {
                    Text(text("state.camera_unavailable")).font(.footnote).foregroundStyle(.orange)
                }
                if bridge.microphoneUnavailable {
                    Text(text("state.microphone_unavailable")).font(.footnote).foregroundStyle(.orange)
                }
                Text(text("privacy")).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onChange(of: bridge.devices, initial: true) { _, devices in
            if let camera = bridge.cameraID { selectedCamera = camera }
            if let microphone = bridge.microphoneID { selectedMicrophone = microphone }
            if !devices.contains(where: { $0.kind == "camera" && $0.id == selectedCamera }) { selectedCamera = "" }
            if !devices.contains(where: { $0.kind == "microphone" && $0.id == selectedMicrophone }) { selectedMicrophone = "" }
        }
    }
}

private struct TBMediaInstallationSettings: View {
    let language: TBDisplaySenderLanguage
    @State private var virtualDevices = TBVirtualDevices.shared
    private func text(_ key: String) -> String { TBDisplaySenderL10n.text("sender.media." + key, language) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            HStack {
                Button(text("install_speaker")) { virtualDevices.installSpeaker() }
                Button(text("install_camera")) { virtualDevices.installCamera() }
                Button(text("install_microphone")) { virtualDevices.installMicrophone() }
            }.disabled(virtualDevices.busy)
            Text(text("speaker_hint")).font(.footnote).foregroundStyle(.secondary)
            Text(text("devices." + virtualDevices.state)).font(.footnote).foregroundStyle(.secondary)
        }
    }
}
