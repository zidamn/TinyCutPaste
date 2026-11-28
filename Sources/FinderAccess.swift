import AppKit
import ApplicationServices
import Darwin

enum FinderPermissions {
    static var granted: Bool { AXIsProcessTrusted() }

    static func request() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
}

struct FocusNode {
    let role: String
    let subrole: String
    let identifier: String
}

enum FinderFocusPolicy {
    static func permits(_ nodes: [FocusNode], boundaries: [FocusNode]) -> Bool {
        if let window = boundaries.first(where: { $0.role == "AXWindow" }) {
            return permits(nodes, windowIdentifier: window.identifier, windowSubrole: window.subrole)
        }
        // Finder exposes Desktop as a top-level scroll area. Its window
        // attribute can reference that content element rather than AXWindow.
        return permits(nodes + boundaries, windowIdentifier: nil, windowSubrole: nil)
    }

    static func permits(_ nodes: [FocusNode], windowIdentifier: String?, windowSubrole: String?) -> Bool {
        guard let focused = nodes.first,
              !["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(focused.role),
              !nodes.contains(where: { ["AXSheet", "AXDialog"].contains($0.role) ||
                  $0.subrole == "AXSourceList" || $0.identifier.lowercased().contains("sidebar") }),
              !["AXDialog", "AXSystemDialog", "AXFloatingWindow"].contains(windowSubrole ?? "") else { return false }
        if windowIdentifier == nil {
            // Finder's Desktop has no owning AXWindow. Other file browsers must
            // prove that they belong to a FinderWindow's content area.
            return nodes.contains { ["AXLayoutArea", "AXScrollArea"].contains($0.role) }
        }
        guard windowIdentifier == "FinderWindow" else { return false }
        return nodes.contains { ["ListView", "ColumnView", "IconView", "GalleryView"].contains($0.identifier) ||
            $0.subrole == "AXContentList" || $0.role == "AXLayoutArea" }
    }
}

struct FinderFocus {
    let pid: pid_t
    let element: AXUIElement
    let window: AXUIElement?
    let document: String?
    private static var lastDiagnostic: TimeInterval = -10

    private static func rejected(_ stage: String, nodes: [FocusNode] = [], boundaries: [FocusNode] = []) -> FinderFocus? {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastDiagnostic >= 10 else { return nil }
        lastDiagnostic = now
        let roles: Set<String> = ["AXWindow", "AXScrollArea", "AXLayoutArea", "AXGroup", "AXApplication",
            "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXOutline", "AXUnknown",
            "AXImage", "AXSheet", "AXDialog", "AXButton", "AXList", "AXRow", "AXCell"]
        func shape(_ values: [FocusNode]) -> String {
            values.map { (roles.contains($0.role) ? $0.role : "other") + ($0.identifier.isEmpty ? ":0" : ":1") }.joined(separator: ",")
        }
        // Fixed role names and identifier-presence bits only; never names,
        // paths, text, clipboard data, key codes or modifier values.
        NSLog("TinyCutPaste focus gate (%@): nodes=%@ boundaries=%@", stage, shape(nodes), shape(boundaries))
        return nil
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        // AX timeouts are per object; child and even equal references do not
        // inherit the timeout set on the application root.
        AXUIElementSetMessagingTimeout(element, 0.02)
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    fileprivate static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func snapshot(_ element: AXUIElement) -> (node: FocusNode, parent: AXUIElement?)? {
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute, kAXParentAttribute] as CFArray
        var output: CFArray?
        AXUIElementSetMessagingTimeout(element, 0.02)
        guard AXUIElementCopyMultipleAttributeValues(element, names, [], &output) == .success,
              let values = output as? [Any], values.count == 4,
              let role = values[0] as? String, !role.isEmpty else { return nil }
        let node = FocusNode(role: role, subrole: values[1] as? String ?? "",
                             identifier: values[2] as? String ?? "")
        return (node, Self.element(values[3] as CFTypeRef))
    }

    static func capture() -> FinderFocus? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.apple.finder" else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let focused = element(attribute(root, kAXFocusedUIElementAttribute)) else { return rejected("focused-element") }
        let boundaryElements = [element(attribute(focused, kAXWindowAttribute)),
                                element(attribute(focused, kAXTopLevelUIElementAttribute))].compactMap { $0 }
        var boundaries: [(element: AXUIElement, node: FocusNode)] = []
        for boundary in boundaryElements {
            if boundaries.contains(where: { CFEqual($0.element, boundary) }) { continue }
            guard let value = snapshot(boundary) else { return rejected("boundary", boundaries: boundaries.map(\.node)) }
            boundaries.append((boundary, value.node))
        }
        let window = boundaries.first(where: { $0.node.role == "AXWindow" })?.element
        var nodes: [FocusNode] = []
        var current: AXUIElement? = focused
        for _ in 0..<10 {
            guard let node = current else { break }
            guard let value = snapshot(node) else { return rejected("ancestor", nodes: nodes, boundaries: boundaries.map(\.node)) }
            nodes.append(value.node)
            if nodes.last?.role == "AXWindow" || nodes.last?.role == "AXApplication" { break }
            current = value.parent
        }
        guard FinderFocusPolicy.permits(nodes, boundaries: boundaries.map(\.node)) else {
            return rejected("policy", nodes: nodes, boundaries: boundaries.map(\.node))
        }
        return FinderFocus(pid: app.processIdentifier, element: focused, window: window,
                           document: window.flatMap { attribute($0, kAXDocumentAttribute) as? String })
    }

    func stillMatches() -> Bool {
        guard let current = Self.capture(), current.pid == pid, CFEqual(current.element, element),
              current.document == document else { return false }
        switch (window, current.window) {
        case (nil, nil): return true
        case let (old?, new?): return CFEqual(old, new)
        default: return false
        }
    }
}

struct FileKey: Hashable {
    let device: Int32
    let inode: UInt64
    let kind: UInt16
    init(_ url: URL) throws {
        guard url.isFileURL, !url.path.utf8.contains(0) else { throw ToolError.message("Choose a local file or folder.") }
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw ToolError.message("A selected item is no longer available. Try Cut again.") }
        device = value.st_dev; inode = value.st_ino; kind = value.st_mode & UInt16(S_IFMT)
    }

        struct Location: Hashable {
            let item: FileKey
            let parent: FileKey
            let name: String
            init(_ url: URL) throws {
                item = try FileKey(url)
                parent = try FileKey(url.deletingLastPathComponent().resolvingSymlinksInPath())
                let caseSensitive = try url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == true
                let value = url.lastPathComponent.precomposedStringWithCanonicalMapping
                name = caseSensitive ? value : value.lowercased()
            }
        }

    static func sameItems(_ first: [URL], _ second: [URL]) -> Bool {
        guard first.count == second.count, let a = try? first.map(Location.init), let b = try? second.map(Location.init) else { return false }
        return a.reduce(into: [:]) { $0[$1, default: 0] += 1 } == b.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }
}

struct FinderContext {
    let insertion: URL
}

enum FinderClipboard {
    struct Selection {
        let urls: [URL]
        let identities: [FileKey.Location]
        init(_ urls: [URL]) throws {
            guard (1...10_000).contains(urls.count), urls.allSatisfy({
                $0.isFileURL && !$0.path.utf8.contains(0) && $0.path.utf8.count < 32_768
            }) else { throw ToolError.message("Choose a valid file selection.") }
            // NSPasteboard's NSURL writer must receive self-contained URLs.
            // Resolving a URL base does not resolve the selected symlink leaf.
            self.urls = urls.map(\.absoluteURL)
            self.identities = try self.urls.map(FileKey.Location.init)
        }
        func matches(_ urls: [URL]) -> Bool {
            guard urls.count == self.urls.count else {
                return false
            }
            let actual: [FileKey.Location]
            do { actual = try urls.map(FileKey.Location.init) }
            catch {
                return false
            }
            return identities.reduce(into: [:]) { $0[$1, default: 0] += 1 } ==
                actual.reduce(into: [:]) { $0[$1, default: 0] += 1 }
        }
    }

    /// Only pasteboard calls run on the main thread. File identities are
    /// prepared and compared on the coordinator's bounded worker queue.
    static func publish(_ selection: Selection, to board: NSPasteboard) -> (generation: Int, urls: [URL])? {
        let previous = board.changeCount
        board.clearContents()
        guard board.changeCount == previous &+ 1, board.writeObjects(selection.urls as [NSURL]),
              board.changeCount == previous &+ 1,
              let copied = board.readObjects(forClasses: [NSURL.self],
                  options: [.urlReadingFileURLsOnly: true]) as? [URL] else { return nil }
        return (board.changeCount, copied)
    }

    /// A Finder menu already supplies the selected file URLs. Publish those
    /// directly instead of sending Copy while its context menu is tracking.
    static func copy(_ urls: [URL], to board: NSPasteboard = .general) -> Bool {
        guard let selection = try? Selection(urls), let result = publish(selection, to: board) else { return false }
        return selection.matches(result.urls)
    }
}

/// Native OS boundary. Coordinating asynchronous operations does not perform
/// file moves itself; this interface also permits deterministic race tests.
enum FinderMoveResult { case submitted, unavailable, stale, uncertain }

typealias PreparedFinderMove = (_ authorize: () -> Bool) -> FinderMoveResult

protocol FinderOperating {
    var permissionsGranted: Bool { get }
    func selection(desktop: Bool, completion: @escaping (Result<[URL], Error>) -> Void)
    func context(_ completion: @escaping (Result<FinderContext, Error>) -> Void)
    func open(_ destination: URL) -> Bool
    func captureFocus() -> FinderFocus?
    func matches(_ focus: FinderFocus) -> Bool
    func prepareMove(focus: FinderFocus, completion: @escaping (PreparedFinderMove?) -> Void)
}

final class FinderBridge: FinderOperating {
    private let scripting = FinderScripting()
    private let menuLookup = DispatchQueue(label: "local.TinyCutPaste.finder-menu", qos: .userInitiated)

    var permissionsGranted: Bool { FinderPermissions.granted }
    func open(_ destination: URL) -> Bool { NSWorkspace.shared.open(destination) }
    func captureFocus() -> FinderFocus? { FinderFocus.capture() }
    func matches(_ focus: FinderFocus) -> Bool { focus.stillMatches() }
    func prepareMove(focus: FinderFocus, completion: @escaping (PreparedFinderMove?) -> Void) {
        menuLookup.async {
            let command = FinderMoveCommand.find(pid: focus.pid)
            DispatchQueue.main.async {
                completion(command.map { item in { authorize in item.press(authorize: authorize) } })
            }
        }
    }

    func context(_ completion: @escaping (Result<FinderContext, Error>) -> Void) {
        scripting.insertion { result in completion(result.map { FinderContext(insertion: $0) }) }
    }

    func selection(desktop: Bool, completion: @escaping (Result<[URL], Error>) -> Void) {
        scripting.selection(desktop: desktop, completion: completion)
    }

}

private struct FinderMoveCommand {
    private let item: AXUIElement

    static func find(pid: pid_t) -> Self? {
        guard FinderPermissions.granted,
              NSRunningApplication(processIdentifier: pid)?.bundleURL?.path == FinderScripting.bundleURL.path else { return nil }
        let finder = AXUIElementCreateApplication(pid)
        guard let bar = FinderFocus.element(FinderFocus.attribute(finder, kAXMenuBarAttribute)) else { return nil }
        let deadline = DispatchTime.now() + .milliseconds(450)
        let menus = children(bar)
        let edit = menus.filter { FinderFocus.attribute($0, kAXTitleAttribute) as? String == "Edit" }
        let headers = edit.isEmpty ? menus : edit
        var entries: [(element: AXUIElement, title: String)] = []
        var shortcutMatches: [AXUIElement] = []
        for header in headers {
            for entry in children(header).flatMap(children) {
                guard DispatchTime.now() < deadline else { return nil }
                // Prefer Finder's native ⌥⌘V shortcut attributes (language-independent,
                // avoids loading Finder.app localization tables).
                if let cmdChar = FinderFocus.attribute(entry, kAXMenuItemCmdCharAttribute) as? String,
                   cmdChar.caseInsensitiveCompare("V") == .orderedSame,
                   let modifiers = FinderFocus.attribute(entry, kAXMenuItemCmdModifiersAttribute) as? NSNumber,
                   modifiers.intValue == 2 {
                    shortcutMatches.append(entry)
                }
                if let title = FinderFocus.attribute(entry, kAXTitleAttribute) as? String { entries.append((entry, title)) }
            }
        }
        func matching(_ labels: [FinderMoveTitle]) -> [(element: AXUIElement, title: String)] {
            entries.filter { entry in labels.contains { $0.matches(entry.title) } }
        }
        let match: AXUIElement
        if shortcutMatches.count == 1 {
            match = shortcutMatches[0]
        } else {
            let english = matching(FinderMoveTitle.english)
            let matches = english.isEmpty ? matching(FinderMoveTitle.localized) : english
            guard matches.count == 1, let fallback = matches.first?.element else { return nil }
            match = fallback
        }
        guard FinderFocus.attribute(match, kAXRoleAttribute) as? String == kAXMenuItemRole else { return nil }
        var actions: CFArray?
        AXUIElementSetMessagingTimeout(match, 0.02)
        guard AXUIElementCopyActionNames(match, &actions) == .success,
              (actions as? [String])?.contains(kAXPressAction) == true else { return nil }
        return Self(item: match)
    }

    private static func children(_ item: AXUIElement) -> [AXUIElement] {
        FinderFocus.attribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    func press(authorize: () -> Bool) -> FinderMoveResult {
        guard FinderPermissions.granted, FinderFocus.attribute(item, kAXEnabledAttribute) as? Bool == true else {
            return .unavailable
        }
        guard authorize() else { return .stale }
        AXUIElementSetMessagingTimeout(item, 0.5)
        switch AXUIElementPerformAction(item, kAXPressAction as CFString) {
        case .success: return .submitted
        case .actionUnsupported, .invalidUIElement, .apiDisabled: return .unavailable
        default:
            // Finder can enter a modal conflict dialog while AX is awaiting a reply.
            return .uncertain
        }
    }
}

struct FinderMoveTitle {
    private static let numberFields = ["^0", "%d", "%ld", "%lu", "%1$d", "%1$ld", "%1$lu"]
    private static let captions = ["Move Item Here", "Move Items Here"] + numberFields.map { "Move \($0) Items Here" }
    static let english = captions.compactMap(Self.init)
    private let pattern: NSRegularExpression

    init?(_ caption: String) {
        let escape = NSRegularExpression.escapedPattern(for:)
        let expression: String
        if let field = Self.numberFields.first(where: caption.contains) {
            let pieces = caption.components(separatedBy: field)
            guard pieces.count == 2 else { return nil }
            expression = pieces.map(escape).joined(separator: #"\p{Nd}+(?:[\p{Zs}.,'’٬]\p{Nd}+)*"#)
        } else {
            expression = escape(caption)
        }
        guard let pattern = try? NSRegularExpression(pattern: "\\A" + expression + "\\z") else { return nil }
        self.pattern = pattern
    }

    func matches(_ title: String) -> Bool {
        pattern.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil
    }

    // Match the installed Finder's translations of the exact move captions.
    // Derive the keys from English so opaque system localization keys can change.
    static let localized: [Self] = {
        guard let finder = Bundle(url: FinderScripting.bundleURL) else { return english }
        func strings(_ table: String, _ language: String) -> [String: String] {
            guard let url = finder.url(forResource: table, withExtension: "strings", subdirectory: nil, localization: language),
                  let data = try? Data(contentsOf: url),
                  let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String]
            else { return [:] }
            return values
        }
        var values = Set(captions)
        for table in ["Localizable", "LocalizableMerged"] {
            let keys = strings(table, "en").filter { captions.contains($0.value) }.keys
            guard !keys.isEmpty else { continue }
            for language in finder.localizations where language != "en" {
                autoreleasepool {
                    let dictionary = strings(table, language)
                    for key in keys {
                        if let caption = dictionary[key], !caption.isEmpty { values.insert(caption) }
                    }
                }
            }
        }
        return values.compactMap(Self.init)
    }()
}
