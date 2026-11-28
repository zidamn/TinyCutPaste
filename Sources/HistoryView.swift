import AppKit
import UniformTypeIdentifiers

private final class HistoryTable: NSTableView {
    var copySelection: (() -> Void)?
    var copyIndex: ((Int) -> Bool)?
    var deleteSelection: (() -> Void)?
    var dismissWindow: (() -> Void)?
    var contextDeleteRow: ((Int) -> Void)?
    var contextCopyRow: ((Int) -> Void)?

    override func keyDown(with event: NSEvent) {
        let code = event.keyCode
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if code == 36 || code == 76 { copySelection?() }
        else if code == 51 || code == 117 { deleteSelection?() } // Backspace / Forward Delete
        else if code == 53 { dismissWindow?() }
        else if flags.isEmpty, let chars = event.charactersIgnoringModifiers, let digit = Int(chars), (1...9).contains(digit) {
            _ = copyIndex?(digit - 1)
        } else {
            super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        guard row >= 0 else { return nil }
        selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        let menu = NSMenu()
        let copyItem = NSMenuItem(title: "Copy", action: #selector(menuCopy(_:)), keyEquivalent: "")
        copyItem.target = self; copyItem.tag = row
        let deleteItem = NSMenuItem(title: "Delete", action: #selector(menuDelete(_:)), keyEquivalent: "")
        deleteItem.target = self; deleteItem.tag = row
        menu.addItem(copyItem)
        menu.addItem(deleteItem)
        return menu
    }

    @objc private func menuCopy(_ sender: NSMenuItem) { contextCopyRow?(sender.tag) }
    @objc private func menuDelete(_ sender: NSMenuItem) { contextDeleteRow?(sender.tag) }
}

private final class HistoryCell: NSTableCellView {
    let preview = NSImageView()
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let shortcut = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        shortcut.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        shortcut.textColor = .tertiaryLabelColor
        shortcut.alignment = .right
        shortcut.setContentHuggingPriority(.required, for: .horizontal)
        shortcut.setContentCompressionResistancePriority(.required, for: .horizontal)

        title.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingTail
        preview.imageScaling = .scaleProportionallyUpOrDown

        let labels = NSStackView(views: [title, detail])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 3

        let row = NSStackView(views: [preview, labels, shortcut])
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            preview.widthAnchor.constraint(equalToConstant: 40),
            preview.heightAnchor.constraint(equalToConstant: 40),
            shortcut.widthAnchor.constraint(greaterThanOrEqualToConstant: 26),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            labels.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
            title.widthAnchor.constraint(equalTo: labels.widthAnchor),
            detail.widthAnchor.constraint(equalTo: labels.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }
}

final class HistoryViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let history: InMemoryHistory
    private let onRestore: () -> Void
    private let onDismiss: () -> Void
    private var displayed: [HistoryEntry] = []
    private let previews = NSCache<NSUUID, NSImage>()
    private var expiryTimer: Timer?

    private let table = HistoryTable()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let pausedButton = NSButton(checkboxWithTitle: "Pause", target: nil, action: nil)
    private let accessButton = NSButton(title: "Allow Clipboard Access…", target: nil, action: nil)
    private let autoPasteButton = NSButton(title: "Enable Auto-Paste…", target: nil, action: nil)
    private let exclusions = NSPopUpButton()
    private let addExclusion = NSButton(title: "Exclude App…", target: nil, action: nil)
    private let removeExclusion = NSButton(title: "Remove", target: nil, action: nil)
    private let clearButton = NSButton(title: "Clear", target: nil, action: nil)

    init(history: InMemoryHistory, onRestore: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.history = history
        self.onRestore = onRestore
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
        previews.countLimit = 32
        previews.totalCostLimit = 8 * 1_024 * 1_024
    }

    required init?(coder: NSCoder) { nil }
    deinit { expiryTimer?.invalidate() }

    override func loadView() {
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        view = effect

        pausedButton.target = self; pausedButton.action = #selector(togglePaused)
        accessButton.target = self; accessButton.action = #selector(requestAccess)
        accessButton.controlSize = .small
        autoPasteButton.target = self; autoPasteButton.action = #selector(requestAutoPastePermission)
        autoPasteButton.controlSize = .small
        pausedButton.controlSize = .small
        summaryLabel.font = .systemFont(ofSize: 12, weight: .medium); summaryLabel.textColor = .secondaryLabelColor
        statusLabel.font = .systemFont(ofSize: 11); statusLabel.textColor = .secondaryLabelColor

        let header = NSStackView(views: [summaryLabel, NSView(), autoPasteButton, accessButton, pausedButton])
        header.alignment = .centerY; header.spacing = 8

        let column = NSTableColumn(identifier: .init("history"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 54
        table.style = .plain
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = false
        table.target = self
        table.action = #selector(copySelected)
        table.copySelection = { [weak self] in self?.copySelected() }
        table.copyIndex = { [weak self] row in self?.copyRow(row) ?? false }
        table.deleteSelection = { [weak self] in self?.deleteSelected() }
        table.dismissWindow = { [weak self] in self?.onDismiss() }
        table.contextCopyRow = { [weak self] row in self?.copyRow(row) }
        table.contextDeleteRow = { [weak self] row in self?.deleteRow(row) }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        exclusions.controlSize = .small
        exclusions.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addExclusion.controlSize = .small; addExclusion.target = self; addExclusion.action = #selector(excludeApp)
        removeExclusion.controlSize = .small; removeExclusion.target = self; removeExclusion.action = #selector(removeApp)
        clearButton.controlSize = .small; clearButton.target = self; clearButton.action = #selector(clearHistory)

        let footer = NSStackView(views: [exclusions, addExclusion, removeExclusion, NSView(), clearButton])
        footer.alignment = .centerY; footer.spacing = 6

        let hint = NSTextField(labelWithString: "Enter / 1–9 / ⌘1–⌘9 paste · ⌫ delete · Esc close")
        hint.font = .systemFont(ofSize: 10); hint.textColor = .tertiaryLabelColor

        let stack = NSStackView(views: [header, statusLabel, scroll, footer, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 260),
        ])
        for row in [header, statusLabel, scroll, footer, hint] as [NSView] {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        reload()
    }

    func prepareForDisplay() {
        reload()
        if !displayed.isEmpty {
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            table.scrollRowToVisible(0)
        }
        view.window?.makeFirstResponder(table)
    }

    /// Release UI row references and decoded thumbnail bitmaps while the popup is hidden.
    func releaseViewCaches() {
        expiryTimer?.invalidate()
        expiryTimer = nil
        displayed = []
        previews.removeAllObjects()
        if isViewLoaded {
            table.reloadData()
        }
    }

    /// Handles panel-wide shortcuts (Return, 1–9 / ⌘1–⌘9 paste, ⌫ / ⌘⌫ delete, Esc dismiss).
    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let code = event.keyCode
        if code == 53 && flags.isEmpty {
            onDismiss()
            return true
        }
        if (code == 36 || code == 76) && flags.isEmpty {
            copySelected()
            return true
        }
        if (code == 51 || code == 117) && (flags.isEmpty || flags == .command) {
            deleteSelected()
            return true
        }
        if (flags.isEmpty || flags == .command),
           let chars = event.charactersIgnoringModifiers,
           let digit = Int(chars), (1...9).contains(digit) {
            return copyRow(digit - 1)
        }
        return false
    }

    func reload() {
        guard isViewLoaded else { return }
        let selectedRow = table.selectedRow
        let selectedID = displayed.indices.contains(selectedRow) ? displayed[selectedRow].id : nil
        displayed = history.activeEntries()
        if displayed.isEmpty { previews.removeAllObjects() }
        table.reloadData()
        if let selectedID, let index = displayed.firstIndex(where: { $0.id == selectedID }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else if !displayed.isEmpty {
            let fallback = min(max(0, selectedRow), displayed.count - 1)
            table.selectRowIndexes(IndexSet(integer: fallback), byExtendingSelection: false)
        }
        updateControls()
        scheduleNextExpiry()
    }

    private func scheduleNextExpiry() {
        expiryTimer?.invalidate()
        expiryTimer = nil
        guard let earliest = displayed.map(\.expiresAt).min() else { return }
        let timer = Timer(fire: earliest, interval: 0, repeats: false) { [weak self] _ in
            self?.reload()
        }
        expiryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updateControls() {
        pausedButton.state = history.paused ? .on : .off
        accessButton.isHidden = !history.needsClipboardAccess
        autoPasteButton.isHidden = FinderPermissions.granted

        let mb = Double(history.totalBytes) / 1_048_576.0
        let count = history.entries.count
        summaryLabel.stringValue = String(format: "Clipboard · %d %@ · %.1f MB", count, count == 1 ? "item" : "items", mb)

        if let issue = history.lastIssue {
            statusLabel.stringValue = issue
        } else if history.paused {
            statusLabel.stringValue = "Capture is paused."
        } else if displayed.isEmpty {
            statusLabel.stringValue = "No copies yet — copy anything to start."
        } else {
            statusLabel.stringValue = ""
        }
        statusLabel.isHidden = statusLabel.stringValue.isEmpty

        exclusions.removeAllItems()
        if history.excludedApplications.isEmpty {
            exclusions.addItem(withTitle: "No excluded apps")
            exclusions.isEnabled = false
            removeExclusion.isEnabled = false
        } else {
            history.excludedApplications.forEach { exclusions.addItem(withTitle: appName($0)) }
            exclusions.isEnabled = true
            removeExclusion.isEnabled = true
        }
        clearButton.isEnabled = !history.entries.isEmpty
    }

    func numberOfRows(in tableView: NSTableView) -> Int { displayed.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard displayed.indices.contains(row) else { return nil }
        let cell = table.makeView(withIdentifier: .init("history-cell"), owner: self) as? HistoryCell ?? HistoryCell()
        cell.identifier = .init("history-cell")
        let entry = displayed[row]
        cell.title.stringValue = entry.metadata.title
        let app = entry.metadata.sourceApplication.map(appName) ?? "Unknown app"
        let time = entry.capturedAt.formatted(date: .omitted, time: .shortened)
        let excerpt = entry.metadata.excerpt.replacingOccurrences(of: "\n", with: " ")
        cell.detail.stringValue = "\(time) · \(app)" + (excerpt.isEmpty ? "" : " · \(excerpt)")
        cell.shortcut.stringValue = row < 9 ? "⌘\(row + 1)" : ""

        if let cached = previews.object(forKey: entry.id as NSUUID) {
            cell.preview.image = cached
        } else if let data = entry.metadata.thumbnail, let image = NSImage(data: data) {
            let decodedCost = HistoryLimits.thumbnailPixels * HistoryLimits.thumbnailPixels * 4
            previews.setObject(image, forKey: entry.id as NSUUID, cost: decodedCost)
            cell.preview.image = image
        } else {
            let symbol = entry.metadata.kind == .text ? "doc.text" : "photo"
            cell.preview.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        return cell
    }

    @objc private func copySelected() {
        _ = copyRow(table.selectedRow)
    }

    @discardableResult
    private func copyRow(_ row: Int) -> Bool {
        guard displayed.indices.contains(row) else { return false }
        let entry = displayed[row]
        do {
            try history.restore(id: entry.id)
            onRestore()
            return true
        } catch {
            statusLabel.stringValue = error.localizedDescription
            statusLabel.isHidden = false
            reload()
            return false
        }
    }

    private func deleteSelected() {
        deleteRow(table.selectedRow)
    }

    private func deleteRow(_ row: Int) {
        guard displayed.indices.contains(row) else { return }
        let id = displayed[row].id
        previews.removeObject(forKey: id as NSUUID)
        _ = history.delete(id: id)
    }

    @objc private func togglePaused() {
        history.setPaused(pausedButton.state == .on)
    }

    @objc private func requestAccess() {
        history.requestClipboardAccess()
    }

    @objc private func requestAutoPastePermission() {
        FinderPermissions.request()
    }

    @objc private func clearHistory() {
        previews.removeAllObjects()
        history.clear()
    }

    @objc private func excludeApp() {
        guard let window = view.window else { return }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.allowsMultipleSelection = true
        picker.canChooseDirectories = false
        picker.prompt = "Exclude"
        picker.message = "Copies made while these apps are active will not be saved."
        picker.beginSheetModal(for: window) { [weak self] result in
            guard result == .OK, let self else { return }
            let ids = picker.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
            self.history.addExcludedApplications(ids)
        }
    }

    @objc private func removeApp() {
        history.removeExcludedApplication(at: exclusions.indexOfSelectedItem)
    }

    private func appName(_ identifier: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else { return identifier }
        return FileManager.default.displayName(atPath: url.path)
    }
}
