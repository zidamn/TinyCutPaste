import AppKit
import Foundation

var totalPassed = 0

func check(_ name: String, _ body: () throws -> Bool) rethrows {
    guard try body() else {
        fflush(stdout)
        fputs("FAIL: \(name)\n", stderr)
        exit(1)
    }
    totalPassed += 1
    print("PASS: \(name)")
    fflush(stdout)
}

func makeBoard(_ prefix: String) -> NSPasteboard {
    NSPasteboard(name: .init("local.TinyCutPaste.test.\(prefix).\(UUID().uuidString)"))
}

func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 3.0) -> Bool {
    let keepAlive = Timer.scheduledTimer(withTimeInterval: 3600, repeats: false) { _ in }
    defer { keepAlive.invalidate() }
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !condition() && Date() < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
    }
    return condition()
}

@main enum TestRunner {
    static func main() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("TinyCutPaste-Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try FinderTests.run(root: root)
        try HistoryTests.run()
        print("\nALL \(totalPassed) CURATED CHECKS PASSED")
    }
}
