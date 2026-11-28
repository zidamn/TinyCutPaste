import Foundation

enum ToolError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case let .message(text) = self { return text }
        return nil
    }
}

enum CutPhase: Equatable {
    case idle
    case preparing(id: UUID, previousGeneration: Int, deadline: TimeInterval)
    case ready(id: UUID, generation: Int, deadline: TimeInterval)
}

enum PasteDecision: Equatable { case ordinary, wait(UUID), move(UUID) }

/// Main-thread owned state. Finder performs all file operations. There is no
/// asynchronous move completion that could clear a newer selection.
final class CutState {
    private(set) var phase: CutPhase = .idle
    private(set) var revision: UInt64 = 0

    var active: Bool { phase != .idle }
    var preparing: Bool { if case .preparing = phase { return true }; return false }

    @discardableResult
    func beginCut(generation: Int, now: TimeInterval) -> UUID {
        revision &+= 1
        let id = UUID()
        phase = .preparing(id: id, previousGeneration: generation, deadline: now + 2)
        return id
    }

    /// Only the matching publication operation may publish a ready cut. An unexpected
    /// clipboard change fails closed instead of moving unrelated clipboard files.
    @discardableResult
    func confirmPublication(id: UUID, generation: Int, fileCount: Int, now: TimeInterval) -> Bool {
        guard case let .preparing(current, previous, deadline) = phase, id == current else { return false }
        guard now < deadline, generation == previous &+ 1, (1...10_000).contains(fileCount) else {
            cancel(); return false
        }
        phase = .ready(id: id, generation: generation, deadline: now + 86_400)
        return true
    }

    func paste(generation: Int, now: TimeInterval) -> PasteDecision {
        switch phase {
        case .idle: return .ordinary
        case let .preparing(id, previous, deadline):
            guard now < deadline, generation == previous || generation == previous &+ 1 else {
                cancel(); return .ordinary
            }
            return .wait(id)
        case let .ready(id, expected, deadline):
            guard generation == expected, now < deadline else { cancel(); return .ordinary }
            return .move(id)
        }
    }

    @discardableResult
    func consume(id: UUID, generation: Int, now: TimeInterval) -> Bool {
        guard paste(generation: generation, now: now) == .move(id) else { return false }
        cancel(); return true
    }

    func expire(generation: Int, now: TimeInterval) {
        _ = paste(generation: generation, now: now)
    }

    func cancel() { phase = .idle; revision &+= 1 }
}

struct MenuCommand: Codable {
    enum Action: String, Codable { case cut, paste }
    let version: Int
    let id: UUID
    let created: Date
    let action: Action
    let paths: [String]

    init(action: Action, urls: [URL]) {
        version = 2; id = UUID(); created = Date(); self.action = action
        paths = urls.map(\.path)
    }

    func validate(now: Date = Date()) -> Bool {
        version == 2 && now.timeIntervalSince(created) >= -1 && now.timeIntervalSince(created) < 5 &&
        !paths.isEmpty && paths.count <= 10_000 && (action == .cut || paths.count == 1) &&
        paths.allSatisfy { $0.hasPrefix("/") && !$0.utf8.contains(0) && $0.utf8.count < 32_768 }
    }
}

struct MenuStatus: Codable {
    let version: Int
    let phase: String
    let generation: Int
    let validUntil: Date

    func canPaste(generation current: Int, now: Date = Date()) -> Bool {
        guard version == 2, now < validUntil else { return false }
        if phase == "preparing" { return current == generation || current == generation &+ 1 }
        return phase == "ready" && generation == current
    }
}

struct MenuRequestGate {
    private var seen: [UUID: Date] = [:]

    mutating func accept(_ command: MenuCommand, now: Date = Date()) -> Bool {
        guard command.validate(now: now) else { return false }
        seen = seen.filter { now.timeIntervalSince($0.value) < 10 }
        guard seen[command.id] == nil, seen.count < 100 else { return false }
        seen[command.id] = now
        return true
    }
}
