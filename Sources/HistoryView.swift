import AppKit
import UniformTypeIdentifiers

private final class HistoryTable: NSTableView {
    var copySelection: (() -> Void)?
    var dismissWindow: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { copySelection?() }
        else if event.keyCode == 53 { dismissWindow?() }
        else { super.keyDown(with: event) }
    }
}

private final class HistoryCell: NSTableCellView {
    let preview = NSImageView()
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingTail
        preview.imageScaling = .scaleProportionallyUpOrDown
        let labels = NSStackView(views: [title, detail])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 4
        let row = NSStackView(views: [preview, labels])
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            preview.widthAnchor.constraint(equalToConstant: 48),
            preview.heightAnchor.constraint(equalToConstant: 48),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            labels.widthAnchor.constraint(greaterThanOrEqualToConstant: 100),
            title.widthAnchor.constraint(equalTo: labels.widthAnchor),
            detail.widthAnchor.constraint(equalTo: labels.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }
}

final class HistoryViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let history: InMemoryHistory
    private let dismiss: () -> Void
    private var displayed: [HistoryEntry] = []
    private let previews = NSCache<NSUUID, NSImage>()
    private var expiryTimer: Timer?

    private let table = HistoryTable()
    private let search = NSSearchField()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let pausedButton = NSButton(checkboxWithTitle: "Pause capture", target: nil, action: nil)
    private let accessButton = NSButton(title: "Allow Clipboard Access…", target: nil, action: nil)
    private let exclusions = NSPopUpButton()
    private let addExclusion = NSButton(title: "Exclude App…", target: nil, action: nil)
    private let removeExclusion = NSButton(title: "Remove", target: nil, action: nil)
    private let clearButton = NSButton(title: "Clear History", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy Selected", target: nil, action: nil)

    init(history: InMemoryHistory, dismiss: @escaping () -> Void) {
        self.history = history
        self.dismiss = dismiss
        super.init(nibName: nil, bundle: nil)
        previews.countLimit = 32
        previews.totalCostLimit = 8 * 1_024 * 1_024
    }

    required init?(coder: NSCoder) { nil }
    deinit { expiryTimer?.invalidate() }

    override func loadView() {
        view = NSView()
        let title = NSTextField(labelWithString: "Clipboard History")
        title.font = .systemFont(ofSize: 20, weight: .semibold)

        let subtitle = NSTextField(wrappingLabelWithString: "Kept in memory only while TinyCutPaste runs (\(HistoryHotKey.displayTitle) to toggle). Click or press Return to copy, then press ⌘V wherever you want.")
        subtitle.textColor = .secondaryLabelColor

        pausedButton.target = self; pausedButton.action = #selector(togglePaused)
        accessButton.target = self; accessButton.action = #selector(requestAccess)
        statusLabel.font = .systemFont(ofSize: 12); statusLabel.textColor = .secondaryLabelColor
        let topBar = NSStackView(views: [pausedButton, accessButton, NSView(), summaryLabel])
        topBar.alignment = .centerY; topBar.spacing = 12
        summaryLabel.font = .systemFont(ofSize: 12); summaryLabel.textColor = .secondaryLabelColor

        search.placeholderString = "Search copied text or app name…"
        search.delegate = self

        let column = NSTableColumn(identifier: .init("history"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 64
        table.style = .inset
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = false
        table.target = self
        table.action = #selector(copySelected)
        table.copySelection = { [weak self] in self?.copySelected() }
        table.dismissWindow = { [weak self] in self?.dismiss() }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = true

        exclusions.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addExclusion.target = self; addExclusion.action = #selector(excludeApp)
        removeExclusion.target = self; removeExclusion.action = #selector(removeApp)
        clearButton.target = self; clearButton.action = #selector(clearHistory)
        copyButton.target = self; copyButton.action = #selector(copySelected)
        copyButton.keyEquivalent = "\r"

        let bottomBar = NSStackView(views: [exclusions, addExclusion, removeExclusion, clearButton, NSView(), copyButton])
        bottomBar.spacing = 8

        let note = NSTextField(wrappingLabelWithString: "Passwords/sensitive markers and Finder file copies are excluded. Up to \(HistoryLimits.entries) items or \(HistoryLimits.retainedBytes / 1_048_576) MB in RAM (24h expiry); nothing is written to disk.")
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [title, subtitle, topBar, statusLabel, search, scroll, bottomBar, note])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -18),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 240),
        ])
        for row in [subtitle, topBar, statusLabel, search, scroll, bottomBar, note] as [NSView] {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        reload()
    }

    func prepareForDisplay() {
        search.stringValue = ""
        reload()
        view.window?.makeFirstResponder(search)
        if !displayed.isEmpty {
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            table.scrollRowToVisible(0)
        }
    }

    /// Release UI row references and decoded thumbnail bitmaps while the window is hidden.
    func releaseViewCaches() {
        expiryTimer?.invalidate()
        expiryTimer = nil
        displayed = []
        previews.removeAllObjects()
        if isViewLoaded {
            table.reloadData()
        }
    }

    func reload() {
        guard isViewLoaded else { return }
        let selectedID = displayed.indices.contains(table.selectedRow) ? displayed[table.selectedRow].id : nil
        displayed = history.matching(search.stringValue)
        if displayed.isEmpty { previews.removeAllObjects() }
        table.reloadData()
        if let selectedID, let index = displayed.firstIndex(where: { $0.id == selectedID }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else if !displayed.isEmpty {
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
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

        let mb = Double(history.totalBytes) / 1_048_576.0
        let count = history.entries.count
        summaryLabel.stringValue = String(format: "%d %@ · %.1f MB in memory", count, count == 1 ? "item" : "items", mb)

        if let issue = history.lastIssue {
            statusLabel.stringValue = issue
        } else if history.paused {
            statusLabel.stringValue = "Capture is paused."
        } else if displayed.isEmpty {
            statusLabel.stringValue = search.stringValue.isEmpty ? "No copies captured yet." : "No matching copies."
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
        copyButton.isEnabled = displayed.indices.contains(table.selectedRow)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { displayed.count }

    func tableViewSelectionDidChange(_ notification: Notification) { updateControls() }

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

    func controlTextDidChange(_ notification: Notification) { reload() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            if !displayed.isEmpty {
                let next = min(displayed.count - 1, max(0, table.selectedRow + 1))
                table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
                table.scrollRowToVisible(next)
                view.window?.makeFirstResponder(table)
            }
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            copySelected()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            dismiss()
            return true
        }
        return false
    }

    @objc private func copySelected() {
        guard displayed.indices.contains(table.selectedRow) else { return }
        let entry = displayed[table.selectedRow]
        do {
            try history.restore(id: entry.id)
            dismiss()
        } catch {
            statusLabel.stringValue = error.localizedDescription
            statusLabel.isHidden = false
            reload()
        }
    }

    @objc private func togglePaused() {
        history.setPaused(pausedButton.state == .on)
    }

    @objc private func requestAccess() {
        history.requestClipboardAccess()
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
