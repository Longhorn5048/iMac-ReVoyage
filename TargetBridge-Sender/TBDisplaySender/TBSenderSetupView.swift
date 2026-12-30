import AppKit
import SwiftUI

struct TBSenderSetupView: View {
    @ObservedObject var service: TBDisplaySenderService
    @Environment(\.dismiss) private var dismiss
    @State private var step = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(TBDisplaySenderL10n.text("sender.setup.title", service.language), systemImage: "display.2")
                .font(.title2.bold())
            Text(TBDisplaySenderL10n.text("sender.setup.step", service.language, ["step": "\(step + 1)"]))
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch step {
                    case 0: TBSenderSetupNetwork(service: service)
                    case 1: TBSenderSetupReceiver(service: service)
                    default:
                        if let session = service.sessions.first {
                            TBSenderSetupConnection(service: service, session: session)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Button(TBDisplaySenderL10n.text("sender.setup.later", service.language)) { dismiss() }
                Spacer()
                if step > 0 {
                    Button(TBDisplaySenderL10n.text("sender.setup.back", service.language)) { step -= 1 }
                }
                if step < 2 {
                    Button(TBDisplaySenderL10n.text("sender.setup.next", service.language)) { step += 1 }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(TBDisplaySenderL10n.text("sender.setup.finish", service.language)) {
                        UserDefaults.standard.set(true, forKey: "com.revoyage.sender.setup.completed.v1")
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!service.anyStreaming)
                }
            }
        }
        .padding(24)
        .frame(width: 650, height: 570)
        .task {
            service.refreshLocalInterfaces()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                service.refreshWiredInterfaces()
                service.refreshPrivacyPermissions()
            }
        }
    }
}

private struct TBSenderSetupNetwork: View {
    @ObservedObject var service: TBDisplaySenderService
    var body: some View {
        Text(TBDisplaySenderL10n.text("sender.setup.network", service.language))
            .fixedSize(horizontal: false, vertical: true)
        Label(TBDisplaySenderL10n.text(service.localInterfaces.isEmpty ? "sender.setup.no_link" : "sender.setup.link_ready", service.language),
              systemImage: service.localInterfaces.isEmpty ? "cable.connector" : "checkmark.circle.fill")
            .foregroundStyle(service.localInterfaces.isEmpty ? Color.orange : .green)
        Text(service.localInterfaceSummaryText)
            .font(.callout.monospaced()).textSelection(.enabled)
        HStack {
            Button(TBDisplaySenderL10n.text("sender.setup.network_settings", service.language)) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.network") { NSWorkspace.shared.open(url) }
            }
            Button(TBDisplaySenderL10n.refreshIPButton(service.language)) { service.refreshLocalInterfaces() }
        }
    }
}

private struct TBSenderSetupReceiver: View {
    @ObservedObject var service: TBDisplaySenderService
    var body: some View {
        Text(TBDisplaySenderL10n.text("sender.setup.receiver", service.language))
            .fixedSize(horizontal: false, vertical: true)
        Text(TBDisplaySenderL10n.text("sender.setup.remote_permissions", service.language))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if let session = service.sessions.first {
            TBSenderSetupReceiverPicker(service: service, session: session)
            Button(TBDisplaySenderL10n.text("sender.setup.control_imac", service.language), systemImage: "desktopcomputer") {
                guard let host = TBReceiverPairingCredential.normalizedHost(session.receiverIP),
                      let url = URL(string: "vnc://\(host)") else { return }
                NSWorkspace.shared.open(url)
            }
            .disabled(TBReceiverPairingCredential.normalizedHost(session.receiverIP) == nil)
        }
    }
}

private struct TBSenderSetupReceiverPicker: View {
    @ObservedObject var service: TBDisplaySenderService
    @ObservedObject var session: TBDisplaySenderSession
    var body: some View {
        Picker(TBDisplaySenderL10n.discoveredReceiver(service.language), selection: $session.selectedReceiverID) {
            Text(TBDisplaySenderL10n.text("sender.setup.manual_address", service.language)).tag("")
            ForEach(service.discoveredReceivers) { receiver in Text(receiver.displayText).tag(receiver.id) }
        }
        .onChange(of: session.selectedReceiverID) { _, id in
            if let receiver = service.discoveredReceivers.first(where: { $0.id == id }) {
                service.applyDiscoveredReceiver(receiver, to: session)
            }
        }
        .disabled(session.canStopSession)
        TextField(TBDisplaySenderL10n.text("sender.setup.imac_address", service.language), text: $session.receiverIP)
            .textFieldStyle(.roundedBorder)
            .disabled(session.hasActiveConnection)
    }
}

private struct TBSenderSetupConnection: View {
    @ObservedObject var service: TBDisplaySenderService
    @ObservedObject var session: TBDisplaySenderSession
    var body: some View {
        Text(TBDisplaySenderL10n.text("sender.setup.capture", service.language))
            .fixedSize(horizontal: false, vertical: true)
        Button(TBDisplaySenderL10n.text("sender.setup.screen_permission", service.language)) {
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
        }
        TBSenderSetupReceiverPicker(service: service, session: session)
        HStack {
            Button(TBDisplaySenderL10n.text("sender.setup.connect", service.language)) { session.connect() }
                .buttonStyle(.borderedProminent)
                .disabled(session.hasActiveConnection || session.receiverIP.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button(TBDisplaySenderL10n.text("sender.reconnect", service.language)) { service.reconnectAll() }
                .disabled(!service.canReconnect)
        }
        Label(session.statusText, systemImage: session.isStreaming ? "checkmark.circle.fill" : "display")
            .foregroundStyle(session.isStreaming ? Color.green : .secondary)
        Text(TBDisplaySenderL10n.text("sender.setup.recovery", service.language))
            .font(.callout).foregroundStyle(.secondary)
        if !service.reconnectShortcutAvailable {
            Text(TBDisplaySenderL10n.text("sender.shortcut.unavailable", service.language))
                .foregroundStyle(.orange)
        }
    }
}
