import AppKit
import ApplicationServices
import Carbon
import FinderSync
import ServiceManagement

/// Floating borderless popup panel for Clipboard History.
/// Becomes key so arrow keys, 1–9 / ⌘1–⌘9, ⌫/⌘⌫, Return, and Esc work immediately.
private final class HistoryPanel: NSPanel {
    var keyEquivalentHandler: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if keyEquivalentHandler?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if keyEquivalentHandler?(event) == true { return }
        super.keyDown(with: event)
    }
}

/// Single-process personal menu-bar application.
/// Owns Finder shortcuts (⌘X/⌘V), Finder right-click menu bridge, in-memory history, and UI.
@main final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let coordinator = NativeCoordinator()
    private lazy var keyboard = FinderKeyboard(owner: coordinator)
    private lazy var history = InMemoryHistory(clipboard: coordinator.clipboard)
    private lazy var menuServer = FinderMenuServer(
        status: { [unowned self] in self.coordinator.clipboard.menuStatus },
        receive: { [weak self] command in self?.coordinator.handle(command) }
    )
    private lazy var hotKey = HistoryHotKey { [weak self] in self?.toggleHistoryPanel() }

    private var statusItem: NSStatusItem?
    private var pauseMenuItem: NSMenuItem?
    private var clearMenuItem: NSMenuItem?
    private var historyPanel: HistoryPanel?
    private var historyVC: HistoryViewController?
    private var previousApp: NSRunningApplication?
    private var clickOutsideMonitor: Any?
    private var panelOpenedAt: TimeInterval = 0
    private var setupWindow: NSWindow?
    private var setupStatusLabel: NSTextField?
    private var accessibilityObserver: NSObjectProtocol?
    private var setupRefreshTimer: Timer?
    private let permissionsQueue = DispatchQueue(label: "local.TinyCutPaste.finder-permission", qos: .userInitiated)
    private var requestingAutomation = false

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusBar()
        _ = menuServer.start()
        _ = keyboard.start()
        _ = hotKey.start()
        history.onChange = { [weak self] in
            guard let self else { return }
            if self.historyPanel?.isVisible == true {
                self.historyVC?.reload()
            }
            self.updateStatusMenu()
        }
        history.start()

        // Observe macOS's native Accessibility permission notification instead of polling while idle.
        accessibilityObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.syncKeyboardPermission()
            }
        }

        let launchedAtLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !launchedAtLogin {
            if FinderPermissions.granted && FIFinderSyncController.isExtensionEnabled {
                showHistoryPanel()
            } else {
                showSetupWindow()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showHistoryPanel()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        removeClickOutsideMonitor()
        setupRefreshTimer?.invalidate()
        setupRefreshTimer = nil
        if let observer = accessibilityObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            accessibilityObserver = nil
        }
        hotKey.stop()
        keyboard.stop()
        menuServer.stop()
        coordinator.cancel()
        history.stop()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === historyPanel {
            hideHistoryPanel()
        } else if sender === setupWindow {
            hideSetupWindow()
        }
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let panel = notification.object as? NSWindow, panel === historyPanel else { return }
        guard panel.attachedSheet == nil else { return }
        // Ignore transient resign events during the initial activation handoff.
        guard ProcessInfo.processInfo.systemUptime - panelOpenedAt > 0.35 else { return }
        hideHistoryPanel(restorePreviousApp: false)
    }

    private func installClickOutsideMonitor() {
        removeClickOutsideMonitor()
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, let panel = self.historyPanel, panel.isVisible, panel.attachedSheet == nil else { return }
            self.hideHistoryPanel(restorePreviousApp: false)
        }
    }

    private func removeClickOutsideMonitor() {
        if let monitor = clickOutsideMonitor {
            NSEvent.removeMonitor(monitor)
            clickOutsideMonitor = nil
        }
    }

    private func syncKeyboardPermission() {
        if !FinderPermissions.granted {
            keyboard.stop()
            coordinator.cancel()
        } else if !keyboard.running {
            _ = keyboard.start()
        }
        if setupWindow?.isVisible == true {
            refreshSetupStatus()
        }
        if historyPanel?.isVisible == true {
            historyVC?.reload()
        }
    }

    // MARK: - Menu Bar

    private func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "scissors", accessibilityDescription: "TinyCutPaste")
        let menu = NSMenu()

        let showHistory = NSMenuItem(title: "Show Clipboard History (\(HistoryHotKey.displayTitle))", action: #selector(openHistoryAction), keyEquivalent: "")
        showHistory.target = self
        menu.addItem(showHistory)

        let pause = NSMenuItem(title: "Pause Capture", action: #selector(togglePauseFromMenu), keyEquivalent: "")
        pause.target = self
        self.pauseMenuItem = pause
        menu.addItem(pause)

        let clear = NSMenuItem(title: "Clear History", action: #selector(clearHistoryFromMenu), keyEquivalent: "")
        clear.target = self
        self.clearMenuItem = clear
        menu.addItem(clear)

        menu.addItem(.separator())

        let setup = NSMenuItem(title: "Setup & Permissions…", action: #selector(openSetupAction), keyEquivalent: ",")
        setup.target = self
        menu.addItem(setup)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit TinyCutPaste", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        self.statusItem = item
        updateStatusMenu()
    }

    private func updateStatusMenu() {
        pauseMenuItem?.title = history.paused ? "Resume Capture" : "Pause Capture"
        let count = history.entries.count
        clearMenuItem?.title = count > 0 ? "Clear History (\(count))" : "Clear History"
        clearMenuItem?.isEnabled = count > 0
    }

    // MARK: - Floating History Popup Panel

    private func toggleHistoryPanel() {
        if let panel = historyPanel, panel.isVisible {
            hideHistoryPanel()
        } else {
            showHistoryPanel()
        }
    }

    private func showHistoryPanel() {
        if historyPanel == nil { buildHistoryPanel() }
        guard let panel = historyPanel else { return }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = front
        }
        panelOpenedAt = ProcessInfo.processInfo.systemUptime
        positionPanelNearCursor(panel)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        historyVC?.prepareForDisplay()
        installClickOutsideMonitor()
    }

    private func hideHistoryPanel(restorePreviousApp: Bool = true, pasteAfterRestore: Bool = false) {
        removeClickOutsideMonitor()
        let targetApp = previousApp
        historyPanel?.orderOut(nil)
        historyVC?.releaseViewCaches()
        guard restorePreviousApp else { return }
        if setupWindow?.isVisible != true {
            NSApp.hide(nil)
        }
        targetApp?.activate(options: [])
        if pasteAfterRestore {
            scheduleAutoPaste(target: targetApp, deadline: ProcessInfo.processInfo.systemUptime + 0.35)
        }
    }

    private func scheduleAutoPaste(target: NSRunningApplication?, deadline: TimeInterval) {
        let front = NSWorkspace.shared.frontmostApplication
        let ready: Bool
        if let target {
            ready = front?.processIdentifier == target.processIdentifier
        } else {
            ready = front?.bundleIdentifier != Bundle.main.bundleIdentifier
        }
        if ready || ProcessInfo.processInfo.systemUptime >= deadline {
            let pid = (front?.bundleIdentifier != Bundle.main.bundleIdentifier ? front?.processIdentifier : nil) ?? target?.processIdentifier
            performAutoPaste(targetPID: pid, targetBundle: front?.bundleIdentifier ?? target?.bundleIdentifier ?? "unknown")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) { [weak self] in
            self?.scheduleAutoPaste(target: target, deadline: deadline)
        }
    }

    private func performAutoPaste(targetPID: pid_t?, targetBundle: String) {
        guard FinderPermissions.granted else { return }
        if let pid = targetPID, Self.pressNativePasteMenuItem(pid: pid) { return }
        guard CGPreflightPostEventAccess(),
              let source = CGEventSource(stateID: .combinedSessionState),
              let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: true),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false),
              let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false) else {
            return
        }
        source.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )
        cmdDown.flags = .maskCommand
        down.flags = .maskCommand
        up.flags = .maskCommand
        cmdUp.flags = []
        cmdDown.post(tap: .cgAnnotatedSessionEventTap)
        down.post(tap: .cgAnnotatedSessionEventTap)
        up.post(tap: .cgAnnotatedSessionEventTap)
        cmdUp.post(tap: .cgAnnotatedSessionEventTap)
    }

    /// Invokes the target application's native Edit -> Paste (⌘V) menu item via Accessibility.
    private static func pressNativePasteMenuItem(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        guard let bar = FinderFocus.element(FinderFocus.attribute(app, kAXMenuBarAttribute)),
              let menus = FinderFocus.attribute(bar, kAXChildrenAttribute) as? [AXUIElement] else {
            return false
        }
        let editNames: Set<String> = ["Edit", "编辑", "編輯"]
        let pasteNames: Set<String> = ["Paste", "粘贴", "貼上"]
        let editMenus = menus.filter {
            guard let t = FinderFocus.attribute($0, kAXTitleAttribute) as? String else { return false }
            return editNames.contains(t)
        }
        let searchMenus = editMenus.isEmpty ? menus : editMenus
        for header in searchMenus {
            guard let submenus = FinderFocus.attribute(header, kAXChildrenAttribute) as? [AXUIElement] else { continue }
            for submenu in submenus {
                guard let items = FinderFocus.attribute(submenu, kAXChildrenAttribute) as? [AXUIElement] else { continue }
                for item in items {
                    guard let title = FinderFocus.attribute(item, kAXTitleAttribute) as? String,
                          pasteNames.contains(title),
                          let cmdChar = FinderFocus.attribute(item, kAXMenuItemCmdCharAttribute) as? String,
                          cmdChar.caseInsensitiveCompare("V") == .orderedSame else { continue }
                    let modifiers = (FinderFocus.attribute(item, kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue ?? 0
                    guard modifiers == 0 else { continue }
                    guard FinderFocus.attribute(item, kAXEnabledAttribute) as? Bool == true else { return false }
                    AXUIElementSetMessagingTimeout(item, 0.2)
                    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                }
            }
        }
        return false
    }

    private func buildHistoryPanel() {
        let size = NSSize(width: 480, height: 420)
        let panel = HistoryPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 400, height: 320)
        panel.delegate = self

        let vc = HistoryViewController(
            history: history,
            onRestore: { [weak self] in self?.hideHistoryPanel(restorePreviousApp: true, pasteAfterRestore: true) },
            onDismiss: { [weak self] in self?.hideHistoryPanel(restorePreviousApp: true, pasteAfterRestore: false) }
        )
        panel.contentViewController = vc
        panel.keyEquivalentHandler = { [weak vc] event in vc?.handleKeyEquivalent(event) ?? false }

        self.historyVC = vc
        self.historyPanel = panel
    }

    private func positionPanelNearCursor(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        let bounds = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)).insetBy(dx: 12, dy: 12)
        let size = panel.frame.size
        let x = min(max(mouse.x - 24, bounds.minX), max(bounds.minX, bounds.maxX - size.width))
        let y = min(max(mouse.y - size.height + 16, bounds.minY), max(bounds.minY, bounds.maxY - size.height))
        panel.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
    }

    // MARK: - Standalone Setup Window

    private func showSetupWindow() {
        if setupWindow == nil { buildSetupWindow() }
        syncKeyboardPermission()
        setupWindow?.center()
        setupWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if setupRefreshTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                self?.syncKeyboardPermission()
            }
            timer.tolerance = 0.5
            setupRefreshTimer = timer
        }
    }

    private func hideSetupWindow() {
        setupRefreshTimer?.invalidate()
        setupRefreshTimer = nil
        setupWindow?.orderOut(nil)
    }

    private func buildSetupWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 380),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "TinyCutPaste — Setup"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let container = NSView()
        let title = NSTextField(labelWithString: "Cut. Paste. Finder handles it.")
        title.font = .systemFont(ofSize: 20, weight: .semibold)

        let instructions = NSTextField(wrappingLabelWithString:
            "• Finder: press ⌘X to Cut and ⌘V to Paste (or right-click → Cut / Paste).\n" +
            "• Anywhere: press \(HistoryHotKey.displayTitle) for Clipboard History (1–9 / ⌘1–⌘9 copy, ⌫ delete).\n" +
            "• History stays in RAM only and clears when you quit TinyCutPaste."
        )
        instructions.font = .systemFont(ofSize: 13)

        let status = NSTextField(wrappingLabelWithString: "")
        status.textColor = .secondaryLabelColor
        self.setupStatusLabel = status

        let extensionsButton = NSButton(title: "Finder Extensions…", target: self, action: #selector(openExtensions))
        let permissionsButton = NSButton(title: "Shortcut & Finder Permissions…", target: self, action: #selector(requestPermissions))
        let loginCheckbox = NSButton(checkboxWithTitle: "Start at login", target: self, action: #selector(toggleLogin(_:)))
        loginCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off

        let note = NSTextField(wrappingLabelWithString: "Finder performs all file moves, conflict dialogs and Undo/Redo. Closing this window keeps TinyCutPaste running in the menu bar.")
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor

        let closeBtn = NSButton(title: "Close", target: self, action: #selector(closeSetupAction))
        let quitBtn = NSButton(title: "Quit TinyCutPaste", target: self, action: #selector(quitApp))
        let buttons = NSStackView(views: [closeBtn, quitBtn])
        buttons.spacing = 10

        let stack = NSStackView(views: [title, instructions, status, extensionsButton, permissionsButton, loginCheckbox, note, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 22),
        ])
        for row in [instructions, status, note] as [NSView] {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        window.contentView = container
        self.setupWindow = window
    }

    private func refreshSetupStatus() {
        let menuState = FIFinderSyncController.isExtensionEnabled ? "enabled" : "not enabled"
        let shortcutState = keyboard.running ? "ready" : "permission needed"
        let issue = coordinator.lastIssue.map { "\nLast issue: \($0)" } ?? ""
        setupStatusLabel?.stringValue =
            "Right-click Finder menu: \(menuState)\n" +
            "Finder ⌘X / ⌘V shortcuts: \(shortcutState)\n" +
            "Clipboard History hotkey: \(HistoryHotKey.displayTitle) (ready)" + issue
    }

    // MARK: - Actions

    @objc private func openHistoryAction() { showHistoryPanel() }
    @objc private func openSetupAction() { showSetupWindow() }
    @objc private func togglePauseFromMenu() { history.setPaused(!history.paused) }
    @objc private func clearHistoryFromMenu() { history.clear() }
    @objc private func closeSetupAction() { hideSetupWindow() }
    @objc private func quitApp() { NSApp.terminate(nil) }
    @objc private func openExtensions() { FIFinderSyncController.showExtensionManagementInterface() }

    @objc private func requestPermissions() {
        FinderPermissions.request()
        _ = keyboard.start()
        refreshSetupStatus()
        guard !requestingAutomation else { return }
        requestingAutomation = true
        permissionsQueue.async { [weak self] in
            var target = AEAddressDesc()
            let status = "com.apple.finder".utf8CString.withUnsafeBufferPointer {
                AECreateDesc(DescType(typeApplicationBundleID), $0.baseAddress, $0.count - 1, &target)
            }
            if status == noErr {
                defer { AEDisposeDesc(&target) }
                _ = AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, true)
            }
            DispatchQueue.main.async { [weak self] in
                self?.requestingAutomation = false
                self?.refreshSetupStatus()
            }
        }
    }

    @objc private func toggleLogin(_ sender: NSButton) {
        do {
            if sender.state == .on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
            let alert = NSAlert()
            alert.messageText = "Login setting unchanged"
            alert.informativeText = "macOS could not change Start at login. You can update it in System Settings → Login Items."
            alert.runModal()
        }
    }
}
