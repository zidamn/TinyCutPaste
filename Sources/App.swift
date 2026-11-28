import AppKit
import ApplicationServices
import Carbon
import FinderSync
import ServiceManagement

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
    private lazy var hotKey = HistoryHotKey { [weak self] in self?.toggleHistoryWindow() }

    private var statusItem: NSStatusItem?
    private var pauseMenuItem: NSMenuItem?
    private var clearMenuItem: NSMenuItem?
    private var window: NSWindow?
    private var tabs: NSTabViewController?
    private var historyVC: HistoryViewController?
    private var setupStatusLabel: NSTextField?
    private var accessibilityObserver: NSObjectProtocol?
    private var windowRefreshTimer: Timer?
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
            if self.window?.isVisible == true {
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
            // System TCC updates can settle ~0.1s after the notification fires.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.syncKeyboardPermission()
            }
        }

        let launchedAtLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !launchedAtLogin {
            showWindow(tab: FinderPermissions.granted && FIFinderSyncController.isExtensionEnabled ? 0 : 1)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow(tab: 0)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        windowRefreshTimer?.invalidate()
        windowRefreshTimer = nil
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

    private func syncKeyboardPermission() {
        if !FinderPermissions.granted {
            keyboard.stop()
            coordinator.cancel()
        } else if !keyboard.running {
            _ = keyboard.start()
        }
        if window?.isVisible == true {
            refreshSetupStatus()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hideWindow()
        return false
    }

    // MARK: - Menu Bar

    private func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "scissors", accessibilityDescription: "TinyCutPaste")
        let menu = NSMenu()

        let showHistory = NSMenuItem(title: "Show Clipboard History (\(HistoryHotKey.displayTitle))", action: #selector(openHistoryTab), keyEquivalent: "")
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

        let setup = NSMenuItem(title: "Setup & Permissions…", action: #selector(openSetupTab), keyEquivalent: ",")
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

    // MARK: - Window

    private func toggleHistoryWindow() {
        if let window, window.isVisible, NSApp.isActive, tabs?.selectedTabViewItemIndex == 0 {
            hideWindow()
        } else {
            showWindow(tab: 0)
        }
    }

    private func hideWindow() {
        windowRefreshTimer?.invalidate()
        windowRefreshTimer = nil
        window?.orderOut(nil)
        historyVC?.releaseViewCaches()
        NSApp.hide(nil)
    }

    private func showWindow(tab index: Int) {
        if window == nil { buildWindow() }
        tabs?.selectedTabViewItemIndex = index
        if index == 0 { historyVC?.prepareForDisplay() }
        syncKeyboardPermission()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if windowRefreshTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                self?.syncKeyboardPermission()
            }
            timer.tolerance = 0.5
            windowRefreshTimer = timer
        }
    }

    private func buildWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "TinyCutPaste"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 520)
        window.delegate = self

        let tabs = NSTabViewController()
        tabs.tabStyle = .segmentedControlOnTop

        let historyVC = HistoryViewController(history: history, dismiss: { [weak self] in self?.hideWindow() })
        self.historyVC = historyVC
        let historyTab = NSTabViewItem(viewController: historyVC)
        historyTab.label = "History"
        tabs.addTabViewItem(historyTab)

        let setupVC = NSViewController()
        setupVC.view = buildSetupView()
        let setupTab = NSTabViewItem(viewController: setupVC)
        setupTab.label = "Setup"
        tabs.addTabViewItem(setupTab)

        self.tabs = tabs
        window.contentViewController = tabs
        self.window = window
    }

    private func buildSetupView() -> NSView {
        let container = NSView()
        let title = NSTextField(labelWithString: "Cut. Paste. Finder handles it.")
        title.font = .systemFont(ofSize: 20, weight: .semibold)

        let instructions = NSTextField(wrappingLabelWithString:
            "• In Finder: press ⌘X to Cut and ⌘V to Paste (or right-click → Cut / Paste).\n" +
            "• Anywhere: press \(HistoryHotKey.displayTitle) to open Clipboard History.\n" +
            "• History stays in memory only and clears automatically when you quit TinyCutPaste."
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

        let closeBtn = NSButton(title: "Hide Window", target: self, action: #selector(hideWindowAction))
        let quitBtn = NSButton(title: "Quit TinyCutPaste", target: self, action: #selector(quitApp))
        let buttons = NSStackView(views: [closeBtn, quitBtn])
        buttons.spacing = 10

        let stack = NSStackView(views: [title, instructions, status, extensionsButton, permissionsButton, loginCheckbox, note, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 24),
        ])
        for row in [instructions, status, note] as [NSView] {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return container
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

    @objc private func openHistoryTab() { showWindow(tab: 0) }
    @objc private func openSetupTab() { showWindow(tab: 1) }
    @objc private func togglePauseFromMenu() { history.setPaused(!history.paused) }
    @objc private func clearHistoryFromMenu() { history.clear() }
    @objc private func hideWindowAction() { hideWindow() }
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
