import AppKit
import ApplicationServices

/// Coordinates Finder actions around the sole clipboard owner. Query results
/// carry an operation identity; none can infer ownership from a later Copy.
final class NativeCoordinator {
    let clipboard: ClipboardCoordinator
    private let finder: FinderOperating
    private let feedback: () -> Void
    private enum PendingPaste {
        case keyboard(id: UUID, focus: FinderFocus, input: UInt64)
        case menu(command: MenuCommand, input: UInt64)
    }
    private var deferredPaste: PendingPaste?
    private var requestID: UUID?
    private var pendingMove: UUID?
    private var requests = MenuRequestGate()
    private(set) var inputRevision: UInt64 = 0
    private(set) var lastIssue: String?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(clipboard: ClipboardCoordinator = ClipboardCoordinator(), finder: FinderOperating = FinderBridge(),
         feedback: @escaping () -> Void = { NSSound.beep() }) {
        self.clipboard = clipboard; self.finder = finder; self.feedback = feedback
    }
    var activeCut: Bool { clipboard.active }
    func userInput() { inputRevision &+= 1 }

    func cancel() {
        requestID = nil
        pendingMove = nil
        deferredPaste = nil
        clipboard.cancel()
    }

    func beginKeyboardCut(focus: FinderFocus) -> Bool {
        let id = beginCut()
        let input = inputRevision
        finder.selection(desktop: focus.window == nil) { [weak self] result in
            guard let self, self.requestID == id, self.clipboard.isPreparing(id) else { return }
            switch result {
            case let .failure(error): self.fail(id, error.localizedDescription)
            case let .success(urls):
                self.publish(urls, id: id, authorize: { [weak self] in
                    guard let self, self.finder.matches(focus) else { return false }
                    if self.inputRevision == input { return true }
                    guard case let .keyboard(pendingID, pendingFocus, pendingInput)? = self.deferredPaste,
                          pendingID == id, pendingInput == input &+ 1,
                          pendingInput == self.inputRevision else { return false }
                    return self.finder.matches(pendingFocus)
                })
            }
        }
        return true
    }

    private func beginCut() -> UUID {
        pendingMove = nil
        deferredPaste = nil; lastIssue = nil
        let id = clipboard.beginCut(); requestID = id
        return id
    }

    private func publish(_ urls: [URL], id: UUID, authorize: @escaping () -> Bool = { true }) {
        clipboard.publish(urls, id: id, authorize: authorize) { [weak self] success in
            guard let self, self.requestID == id else { return }
            guard success else {
                self.fail(id, "Cut was cancelled because the selection, focus or clipboard changed. Select the files and Cut again.")
                return
            }
            let pending = self.deferredPaste
            self.deferredPaste = nil
            switch pending {
            case let .keyboard(pendingID, focus, input):
                guard pendingID == id, input == self.inputRevision, self.finder.matches(focus) else {
                    self.issue("Finder focus changed. Press Paste again in the destination."); return
                }
                self.move(id, focus: focus)
            case let .menu(command, input):
                guard input == self.inputRevision else {
                    self.issue("Finder focus changed. Press Paste again in the destination."); return
                }
                self.menuPaste(command)
            case nil: break
            }
        }
    }

    func keyboardPaste(focus: FinderFocus) -> Bool {
        switch clipboard.paste() {
        case .ordinary: return false
        case let .wait(id): deferredPaste = .keyboard(id: id, focus: focus, input: inputRevision); return true
        case let .move(id): move(id, focus: focus); return true
        }
    }

    private func move(_ id: UUID, focus: FinderFocus) {
        let pending = UUID(), input = inputRevision
        pendingMove = pending
        finder.prepareMove(focus: focus) { [weak self] action in
            guard let self, self.pendingMove == pending else { return }
            guard self.inputRevision == input, self.clipboard.paste() == .move(id) else {
                self.pendingMove = nil
                self.issue("Finder focus or clipboard changed. Press Paste again in the destination.")
                return
            }
            guard let action else {
                self.pendingMove = nil
                self.issue("Finder’s Move Item Here command is unavailable.")
                return
            }
            self.clipboard.validateSources(id) { [weak self] valid in
                guard let self, self.pendingMove == pending else { return }
                self.pendingMove = nil
                guard valid else {
                    self.issue("The source files or clipboard changed. Select the files and Cut again.")
                    return
                }
                let result = action {
                    self.inputRevision == input && self.finder.matches(focus) && self.clipboard.paste() == .move(id)
                }
                switch result {
                case .submitted, .uncertain:
                    _ = self.clipboard.consume(id)
                    self.requestID = nil; self.lastIssue = nil
                    if case .uncertain = result {
                        self.issue("Finder did not confirm Paste. Check the destination before cutting again.")
                    }
                case .unavailable:
                    self.issue("Finder’s Move Item Here command is unavailable.")
                case .stale:
                    self.issue("Finder focus or clipboard changed. Press Paste again in the destination.")
                }
            }
        }
    }

    func handle(_ command: MenuCommand) {
        guard requests.accept(command) else { return }
        guard finder.permissionsGranted else {
            issue("Enable TinyCutPaste in Shortcut Permissions, then try again."); return
        }
        switch command.action {
        case .cut:
            let id = beginCut()
            publish(command.paths.map { URL(fileURLWithPath: $0) }, id: id)
        case .paste: menuPaste(command)
        }
    }

    private func menuPaste(_ command: MenuCommand) {
        guard command.validate(), let path = command.paths.first else { return }
        switch clipboard.paste() {
        case .ordinary: issue("No pending Cut. Select files and Cut again.")
        case .wait: deferredPaste = .menu(command: command, input: inputRevision)
        case let .move(id):
            let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            guard let values = try? target.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
                  values.isDirectory == true, values.isPackage != true, let key = try? FileKey(target) else {
                issue("Choose a folder as the Paste destination."); return
            }
            let input = inputRevision
            guard finder.open(target) else { issue("Finder could not open the destination."); return }
            awaitDestination(id: id, key: key, input: input, deadline: now + 2)
        }
    }

    private func awaitDestination(id: UUID, key: FileKey, input: UInt64, deadline: TimeInterval) {
        guard now < deadline, inputRevision == input, clipboard.paste() == .move(id) else {
            issue("Finder focus changed. Press Paste again in the destination."); return
        }
        finder.context { [weak self] result in
            guard let self else { return }
            guard self.now < deadline, self.inputRevision == input, self.clipboard.paste() == .move(id) else { return }
            switch result {
            case let .failure(error): self.issue(error.localizedDescription)
            case let .success(context):
                if (try? FileKey(context.insertion.resolvingSymlinksInPath())) == key,
                   let focus = self.finder.captureFocus() {
                    self.move(id, focus: focus)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                        self.awaitDestination(id: id, key: key, input: input, deadline: deadline)
                    }
                }
            }
        }
    }

    private func fail(_ id: UUID, _ message: String) {
        guard requestID == id else { return }
        cancel(); issue(message)
    }

    private func issue(_ message: String) { lastIssue = message; feedback() }
}
