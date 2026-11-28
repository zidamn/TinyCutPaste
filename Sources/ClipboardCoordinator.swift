import AppKit

enum ClipboardOrigin: Equatable {
    case external
    case fileCut(UUID)
    case historyRestore(UUID)
}

/// Immutable ownership metadata. It never captures external clipboard content.
/// Future history payloads belong to a separate immutable, bounded value.
struct ClipboardSnapshot: Equatable {
    let generation: Int
    let origin: ClipboardOrigin
}

/// The sole owner of clipboard intent. All state and pasteboard calls are on
/// the main thread; filesystem validation uses one serial worker. History reads
/// use a distinct pasteboard instance inside a disposable process.
final class ClipboardCoordinator {
    private let state = CutState()
    private let board: NSPasteboard
    private let clock: () -> TimeInterval
    private let worker = DispatchQueue(label: "local.TinyCutPaste.clipboard-validation", qos: .userInitiated)
    private var publication: (id: UUID, generation: Int)?
    private var readySelection: (id: UUID, selection: FinderClipboard.Selection)?
    private(set) var snapshot: ClipboardSnapshot
    var changed: (() -> Void)?

    init(board: NSPasteboard = .general, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.board = board; self.clock = clock
        snapshot = ClipboardSnapshot(generation: board.changeCount, origin: .external)
    }

    var active: Bool { synchronize(); return state.active }
    var preparing: Bool { synchronize(); return state.preparing }
    var generation: Int { board.changeCount }
    var pasteboardName: NSPasteboard.Name { board.name }

    @discardableResult
    func beginCut() -> UUID {
        publication = nil; readySelection = nil
        let id = state.beginCut(generation: board.changeCount, now: clock())
        changed?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.isPreparing(id) else { return }
            self.synchronize()
        }
        return id
    }

    func isPreparing(_ id: UUID) -> Bool {
        if case let .preparing(current, _, _) = state.phase { return id == current }
        return false
    }

    func publish(_ urls: [URL], id: UUID, authorize: @escaping () -> Bool = { true },
                 completion: @escaping (Bool) -> Void) {
        worker.async { [weak self] in
            let selection = try? FinderClipboard.Selection(urls)
            DispatchQueue.main.async {
                guard let self else { completion(false); return }
                self.synchronize()
                guard let selection, self.isPreparing(id), authorize(),
                      case let .preparing(_, previous, _) = self.state.phase,
                      self.board.changeCount == previous else {
                    self.reject(id); completion(false); return
                }
                guard let result = FinderClipboard.publish(selection, to: self.board) else {
                    self.reject(id); completion(false); return
                }
                self.publication = (id, result.generation)
                self.snapshot = ClipboardSnapshot(generation: result.generation, origin: .fileCut(id))
                self.changed?()
                self.worker.async {
                    let matches = selection.matches(result.urls)
                    DispatchQueue.main.async {
                        self.synchronize()
                        guard matches, self.isPreparing(id), self.board.changeCount == result.generation,
                              self.state.confirmPublication(id: id, generation: result.generation,
                                  fileCount: result.urls.count, now: self.clock()) else {
                            self.reject(id); completion(false); return
                        }
                        self.snapshot = ClipboardSnapshot(generation: result.generation, origin: .fileCut(id))
                        self.readySelection = (id, selection)
                        self.changed?(); completion(true)
                    }
                }
            }
        }
    }

    func paste() -> PasteDecision {
        synchronize()
        return state.paste(generation: board.changeCount, now: clock())
    }

    @discardableResult
    func consume(_ id: UUID) -> Bool {
        synchronize()
        guard state.consume(id: id, generation: board.changeCount, now: clock()) else { return false }
        publication = nil; readySelection = nil; changed?(); return true
    }

    /// Retain the original identities across the whole Cut lifetime. Changed or
    /// missing source paths invalidate move intent instead of selecting a new
    /// file at the old path. Finder still owns the actual move and Undo.
    func validateSources(_ id: UUID, completion: @escaping (Bool) -> Void) {
        synchronize()
        guard paste() == .move(id), let ready = readySelection, ready.id == id else { completion(false); return }
        let generation = board.changeCount
        worker.async { [weak self] in
            let matches = ready.selection.matches(ready.selection.urls)
            DispatchQueue.main.async {
                guard let self, self.board.changeCount == generation, self.paste() == .move(id) else { completion(false); return }
                if !matches { self.cancel() }
                completion(matches)
            }
        }
    }

    func cancel() {
        state.cancel(); publication = nil; readySelection = nil
        changed?()
    }

    /// Reserved agent-side boundary for 3.0: a restored item can never carry
    /// file-move intent. This records metadata, not a history implementation.
    func didRestoreHistory(item: UUID, generation: Int) {
        state.cancel(); publication = nil; readySelection = nil
        snapshot = ClipboardSnapshot(generation: board.changeCount,
            origin: generation == board.changeCount ? .historyRestore(item) : .external)
        changed?()
    }

    /// Internal commit boundary for already materialized history items. The
    /// general pasteboard restore remains local to this Mac, matching local-only
    /// history and avoiding implicit Universal Clipboard propagation.
    func commitHistory(_ items: [NSPasteboardItem], item: UUID, expectedGeneration: Int, authorize: () throws -> Void) throws {
        precondition(Thread.isMainThread)
        guard board.changeCount == expectedGeneration else { throw HistoryFailure.stale }
        try authorize()
        let generation = board.prepareForNewContents(with: [.currentHostOnly])
        // AppKit has no compare-and-swap transaction spanning prepare/write.
        // Never replay an old snapshot after failure: it could replace a new Copy.
        do {
            guard generation == expectedGeneration &+ 1, board.changeCount == generation else { throw HistoryFailure.stale }
            guard board.writeObjects(items) else { throw HistoryFailure.publication }
            guard board.changeCount == generation else { throw HistoryFailure.stale }
            guard board.pasteboardItems?.count == items.count else { throw HistoryFailure.publication }
        } catch {
            cancel()
            synchronize()
            throw error
        }
        didRestoreHistory(item: item, generation: generation)
    }

    func synchronize() {
        let generation = board.changeCount
        let wasActive = state.active
        if case let .preparing(id, previous, _) = state.phase,
           generation != previous && !(publication?.id == id && publication?.generation == generation) {
            state.cancel(); publication = nil; readySelection = nil
        }
        state.expire(generation: generation, now: clock())
        if generation != snapshot.generation && publication?.generation != generation {
            snapshot = ClipboardSnapshot(generation: generation, origin: .external)
        }
        if wasActive && !state.active { publication = nil; readySelection = nil; changed?() }
    }

    var menuStatus: MenuStatus {
        synchronize()
        let phase: String
        let generation: Int
        switch state.phase {
        case .idle: phase = "idle"; generation = board.changeCount
        case let .preparing(_, previous, _): phase = "preparing"; generation = previous
        case let .ready(_, current, _): phase = "ready"; generation = current
        }
        return MenuStatus(version: 2, phase: phase, generation: generation, validUntil: Date().addingTimeInterval(2))
    }

    private func reject(_ id: UUID) {
        if isPreparing(id) { cancel() }
    }
}
