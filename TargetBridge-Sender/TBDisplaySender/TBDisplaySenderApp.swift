import SwiftUI

@main
struct TBDisplaySenderApp: App {
    @StateObject private var service = TBDisplaySenderService.shared
    private let statusItemController = TBDisplaySenderStatusItemController(service: TBDisplaySenderService.shared)

    var body: some Scene {
        WindowGroup("TargetBridge", id: "main") {
            TBSenderMainWindow(service: service, statusItemController: statusItemController)
                .frame(minWidth: 540)
                .task {
                    _ = TBMediaBridge.shared // Restore enabled inputs even when Settings stays closed.
                    TBSenderAutomation.handleLaunchArguments(CommandLine.arguments)
                }
                .onOpenURL { url in
                    if url.scheme == "targetbridge", url.host == "uninstall" {
                        do { try TBAppLifecycle.requestUninstall() }
                        catch { TBAppLifecycle.showError(error) }
                    } else { TBSenderAutomation.handle(url: url) }
                }
        }
        .defaultSize(width: 860, height: 860)
        .commands {
            CommandGroup(after: .appInfo) {
                Divider()
                Button(TBDisplaySenderL10n.text("sender.reconnect", service.language)) {
                    service.reconnectAll()
                }
                .disabled(!service.canReconnect)
                Button(TBDisplaySenderL10n.text("sender.force_reconnect", service.language)) {
                    service.reconnectAll(force: true)
                }
                .keyboardShortcut("r", modifiers: [.control, .option, .command])
                .disabled(!service.canReconnect)
            }
        }

        Settings {
            TBDisplaySenderSettingsView(service: service)
                .frame(minWidth: 760, minHeight: 620)
        }
    }
}

private struct TBSenderMainWindow: View {
    let service: TBDisplaySenderService
    let statusItemController: TBDisplaySenderStatusItemController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        TBDisplaySenderContentView(service: service)
            .task {
                statusItemController.activate(openMainWindow: { [openWindow] in openWindow(id: "main") })
            }
    }
}
