import AppKit
import ApplicationServices
import Darwin
import Foundation

private final class MockFinder: FinderOperating {
    let permissionsGranted = true
    let focus = FinderFocus(pid: getpid(), element: AXUIElementCreateApplication(getpid()), window: nil, document: nil)
    var queries: [(Result<[URL], Error>) -> Void] = []
    var desktopRequests: [Bool] = []
    var focusMatches = true
    var opened: [URL] = []
    var moveCalls = 0
    var moveResult: FinderMoveResult = .submitted
    var moveAvailable = true
    var insertion: URL

    init(insertion: URL) { self.insertion = insertion }

    func selection(desktop: Bool, completion: @escaping (Result<[URL], Error>) -> Void) {
        desktopRequests.append(desktop)
        queries.append(completion)
    }

    func context(_ completion: @escaping (Result<FinderContext, Error>) -> Void) {
        completion(.success(FinderContext(insertion: insertion)))
    }

    func open(_ destination: URL) -> Bool { opened.append(destination); return true }
    func captureFocus() -> FinderFocus? { focusMatches ? focus : nil }
    func matches(_ focus: FinderFocus) -> Bool { focusMatches }

    func prepareMove(focus: FinderFocus, completion: @escaping (PreparedFinderMove?) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { completion(nil); return }
            guard self.moveAvailable else { completion(nil); return }
            completion { authorize in
                guard authorize() else { return .stale }
                self.moveCalls += 1
                return self.moveResult
            }
        }
    }
}

enum FinderTests {
    private static func node(_ role: String, _ id: String = "", _ subrole: String = "") -> FocusNode {
        FocusNode(role: role, subrole: subrole, identifier: id)
    }

    private static func rejects(_ body: () throws -> Void) -> Bool {
        do { try body(); return false } catch { return true }
    }

    static func run(root: URL) throws {
        try runStateAndPolicyTests(root: root)
        try runAdapterValidationTests(root: root)
        try runClipboardOwnershipTests(root: root)
        try runCoordinatorRaceTests(root: root)
        runMenuPortTests()
    }

    private static func runStateAndPolicyTests(root: URL) throws {
        check("CutState: rapid Paste waits, confirms once, consumes once") {
            let state = CutState()
            let id = state.beginCut(generation: 10, now: 0)
            return state.paste(generation: 10, now: 0.001) == .wait(id) &&
                state.confirmPublication(id: id, generation: 11, fileCount: 2, now: 0.1) &&
                state.paste(generation: 11, now: 0.2) == .move(id) &&
                state.consume(id: id, generation: 11, now: 0.2) &&
                state.paste(generation: 11, now: 0.3) == .ordinary
        }

        check("CutState: old completion cannot overwrite a newer Cut") {
            let state = CutState()
            let old = state.beginCut(generation: 1, now: 0)
            let latest = state.beginCut(generation: 2, now: 0.2)
            return !state.confirmPublication(id: old, generation: 2, fileCount: 1, now: 0.3) &&
                state.confirmPublication(id: latest, generation: 3, fileCount: 1, now: 0.4) &&
                !state.consume(id: old, generation: 3, now: 0.5) &&
                state.paste(generation: 3, now: 0.5) == .move(latest)
        }

        check("CutState: unexpected clipboard jump, empty selection, timeout & cancellation fail closed") {
            let state = CutState()
            let id1 = state.beginCut(generation: 10, now: 0)
            guard !state.confirmPublication(id: id1, generation: 12, fileCount: 1, now: 0.1), !state.active else { return false }
            let id2 = state.beginCut(generation: 1, now: 0)
            guard !state.confirmPublication(id: id2, generation: 2, fileCount: 0, now: 0.1), !state.active else { return false }
            let id3 = state.beginCut(generation: 1, now: 0)
            guard !state.confirmPublication(id: id3, generation: 2, fileCount: 1, now: 2.0) else { return false }
            let id4 = state.beginCut(generation: 2, now: 3)
            state.cancel()
            return !state.confirmPublication(id: id4, generation: 3, fileCount: 1, now: 3.1) && !state.active
        }

        check("FinderFocusPolicy: rejects text fields, sidebars, sheets & non-Finder windows; accepts content views & Desktop") {
            let rejectsText = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].allSatisfy {
                !FinderFocusPolicy.permits([node($0), node("AXOutline", "ListView")], windowIdentifier: "FinderWindow", windowSubrole: "AXStandardWindow")
            }
            let rejectsNonBrowser =
                !FinderFocusPolicy.permits([node("AXOutline", "", "AXSourceList")], windowIdentifier: "FinderWindow", windowSubrole: nil) &&
                !FinderFocusPolicy.permits([node("AXOutline", "ListView"), node("AXSheet")], windowIdentifier: "FinderWindow", windowSubrole: nil) &&
                !FinderFocusPolicy.permits([node("AXOutline", "ListView")], windowIdentifier: "InfoWindow", windowSubrole: "AXStandardWindow") &&
                !FinderFocusPolicy.permits([node("AXOutline", "ListView")], boundaries: [node("AXWindow"), node("AXScrollArea")]) &&
                !FinderFocusPolicy.permits([node("AXTextField")], boundaries: [node("AXScrollArea")])
            let acceptsViews = ["ListView", "ColumnView", "IconView", "GalleryView"].allSatisfy {
                FinderFocusPolicy.permits([node("AXOutline", $0)], windowIdentifier: "FinderWindow", windowSubrole: "AXStandardWindow")
            } && FinderFocusPolicy.permits([node("AXGroup")], boundaries: [node("AXScrollArea")])
            return rejectsText && rejectsNonBrowser && acceptsViews
        }

        check("ShortcutPolicy: passes through Ctrl+Cmd+V (History hotkey) and other modifier combos") {
            let excluded: [CGEventFlags] = [[], [.maskCommand, .maskShift], [.maskCommand, .maskControl],
                                            [.maskCommand, .maskAlternate], [.maskCommand, .maskSecondaryFn]]
            return excluded.allSatisfy {
                !ShortcutPolicy.candidate(code: 7, flags: $0) &&
                !ShortcutPolicy.candidate(code: 9, flags: $0) &&
                !ShortcutPolicy.copies(code: 8, flags: $0)
            } && ShortcutPolicy.copies(code: 8, flags: .maskCommand) &&
                ShortcutPolicy.candidate(code: 7, flags: [.maskCommand, .maskAlphaShift]) &&
                ShortcutPolicy.candidate(code: 9, flags: .maskCommand)
        }

        check("FinderMoveTitle: matches Move Item(s) Here captions and rejects unrelated titles") {
            let matches = ["Move Item Here", "Move Items Here", "Move 3 Items Here", "Move 1,234 Items Here"].allSatisfy { title in
                FinderMoveTitle.english.contains { $0.matches(title) }
            }
            let rejects = ["Paste", "Paste Item", "Move to Trash", "Move Here"].allSatisfy { title in
                !FinderMoveTitle.english.contains { $0.matches(title) }
            }
            return matches && rejects
        }

        check("MenuCommand / MenuStatus / MenuRequestGate: rejects stale, malformed & replayed requests") {
            let now = Date()
            let valid = MenuCommand(action: .cut, urls: [URL(fileURLWithPath: "/tmp/a")])
            let multiPaste = MenuCommand(action: .paste, urls: [URL(fileURLWithPath: "/tmp/a"), URL(fileURLWithPath: "/tmp/b")])
            var gate = MenuRequestGate()
            let status = MenuStatus(version: 2, phase: "ready", generation: 8, validUntil: now.addingTimeInterval(5))
            return valid.validate(now: now) && !multiPaste.validate(now: now) &&
                gate.accept(valid, now: now) && !gate.accept(valid, now: now) &&
                status.canPaste(generation: 8, now: now) && !status.canPaste(generation: 9, now: now) &&
                !status.canPaste(generation: 8, now: now.addingTimeInterval(6))
        }

        let dir = root.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("MixedCase.txt")
        try Data("fixture".utf8).write(to: file)
        let hardLink = dir.appendingPathComponent("OtherName.txt")
        try FileManager.default.linkItem(at: file, to: hardLink)
        let folder = dir.appendingPathComponent("Folder – café", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let symlink = dir.appendingPathComponent("Link to folder")
        try FileManager.default.createSymbolicLink(atPath: symlink.path, withDestinationPath: "Folder – café")

        check("FileKey & FinderClipboard: distinguishes hard-link names and preserves symlink leaves") {
            let board = makeBoard("state")
            defer { board.releaseGlobally() }
            guard !FileKey.sameItems([file], [hardLink]),
                  !FileKey.sameItems([file, file], [file, hardLink]),
                  FinderClipboard.copy([folder, symlink], to: board),
                  let copied = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else {
                return false
            }
            return FileKey.sameItems([folder, symlink], copied) &&
                (try? FileManager.default.destinationOfSymbolicLink(atPath: symlink.path)) == "Folder – café"
        }
    }

    private static func runAdapterValidationTests(root: URL) throws {
        typealias V = FinderScripting.Validation
        let dir = root.appendingPathComponent("adapter", isDirectory: true)
        let desktop = dir.appendingPathComponent("desktop", isDirectory: true)
        let other = dir.appendingPathComponent("other", isDirectory: true)
        let nested = desktop.appendingPathComponent("nested", isDirectory: true)
        let sibling = dir.appendingPathComponent("desktop-sibling", isDirectory: true)
        for d in [desktop, other, nested, sibling] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let regular = desktop.appendingPathComponent("regular.txt")
        try Data("x".utf8).write(to: regular)
        let sym = desktop.appendingPathComponent("literal-symlink")
        try FileManager.default.createSymbolicLink(at: sym, withDestinationURL: other)
        let escapedParent = desktop.appendingPathComponent("escaped", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: escapedParent, withDestinationURL: other)

        try check("FinderScripting.Validation: preserves Unicode/quotes/percent names and symlink leaves") {
            let names = ["中文 📁 'quoted'.txt", "cafe\u{301}.txt", "literal%00%2F.txt"]
            for name in names {
                let url = desktop.appendingPathComponent(name)
                let parsed = try V.fileURL(url.absoluteString)
                guard parsed.absoluteString == url.absoluteString, parsed.lastPathComponent == name else { return false }
            }
            let parsedSym = try V.fileURL(sym.absoluteString)
            return parsedSym.absoluteString == sym.absoluteString && parsedSym.path != other.path
        }

        check("FinderScripting.Validation: rejects malformed, remote, traversal, NUL & oversized URLs") {
            let bad = ["", "/tmp/plain", "https://example.invalid/a", "file://server/tmp/a",
                       "file:///tmp/a?q=1", "file:///tmp/a%2Fb", "file:///tmp/../a",
                       "file:///tmp/a\0b", "file:///tmp/a%00b",
                       "file:///" + String(repeating: "a", count: Int(PATH_MAX))]
            return bad.allSatisfy { s in rejects { _ = try V.fileURL(s) } }
        }

        try check("FinderScripting.Validation: Desktop selection rejects background, nested & escaping-symlink paths") {
            try V.desktopSelection([try V.fileURL(regular.absoluteString), try V.fileURL(sym.absoluteString)],
                                   desktop: desktop, insertion: desktop)
            return rejects { try V.desktopSelection([try V.fileURL(other.appendingPathComponent("bg.txt").absoluteString)], desktop: desktop, insertion: desktop) } &&
                rejects { try V.desktopSelection([try V.fileURL(regular.absoluteString)], desktop: desktop, insertion: other) } &&
                rejects { try V.desktopSelection([try V.fileURL(nested.appendingPathComponent("c").absoluteString)], desktop: desktop, insertion: desktop) } &&
                rejects { try V.desktopSelection([try V.fileURL(sibling.appendingPathComponent("c").absoluteString)], desktop: desktop, insertion: desktop) } &&
                rejects { try V.desktopSelection([try V.fileURL(escapedParent.appendingPathComponent("c").absoluteString)], desktop: desktop, insertion: desktop) }
        }
    }

    private static func runClipboardOwnershipTests(root: URL) throws {
        let dir = root.appendingPathComponent("clipboard", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let selected = dir.appendingPathComponent("Selected – café.txt")
        let foreign = dir.appendingPathComponent("Foreign.txt")
        try Data("selected\n".utf8).write(to: selected)
        try Data("foreign\n".utf8).write(to: foreign)

        check("ClipboardCoordinator: publishes relative-base URL absolutely and tracks fileCut origin") {
            let board = makeBoard("cb1"); defer { board.releaseGlobally() }
            let owner = ClipboardCoordinator(board: board)
            let id = owner.beginCut()
            var result: Bool?
            owner.publish([URL(fileURLWithPath: selected.lastPathComponent, relativeTo: dir)], id: id) { result = $0 }
            return waitUntil { result != nil } && result == true && owner.paste() == .move(id) &&
                owner.snapshot == ClipboardSnapshot(generation: board.changeCount, origin: .fileCut(id))
        }

        check("ClipboardCoordinator: external clipboard write mid-Cut is never overwritten") {
            let board = makeBoard("cb2"); defer { board.releaseGlobally() }
            let owner = ClipboardCoordinator(board: board)
            let id = owner.beginCut()
            board.clearContents(); _ = board.setString("external text", forType: .string)
            let gen = board.changeCount
            var result: Bool?
            owner.publish([selected], id: id) { result = $0 }
            return waitUntil { result != nil } && result == false && board.changeCount == gen &&
                board.string(forType: .string) == "external text" && !owner.active
        }

        check("ClipboardCoordinator: stale acquisition cannot replace newer Cut; focus rejection precedes write") {
            let board = makeBoard("cb3"); defer { board.releaseGlobally() }
            let owner = ClipboardCoordinator(board: board)
            let old = owner.beginCut()
            var oldRes: Bool?, newRes: Bool?
            owner.publish([foreign], id: old) { oldRes = $0 }
            let latest = owner.beginCut()
            owner.publish([selected], id: latest) { newRes = $0 }
            guard waitUntil({ oldRes != nil && newRes != nil }), oldRes == false, newRes == true,
                  owner.paste() == .move(latest) else { return false }

            let denied = owner.beginCut(), gen = board.changeCount
            var deniedRes: Bool?
            owner.publish([foreign], id: denied, authorize: { false }) { deniedRes = $0 }
            return waitUntil { deniedRes != nil } && deniedRes == false && board.changeCount == gen && !owner.active
        }

        check("ClipboardCoordinator: external write during readback invalidates publication") {
            let board = makeBoard("cb4"); defer { board.releaseGlobally() }
            let owner = ClipboardCoordinator(board: board)
            let id = owner.beginCut()
            var intercepted = false, result: Bool?
            owner.changed = {
                if !intercepted && owner.snapshot.origin == .fileCut(id) {
                    intercepted = true
                    board.clearContents(); _ = board.writeObjects([foreign as NSURL])
                }
            }
            owner.publish([selected], id: id) { result = $0 }
            let done = waitUntil { result != nil }
            owner.changed = nil
            return done && intercepted && result == false && owner.paste() == .ordinary && owner.snapshot.origin == .external
        }
    }

    private static func runCoordinatorRaceTests(root: URL) throws {
        let dir = root.appendingPathComponent("coord", isDirectory: true)
        let dest = dir.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let selected = dir.appendingPathComponent("Selected.txt")
        let changed = dir.appendingPathComponent("Changed.txt")
        try Data("selected\n".utf8).write(to: selected)
        try Data("changed\n".utf8).write(to: changed)

        check("NativeCoordinator: rapid keyboard Paste waits for Cut and dispatches Move once") {
            let board = makeBoard("co1"); defer { board.releaseGlobally() }
            let finder = MockFinder(insertion: dest)
            let owner = NativeCoordinator(clipboard: ClipboardCoordinator(board: board), finder: finder, feedback: {})
            owner.userInput(); _ = owner.beginKeyboardCut(focus: finder.focus)
            owner.userInput(); guard owner.keyboardPaste(focus: finder.focus) else { return false }
            finder.queries[0](.success([selected]))
            return waitUntil { finder.moveCalls == 1 } && finder.desktopRequests == [true] && !owner.activeCut && owner.lastIssue == nil
        }

        check("NativeCoordinator: selection-changing input before Paste prevents cutting later selection") {
            let board = makeBoard("co2"); defer { board.releaseGlobally() }
            board.clearContents(); _ = board.setString("keep me", forType: .string)
            let gen = board.changeCount
            let finder = MockFinder(insertion: dest)
            let owner = NativeCoordinator(clipboard: ClipboardCoordinator(board: board), finder: finder, feedback: {})
            owner.userInput(); _ = owner.beginKeyboardCut(focus: finder.focus)
            owner.userInput() // intervening input changes selection
            owner.userInput(); _ = owner.keyboardPaste(focus: finder.focus)
            finder.queries[0](.success([changed]))
            return waitUntil { owner.lastIssue != nil } && board.changeCount == gen &&
                board.string(forType: .string) == "keep me" && finder.moveCalls == 0 && !owner.activeCut
        }

        try check("NativeCoordinator: replaced file at original path (different inode) is rejected before move") {
            let replaceable = dir.appendingPathComponent("Replaceable.txt")
            let backup = dir.appendingPathComponent("OriginalBackup.txt")
            try Data("same-bytes".utf8).write(to: replaceable)
            let board = makeBoard("co3"); defer { board.releaseGlobally() }
            let clipboard = ClipboardCoordinator(board: board)
            let finder = MockFinder(insertion: dest)
            let owner = NativeCoordinator(clipboard: clipboard, finder: finder, feedback: {})
            owner.handle(MenuCommand(action: .cut, urls: [replaceable]))
            guard waitUntil({ !clipboard.preparing }), owner.activeCut else { return false }
            try FileManager.default.moveItem(at: replaceable, to: backup)
            try Data("same-bytes".utf8).write(to: replaceable) // same bytes, new inode!
            owner.userInput(); _ = owner.keyboardPaste(focus: finder.focus)
            return waitUntil { owner.lastIssue != nil } && finder.moveCalls == 0 && !owner.activeCut &&
                FileManager.default.fileExists(atPath: backup.path)
        }

        try check("NativeCoordinator: renamed source fails closed and preserves renamed file") {
            let original = dir.appendingPathComponent("RenameMe.txt")
            let renamed = dir.appendingPathComponent("Renamed.txt")
            try Data("payload".utf8).write(to: original)
            let board = makeBoard("co4"); defer { board.releaseGlobally() }
            let clipboard = ClipboardCoordinator(board: board)
            let finder = MockFinder(insertion: dest)
            let owner = NativeCoordinator(clipboard: clipboard, finder: finder, feedback: {})
            owner.handle(MenuCommand(action: .cut, urls: [original]))
            guard waitUntil({ !clipboard.preparing }), owner.activeCut else { return false }
            try FileManager.default.moveItem(at: original, to: renamed)
            owner.userInput(); _ = owner.keyboardPaste(focus: finder.focus)
            return waitUntil { owner.lastIssue != nil } && finder.moveCalls == 0 && !owner.activeCut &&
                FileManager.default.fileExists(atPath: renamed.path)
        }

        check("NativeCoordinator: unavailable Move keeps Cut ready; uncertain Move consumes Cut with warning") {
            let board = makeBoard("co5"); defer { board.releaseGlobally() }
            let clipboard = ClipboardCoordinator(board: board)
            let finder = MockFinder(insertion: dest)
            let owner = NativeCoordinator(clipboard: clipboard, finder: finder, feedback: {})
            owner.handle(MenuCommand(action: .cut, urls: [selected]))
            guard waitUntil({ !clipboard.preparing }), owner.activeCut else { return false }

            finder.moveResult = .unavailable
            owner.userInput(); _ = owner.keyboardPaste(focus: finder.focus)
            guard waitUntil({ owner.lastIssue != nil }), owner.activeCut else { return false }

            finder.moveResult = .uncertain
            owner.userInput(); _ = owner.keyboardPaste(focus: finder.focus)
            return waitUntil { !owner.activeCut } && (owner.lastIssue?.contains("Check the destination") == true)
        }
    }

    private static func runMenuPortTests() {
        check("FinderMenuBridge: CFMessagePort status & submit round-trip") {
            let portName = "local.TinyCutPaste.menu.test.\(getpid()).\(UUID().uuidString.prefix(8))" as CFString
            var received: MenuCommand?
            let expectedStatus = MenuStatus(version: 2, phase: "ready", generation: 42, validUntil: Date().addingTimeInterval(5))
            var ctx = CFMessagePortContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
            // Verify encode/decode wire contract via a real local CFMessagePort pair.
            final class Box {
                let status: MenuStatus
                var received: MenuCommand?
                init(_ status: MenuStatus) { self.status = status }
            }
            let box = Box(expectedStatus)
            ctx.info = Unmanaged.passUnretained(box).toOpaque()
            let cb: CFMessagePortCallBack = { _, msgID, data, info in
                guard let info else { return nil }
                let b = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
                if msgID == FinderMenuPort.statusMessage, let out = try? JSONEncoder().encode(b.status) {
                    return Unmanaged.passRetained(out as CFData)
                }
                if msgID == FinderMenuPort.submitMessage, let raw = data as Data?,
                   let cmd = try? JSONDecoder().decode(MenuCommand.self, from: raw), cmd.validate() {
                    b.received = cmd
                    return Unmanaged.passRetained(Data([1]) as CFData)
                }
                return nil
            }
            guard let local = CFMessagePortCreateLocal(nil, portName, cb, &ctx, nil),
                  let src = CFMessagePortCreateRunLoopSource(nil, local, 0) else { return false }
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            defer {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
                CFMessagePortInvalidate(local)
            }
            var decodedStatus: MenuStatus?
            var ackOK = false
            let cmd = MenuCommand(action: .cut, urls: [URL(fileURLWithPath: "/tmp/fixture.txt")])
            DispatchQueue.global().async {
                guard let remote = CFMessagePortCreateRemote(nil, portName) else { return }
                var reply1: Unmanaged<CFData>?
                if CFMessagePortSendRequest(remote, FinderMenuPort.statusMessage, nil, 1, 1, CFRunLoopMode.defaultMode.rawValue, &reply1) == kCFMessagePortSuccess,
                   let data = reply1?.takeRetainedValue() as Data? {
                    decodedStatus = try? JSONDecoder().decode(MenuStatus.self, from: data)
                }
                if let payload = try? JSONEncoder().encode(cmd) {
                    var reply2: Unmanaged<CFData>?
                    if CFMessagePortSendRequest(remote, FinderMenuPort.submitMessage, payload as CFData, 1, 1, CFRunLoopMode.defaultMode.rawValue, &reply2) == kCFMessagePortSuccess,
                       let data = reply2?.takeRetainedValue() as Data?, data == Data([1]) {
                        ackOK = true
                    }
                }
            }
            let finished = waitUntil { decodedStatus != nil && ackOK && box.received != nil }
            received = box.received
            return finished && decodedStatus?.generation == 42 && received?.id == cmd.id && received?.paths == ["/tmp/fixture.txt"]
        }
    }
}
