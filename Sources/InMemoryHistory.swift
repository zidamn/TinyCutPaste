import AppKit
import Foundation

/// Pure in-memory clipboard history manager.
/// Nothing is ever written to disk; all entries vanish automatically when the app quits.
final class InMemoryHistory {
    private static let exclusionsKey = "history.excludedApplications.v1"

    private let clipboard: ClipboardCoordinator
    private let reader: HistoryReading
    private let defaults: UserDefaults
    private let now: () -> Date
    private let frontmostApp: () -> String?
    private let captureQueue = DispatchQueue(label: "local.TinyCutPaste.history-capture", qos: .utility)

    private var pollTimer: Timer?
    private var expiryTimer: Timer?
    private var lastObservedGeneration: Int
    private var captureInFlight = false
    private var pendingGeneration: Int?
    private var pendingAllowAccess = false
    private var running = false

    private(set) var entries: [HistoryEntry] = []
    private(set) var totalBytes: Int = 0
    private(set) var paused: Bool = false { didSet { onChange?() } }
    private(set) var needsClipboardAccess: Bool = false
    private(set) var lastIssue: String?
    private(set) var excludedApplications: [String]

    var onChange: (() -> Void)?

    init(
        clipboard: ClipboardCoordinator,
        reader: HistoryReading? = nil,
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        frontmostApp: @escaping () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
    ) {
        self.clipboard = clipboard
        self.reader = reader ?? HistoryPasteboardReader(name: clipboard.pasteboardName)
        self.defaults = defaults
        self.now = now
        self.frontmostApp = frontmostApp
        self.lastObservedGeneration = clipboard.generation
        self.excludedApplications = (defaults.stringArray(forKey: Self.exclusionsKey) ?? []).sorted()
    }

    deinit { stop() }

    func start() {
        precondition(Thread.isMainThread)
        guard !running else { return }
        running = true
        lastObservedGeneration = clipboard.generation
        let poll = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.poll()
        }
        poll.tolerance = 0.08
        pollTimer = poll

        let expiry = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.pruneExpired()
        }
        expiry.tolerance = 10
        expiryTimer = expiry
        onChange?()
    }

    func stop() {
        running = false
        pollTimer?.invalidate(); pollTimer = nil
        expiryTimer?.invalidate(); expiryTimer = nil
        pendingGeneration = nil
        entries.removeAll()
        totalBytes = 0
    }

    func setPaused(_ value: Bool) {
        precondition(Thread.isMainThread)
        paused = value
        if !value {
            // Skip anything copied while paused; start with the next copy.
            lastObservedGeneration = clipboard.generation
            pendingGeneration = nil
        }
        lastIssue = nil
        onChange?()
    }

    func requestClipboardAccess() {
        precondition(Thread.isMainThread)
        needsClipboardAccess = false
        lastIssue = nil
        scheduleCapture(generation: clipboard.generation, allowAccessRequest: true)
    }

    func addExcludedApplications(_ bundleIDs: [String]) {
        precondition(Thread.isMainThread)
        let valid = bundleIDs.filter { !$0.isEmpty && $0.utf8.count <= 256 }
        excludedApplications = Array(Set(excludedApplications + valid)).sorted().prefix(128).map { $0 }
        defaults.set(excludedApplications, forKey: Self.exclusionsKey)
        onChange?()
    }

    func removeExcludedApplication(at index: Int) {
        precondition(Thread.isMainThread)
        guard excludedApplications.indices.contains(index) else { return }
        excludedApplications.remove(at: index)
        defaults.set(excludedApplications, forKey: Self.exclusionsKey)
        onChange?()
    }

    /// Deletes all held entries immediately while keeping History running for new copies.
    func clear() {
        precondition(Thread.isMainThread)
        entries.removeAll()
        totalBytes = 0
        lastIssue = nil
        onChange?()
    }

    @discardableResult
    func pruneExpired() -> Bool {
        precondition(Thread.isMainThread)
        let current = now()
        let beforeCount = entries.count
        entries.removeAll { $0.expiresAt <= current }
        guard entries.count != beforeCount else { return false }
        recomputeBytes()
        onChange?()
        return true
    }

    func matching(_ query: String) -> [HistoryEntry] {
        precondition(Thread.isMainThread)
        pruneExpired()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return entries }
        return entries.filter { entry in
            entry.metadata.searchText.localizedStandardContains(trimmed) ||
            entry.metadata.title.localizedStandardContains(trimmed) ||
            (entry.metadata.sourceApplication?.localizedStandardContains(trimmed) ?? false)
        }
    }

    func restore(id: UUID) throws {
        precondition(Thread.isMainThread)
        pruneExpired()
        guard let entry = entries.first(where: { $0.id == id }) else {
            throw HistoryFailure.expired
        }
        let expectedGeneration = clipboard.generation
        let stored = StoredHistoryPayload(payload: entry.payload, expiresAt: entry.expiresAt)
        try clipboard.restoreHistory(stored, item: entry.id, expectedGeneration: expectedGeneration)
        lastObservedGeneration = clipboard.generation
        lastIssue = nil
    }

    /// Exposed for deterministic unit tests and immediate polling.
    func poll() {
        precondition(Thread.isMainThread)
        guard running, !paused else { return }
        clipboard.synchronize()
        let generation = clipboard.generation
        guard generation != lastObservedGeneration else { return }
        lastObservedGeneration = generation
        guard clipboard.snapshot.origin == .external else { return }
        scheduleCapture(generation: generation, allowAccessRequest: false)
    }

    private func scheduleCapture(generation: Int, allowAccessRequest: Bool) {
        if captureInFlight {
            pendingGeneration = generation
            pendingAllowAccess = pendingAllowAccess || allowAccessRequest
            return
        }
        let foreground = frontmostApp()
        var excluded = Set(excludedApplications)
        if let selfID = Bundle.main.bundleIdentifier { excluded.insert(selfID) }
        if !allowAccessRequest, let foreground, excluded.contains(foreground) {
            return
        }
        captureInFlight = true
        let reader = self.reader
        captureQueue.async { [weak self] in
            let result: Result<PreparedHistoryEntry, Error> = autoreleasepool {
                Result {
                    let captured = try reader.capture(
                        generation: generation,
                        excludedApplications: excluded,
                        allowAccessRequest: allowAccessRequest,
                        frontmostApplication: { foreground }
                    )
                    return try HistoryCodec.prepare(captured.payload, sourceApplication: captured.sourceApplication)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.finishCapture(generation: generation, allowAccessRequest: allowAccessRequest, result: result)
            }
        }
    }

    private func finishCapture(generation: Int, allowAccessRequest: Bool, result: Result<PreparedHistoryEntry, Error>) {
        captureInFlight = false
        switch result {
        case let .success(prepared):
            needsClipboardAccess = false
            lastIssue = nil
            clipboard.synchronize()
            if running, !paused,
               (clipboard.generation == generation && clipboard.snapshot.origin == .external) || allowAccessRequest {
                insert(prepared)
            }
        case let .failure(error):
            if let failure = error as? HistoryFailure, failure == .unavailable {
                needsClipboardAccess = true
                lastIssue = failure.localizedDescription
                onChange?()
            } else if let failure = error as? HistoryFailure, failure == .tooLarge {
                lastIssue = failure.localizedDescription
                onChange?()
            }
            // Excluded markers, Finder file URLs, unsupported types and stale generations are silently skipped.
        }
        if let next = pendingGeneration {
            let nextAllow = pendingAllowAccess
            pendingGeneration = nil
            pendingAllowAccess = false
            if running, !paused, clipboard.generation == next, clipboard.snapshot.origin == .external {
                scheduleCapture(generation: next, allowAccessRequest: nextAllow)
            }
        }
    }

    private func insert(_ prepared: PreparedHistoryEntry) {
        let capturedAt = now()
        let entry = HistoryEntry(
            id: UUID(),
            capturedAt: capturedAt,
            expiresAt: capturedAt.addingTimeInterval(HistoryLimits.retention),
            payload: prepared.payload,
            metadata: prepared.metadata
        )
        pruneExpired()
        entries.insert(entry, at: 0)
        recomputeBytes()
        while entries.count > HistoryLimits.entries || (totalBytes > HistoryLimits.retainedBytes && entries.count > 1) {
            entries.removeLast()
            recomputeBytes()
        }
        onChange?()
    }

    private func recomputeBytes() {
        totalBytes = entries.reduce(0) { $0 + $1.byteCount }
    }
}
