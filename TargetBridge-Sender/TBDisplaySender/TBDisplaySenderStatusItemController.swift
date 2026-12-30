import AppKit
import Combine
import Carbon

@MainActor
final class TBDisplaySenderStatusItemController: NSObject {
    private let service: TBDisplaySenderService
    nonisolated(unsafe) private var statusItem: NSStatusItem?
    private var cancellables = Set<AnyCancellable>()
    private var hasActivated = false
    private var openMainWindow: (() -> Void)?
    nonisolated(unsafe) private var reconnectHotKey: EventHotKeyRef?
    nonisolated(unsafe) private var hotKeyHandler: EventHandlerRef?

    init(service: TBDisplaySenderService) {
        self.service = service
        super.init()
        bind()
        observeApplicationLifecycle()
    }

    deinit {
        if let reconnectHotKey { UnregisterEventHotKey(reconnectHotKey) }
        if let hotKeyHandler { RemoveEventHandler(hotKeyHandler) }
        let item = statusItem
        DispatchQueue.main.async { [item] in
            if let item {
                NSStatusBar.system.removeStatusItem(item)
            }
        }
    }

    private func bind() {
        service.$showsMenuBarIcon.combineLatest(service.$hidesDockIcon)
            .sink { [weak self] showsMenuBarIcon, hidesDockIcon in
                guard let self, self.hasActivated else { return }
                // Published values arrive before their backing properties change.
                self.syncVisibility(showsMenuBarIcon: showsMenuBarIcon, hidesDockIcon: hidesDockIcon)
            }
            .store(in: &cancellables)

        service.objectWillChange
            .sink { [weak self] _ in
                // Published notifications precede their new values.
                DispatchQueue.main.async { [weak self] in self?.refreshStatusItem() }
            }
            .store(in: &cancellables)
    }

    private func observeApplicationLifecycle() {
        NotificationCenter.default.publisher(for: NSApplication.didFinishLaunchingNotification)
            .sink { [weak self] _ in
                self?.activate()
            }
            .store(in: &cancellables)
    }

    func activate(openMainWindow: (() -> Void)? = nil) {
        if let openMainWindow { self.openMainWindow = openMainWindow }
        guard !hasActivated else { return }
        hasActivated = true
        registerReconnectShortcut()
        syncVisibility(showsMenuBarIcon: service.showsMenuBarIcon, hidesDockIcon: service.hidesDockIcon)
    }

    private func syncVisibility(showsMenuBarIcon: Bool, hidesDockIcon: Bool) {
        // Install a recovery entry before removing the Dock entry. Keep the
        // user's menu-bar preference for when the Dock icon is restored.
        if showsMenuBarIcon || hidesDockIcon {
            ensureStatusItem()
            refreshStatusItem()
        }
        let policy: NSApplication.ActivationPolicy = hidesDockIcon ? .accessory : .regular
        if NSApp.activationPolicy() != policy {
            let visibleWindows = NSApp.windows.filter { $0.isVisible && $0.canBecomeKey }
            let keyWindow = NSApp.keyWindow
            let wasActive = NSApp.isActive
            if NSApp.setActivationPolicy(policy) {
                // AppKit can hide windows during a policy change. Restore only
                // windows that were already visible, without disturbing streaming.
                DispatchQueue.main.async {
                    visibleWindows.forEach { $0.orderFront(nil) }
                    keyWindow?.makeKeyAndOrderFront(nil)
                    if wasActive { NSApp.activate(ignoringOtherApps: true) }
                }
            }
        }
        if !showsMenuBarIcon && !hidesDockIcon {
            removeStatusItem()
        }
    }

    private func ensureStatusItem() {
        guard statusItem == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "TargetBridge")
        item.button?.imagePosition = .imageOnly
        item.button?.toolTip = TBDisplaySenderL10n.topBarToolTip(service.language)

        // Assign one menu instance for the lifetime of the status item and
        // repopulate it lazily in `menuNeedsUpdate(_:)`. Swapping `item.menu`
        // out from under an open/tracking menu leaves macOS holding an
        // orphaned, invisible menu window that swallows clicks at the menu's
        // location — the "dead zone" below the menu bar icon.
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    private func removeStatusItem() {
        guard let item = statusItem else { return }
        NSStatusBar.system.removeStatusItem(item)
        statusItem = nil
    }

    private func refreshStatusItem() {
        guard let item = statusItem else { return }
        let symbol = service.anyStreaming ? "display.2" :
            (service.anyConnected ? "link.circle.fill" : (service.anyRecovering ? "arrow.triangle.2.circlepath" : "display"))
        let base = NSImage(systemSymbolName: symbol, accessibilityDescription: service.summaryStatusText())
        // A check badge remains visible in monochrome menu bars too.
        if service.anyStreaming || service.anyConnected {
            let image = NSImage(size: NSSize(width: 28, height: 18), flipped: false) { rect in
                base?.draw(in: NSRect(x: 0, y: 1, width: 19, height: 16))
                NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
                    .draw(in: NSRect(x: 17, y: 0, width: 11, height: 11))
                return true
            }
            image.isTemplate = true
            item.button?.image = image
        } else { item.button?.image = base }
        item.button?.toolTip = service.summaryStatusText()
    }

    private func registerReconnectShortcut() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                key.signature == 0x52565243, key.id == 1 else { return OSStatus(eventNotHandledErr) }
            let controller = Unmanaged<TBDisplaySenderStatusItemController>.fromOpaque(context).takeUnretainedValue()
            TBLog.connection.notice("Global reconnect shortcut received")
            Task { @MainActor [weak controller] in controller?.service.reconnectAll(force: true) }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        guard installed == noErr else { return }
        let result = RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(cmdKey | optionKey | controlKey),
            EventHotKeyID(signature: 0x52565243, id: 1), GetApplicationEventTarget(), 0, &reconnectHotKey)
        service.setReconnectShortcutAvailable(result == noErr)
        if result == noErr { TBLog.connection.notice("Global reconnect shortcut registered") }
        if result != noErr { TBLog.connection.error("Reconnect shortcut registration failed: \(result, privacy: .public)") }
    }

    private func rebuildMenuItems(in menu: NSMenu) {
        menu.removeAllItems()

        let titleItem = NSMenuItem(title: "TargetBridge", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)

        let statusItem = NSMenuItem(title: service.summaryStatusText(), action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        menu.addItem(statusItem)

        if !service.localInterfaces.isEmpty {
            let ipItem = NSMenuItem(title: TBDisplaySenderL10n.topBarIP(service.language, service.localInterfaceSummaryText), action: nil, keyEquivalent: "")
            ipItem.isEnabled = false
            menu.addItem(ipItem)
        }

        for session in service.sessions {
            let line = "\(service.sessionTitle(for: session)): \(session.statusText)"
            let sessionItem = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            sessionItem.isEnabled = false
            menu.addItem(sessionItem)
        }

        menu.addItem(.separator())

        let openItem = NSMenuItem(
            title: TBDisplaySenderL10n.showMainWindow(service.language),
            action: #selector(showMainWindow),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        let reconnect = NSMenuItem(title: TBDisplaySenderL10n.text("sender.reconnect", service.language),
            action: #selector(reconnectAll), keyEquivalent: "")
        reconnect.target = self
        reconnect.isEnabled = service.canReconnect
        menu.addItem(reconnect)
        let force = NSMenuItem(title: TBDisplaySenderL10n.text("sender.force_reconnect", service.language),
            action: #selector(forceReconnectAll), keyEquivalent: "r")
        force.keyEquivalentModifierMask = [.command, .option, .control]
        force.target = self
        force.isEnabled = service.canReconnect
        menu.addItem(force)
        let setup = NSMenuItem(title: TBDisplaySenderL10n.text("sender.setup.title", service.language),
            action: #selector(showSetup), keyEquivalent: "")
        setup.target = self
        menu.addItem(setup)

        let addItem = NSMenuItem(
            title: TBDisplaySenderL10n.addSessionButton(service.language),
            action: #selector(addSession),
            keyEquivalent: ""
        )
        addItem.target = self
        menu.addItem(addItem)

        let stopAllItem = NSMenuItem(
            title: TBDisplaySenderL10n.stopAllButton(service.language),
            action: #selector(stopAll),
            keyEquivalent: ""
        )
        stopAllItem.target = self
        stopAllItem.isEnabled = service.sessions.contains { $0.canStopSession }
        menu.addItem(stopAllItem)

        let dockItem = NSMenuItem(
            title: TBDisplaySenderL10n.text("sender.toggle.hide_dock_icon", service.language),
            action: #selector(toggleDockIcon),
            keyEquivalent: ""
        )
        dockItem.target = self
        dockItem.state = service.hidesDockIcon ? .on : .off
        menu.addItem(dockItem)

        let hideItem = NSMenuItem(
            title: TBDisplaySenderL10n.hideMenuBarIcon(service.language),
            action: #selector(hideStatusItem),
            keyEquivalent: ""
        )
        hideItem.target = self
        hideItem.isEnabled = !service.hidesDockIcon
        menu.addItem(hideItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: TBDisplaySenderL10n.quitApp(service.language), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // Menu-item handlers run while the menu is still dismissing. Doing work
    // synchronously here (activating the app, ordering windows front, mutating
    // observed session state) interrupts the menu window's fade-out: its alpha
    // animates to 0 but the window is never closed, leaving an invisible
    // menu-layer window that swallows clicks at the menu's footprint. Deferring
    // to the next runloop tick lets the menu fully tear down first.
    private func runAfterMenuDismissal(_ action: @escaping () -> Void) {
        DispatchQueue.main.async(execute: action)
    }

    @objc
    private func showMainWindow() {
        runAfterMenuDismissal { [weak self] in
            self?.openMainWindow?()
            NSApp.activate(ignoringOtherApps: true)
            for window in NSApp.windows {
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    @objc
    private func addSession() {
        runAfterMenuDismissal { [service] in
            service.addSession()
        }
    }

    @objc
    private func stopAll() {
        runAfterMenuDismissal { [service] in
            service.stopAll()
        }
    }

    @objc private func reconnectAll() {
        runAfterMenuDismissal { [service] in service.reconnectAll() }
    }

    @objc private func forceReconnectAll() {
        runAfterMenuDismissal { [service] in service.reconnectAll(force: true) }
    }

    @objc private func showSetup() {
        runAfterMenuDismissal { [weak self] in
            self?.openMainWindow?()
            self?.service.showingSetup = true
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc
    private func hideStatusItem() {
        runAfterMenuDismissal { [service] in
            if !service.hidesDockIcon { service.showsMenuBarIcon = false }
        }
    }

    @objc
    private func toggleDockIcon() {
        runAfterMenuDismissal { [service] in
            service.hidesDockIcon.toggle()
        }
    }

    @objc
    private func quitApp() {
        runAfterMenuDismissal {
            NSApp.terminate(nil)
        }
    }
}

extension TBDisplaySenderStatusItemController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenuItems(in: menu)
    }
}
