import AppKit
import FinderSync

@objc(TinyCutPasteFinder)
final class FinderExtension: FIFinderSync {
    override init() {
        super.init()
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
    }

    override func menu(for kind: FIMenuKind) -> NSMenu? {
        guard kind == .contextualMenuForItems || kind == .contextualMenuForContainer else { return nil }
        let menu = NSMenu(); menu.autoenablesItems = false
        let controller = FIFinderSyncController.default()
        let selection = controller.selectedItemURLs() ?? []
        if kind == .contextualMenuForItems {
            let item = NSMenuItem(title: "Cut", action: #selector(cut(_:)), keyEquivalent: "")
            item.target = self; item.isEnabled = !selection.isEmpty
            item.image = NSImage(systemSymbolName: "scissors", accessibilityDescription: nil)
            menu.addItem(item)
        }
        let action = kind == .contextualMenuForItems ? #selector(pasteIntoSelection(_:)) : #selector(pasteIntoContainer(_:))
        let item = NSMenuItem(title: "Paste", action: action, keyEquivalent: "")
        item.target = self
        let folder = kind == .contextualMenuForItems ? (selection.count == 1 && isFolder(selection[0])) : controller.targetedURL() != nil
        item.isEnabled = folder && FinderMenuClient.hasCut()
        item.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        menu.addItem(item)
        return menu
    }

    private func isFolder(_ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]), let directory = values.isDirectory {
            return directory && values.isPackage != true
        }
        return url.hasDirectoryPath && !["app", "bundle", "framework"].contains(url.pathExtension.lowercased())
    }

    @objc private func cut(_ sender: NSMenuItem) {
        guard let urls = FIFinderSyncController.default().selectedItemURLs(), !urls.isEmpty else { return }
        FinderMenuClient.send(.init(action: .cut, urls: urls))
    }

    @objc private func pasteIntoSelection(_ sender: NSMenuItem) {
        guard let urls = FIFinderSyncController.default().selectedItemURLs(), urls.count == 1, isFolder(urls[0]) else { return }
        FinderMenuClient.send(.init(action: .paste, urls: urls))
    }

    @objc private func pasteIntoContainer(_ sender: NSMenuItem) {
        guard let url = FIFinderSyncController.default().targetedURL() else { return }
        FinderMenuClient.send(.init(action: .paste, urls: [url]))
    }
}
