import AppKit
import CoreGraphics
import Foundation
import ImageIO

private final class CountingProvider: NSObject, NSPasteboardItemDataProvider {
    var calls = 0
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        calls += 1
        item.setString("synthetic secret", forType: type)
    }
}

private final class StubReader: HistoryReading {
    var nextResult: Result<HistoryCapture, Error> = .failure(HistoryFailure.invalidContent)
    func capture(generation: Int, excludedApplications: Set<String>, allowAccessRequest: Bool,
                 frontmostApplication: () -> String?) throws -> HistoryCapture {
        if let app = frontmostApplication(), excludedApplications.contains(app) {
            throw HistoryFailure.invalidContent
        }
        return try nextResult.get()
    }
}

enum HistoryTests {
    private static func rejects(_ expected: HistoryFailure, _ body: () throws -> Void) -> Bool {
        do { try body(); return false }
        catch let failure as HistoryFailure { return failure == expected }
        catch { return false }
    }

    private static func makeImage(_ type: HistoryContentType, width: Int = 96, height: Int = 64,
                                  frames: Int = 1, orientation: Int = 1) throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(colorSpace: space, components: [0.7, 0.2, 0.5, 0.45])!)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, type.rawValue as CFString, frames, nil)!
        for _ in 0..<frames {
            CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { throw HistoryFailure.invalidContent }
        return data as Data
    }

    private static func textPayload(_ value: String) -> HistoryPayload {
        HistoryPayload(items: [HistoryItem(representations: [HistoryRepresentation(type: .text, data: Data(value.utf8))])])
    }

    static func run() throws {
        try runPrivacyMarkerTests()
        try runImageFidelityTests()
        try runRestoreSafetyTests()
        try runInMemoryLifecycleTests()
    }

    private static func runPrivacyMarkerTests() throws {
        check("Privacy: concealed/transient/generated/file markers reject BEFORE promised provider is called") {
            for marker in HistoryClipboardPolicy.excludedTypes.filter({
                $0 != "Pasteboard generator type" &&
                $0 != HistoryClipboardPolicy.legacyFilePromiseType.rawValue &&
                !$0.hasPrefix("NS")
            }).sorted() {
                let board = makeBoard("priv"); defer { board.releaseGlobally() }
                let item = NSPasteboardItem(), provider = CountingProvider()
                guard item.setDataProvider(provider, forTypes: [.string]),
                      item.setData(Data(), forType: .init(marker)) else { return false }
                board.clearContents(); guard board.writeObjects([item]) else { return false }
                let reader = HistoryPasteboardReader(name: board.name)
                guard rejects(.invalidContent, {
                    _ = try reader.capture(generation: board.changeCount, excludedApplications: [],
                                           frontmostApplication: { "local.synthetic" })
                }), provider.calls == 0 else { return false }
            }
            return true
        }

        check("Privacy: legacy file promise marker vetoes image before provider materialization") {
            let board = makeBoard("promise"); defer { board.releaseGlobally() }
            let provider = CountingProvider()
            board.clearContents()
            guard board.declareTypes([.png, HistoryClipboardPolicy.legacyFilePromiseType], owner: provider) > 0 else { return false }
            return rejects(.invalidContent, {
                _ = try HistoryPasteboardReader(name: board.name).capture(generation: board.changeCount,
                    excludedApplications: [], frontmostApplication: { "local.synthetic" })
            }) && provider.calls == 0
        }

        check("Privacy: foreground exclusion cannot be bypassed by declared source; declared excluded source tightens policy") {
            let board = makeBoard("excl"); defer { board.releaseGlobally() }
            let item1 = NSPasteboardItem()
            item1.setString("secret", forType: .string)
            item1.setString("local.other", forType: HistoryClipboardPolicy.sourceType)
            board.clearContents(); board.writeObjects([item1])
            let blocked1 = rejects(.invalidContent) {
                _ = try HistoryPasteboardReader(name: board.name).capture(generation: board.changeCount,
                    excludedApplications: ["local.excluded"], frontmostApplication: { "local.excluded" })
            }
            let item2 = NSPasteboardItem()
            item2.setString("secret", forType: .string)
            item2.setString("local.excluded", forType: HistoryClipboardPolicy.sourceType)
            board.clearContents(); board.writeObjects([item2])
            let blocked2 = rejects(.invalidContent) {
                _ = try HistoryPasteboardReader(name: board.name).capture(generation: board.changeCount,
                    excludedApplications: ["local.excluded"], frontmostApplication: { "local.allowed" })
            }
            return blocked1 && blocked2
        }
    }

    private static func runImageFidelityTests() throws {
        try check("Image fidelity: PNG/TIFF bytes, alpha, Display P3 profile & multi-page TIFF survive capture and restore") {
            let png = try makeImage(.png), tiff = try makeImage(.tiff, frames: 2)
            let src = CGImageSourceCreateWithData(tiff as CFData, nil)!
            guard CGImageSourceGetCount(src) == 2,
                  let decoded = CGImageSourceCreateImageAtIndex(src, 0, nil),
                  decoded.colorSpace?.name == CGColorSpace.displayP3 else { return false }

            let board = makeBoard("img1"); defer { board.releaseGlobally() }
            let first = NSPasteboardItem(), second = NSPasteboardItem()
            first.setData(png, forType: .png); first.setData(tiff, forType: .tiff)
            second.setString("Caption", forType: .string)
            board.clearContents(); board.writeObjects([first, second])

            let captured = try HistoryPasteboardReader(name: board.name).capture(
                generation: board.changeCount, excludedApplications: [], frontmostApplication: { "local.synthetic" })
            let prepared = try HistoryCodec.prepare(captured.payload, sourceApplication: captured.sourceApplication)
            let owner = ClipboardCoordinator(board: board)
            try owner.restoreHistory(StoredHistoryPayload(payload: prepared.payload, expiresAt: Date(timeIntervalSinceNow: 60)),
                                     item: UUID(), expectedGeneration: board.changeCount)
            guard let items = board.pasteboardItems, items.count == 2 else { return false }
            return items[0].data(forType: .png) == png && items[0].data(forType: .tiff) == tiff &&
                items[1].string(forType: .string) == "Caption"
        }

        try check("Image fidelity: legacy NeXT TIFF normalizes to canonical public.tiff; dual aliases prefer canonical bytes") {
            let legacyBytes = try makeImage(.tiff, orientation: 6)
            let canonicalBytes = try makeImage(.tiff, orientation: 1)
            let legacyType = NSPasteboard.PasteboardType(HistoryContentType.legacyTIFF)

            let b1 = makeBoard("lt1"); defer { b1.releaseGlobally() }
            b1.clearContents()
            guard b1.declareTypes([legacyType], owner: nil) > 0, b1.setData(legacyBytes, forType: legacyType) else { return false }
            let cap1 = try HistoryPasteboardReader(name: b1.name).capture(
                generation: b1.changeCount, excludedApplications: [], frontmostApplication: { "local.synthetic" })
            try ClipboardCoordinator(board: b1).restoreHistory(
                StoredHistoryPayload(payload: cap1.payload, expiresAt: Date(timeIntervalSinceNow: 60)),
                item: UUID(), expectedGeneration: b1.changeCount)
            guard b1.pasteboardItems?.first?.data(forType: .tiff) == legacyBytes else { return false }

            let b2 = makeBoard("lt2"); defer { b2.releaseGlobally() }
            b2.clearContents()
            guard b2.declareTypes([legacyType, .tiff], owner: nil) > 0,
                  b2.setData(legacyBytes, forType: legacyType),
                  b2.setData(canonicalBytes, forType: .tiff) else { return false }
            let cap2 = try HistoryPasteboardReader(name: b2.name).capture(
                generation: b2.changeCount, excludedApplications: [], frontmostApplication: { "local.synthetic" })
            return cap2.payload.items.count == 1 &&
                cap2.payload.items[0].representations == [HistoryRepresentation(type: .tiff, data: canonicalBytes)]
        }

        try check("Image fidelity: mixed supported/unsupported formats preserve source order and strip unsupported") {
            let png = try makeImage(.png), tiff = try makeImage(.tiff)
            let text = Data("Mixed caption".utf8)
            let board = makeBoard("mix"); defer { board.releaseGlobally() }
            let item = NSPasteboardItem()
            guard item.setData(tiff, forType: .tiff),
                  item.setData(Data("<b>html</b>".utf8), forType: .html),
                  item.setData(png, forType: .png),
                  item.setData(text, forType: .string) else { return false }
            board.clearContents(); board.writeObjects([item])

            let cap = try HistoryPasteboardReader(name: board.name).capture(
                generation: board.changeCount, excludedApplications: [], frontmostApplication: { "local.synthetic" })
            try ClipboardCoordinator(board: board).restoreHistory(
                StoredHistoryPayload(payload: cap.payload, expiresAt: Date(timeIntervalSinceNow: 60)),
                item: UUID(), expectedGeneration: board.changeCount)
            guard let restored = board.pasteboardItems?.first else { return false }
            let types = restored.types.compactMap { HistoryContentType(rawValue: $0.rawValue) }
            return !restored.types.contains(.html) && types == [.tiff, .png, .text] &&
                restored.data(forType: .tiff) == tiff && restored.data(forType: .png) == png
        }

        try check("Image fidelity: TIFF orientation stays untouched in original bytes and rotates only thumbnail") {
            let bytes = try makeImage(.tiff, width: 96, height: 64, orientation: 6)
            let payload = HistoryPayload(items: [HistoryItem(representations: [.init(type: .tiff, data: bytes)])])
            let prepared = try HistoryCodec.prepare(payload, sourceApplication: nil)
            guard let thumb = prepared.metadata.thumbnail,
                  let src = CGImageSourceCreateWithData(thumb as CFData, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return false }
            return prepared.payload == payload && decoded.width == 64 && decoded.height == 96
        }

        check("Capture boundary: unsupported item rejects multi-item capture whole; foreground switch discards stale snapshot") {
            let board = makeBoard("part"); defer { board.releaseGlobally() }
            let a = NSPasteboardItem(), b = NSPasteboardItem()
            a.setString("ok", forType: .string); b.setData(Data([1]), forType: .init("local.unknown"))
            board.clearContents(); board.writeObjects([a, b])
            let rejectedPartial = rejects(.invalidContent) {
                _ = try HistoryPasteboardReader(name: board.name).capture(
                    generation: board.changeCount, excludedApplications: [], frontmostApplication: { "local.synthetic" })
            }
            board.clearContents(); board.setString("hello", forType: .string)
            var reads = 0
            let rejectedStale = rejects(.stale) {
                _ = try HistoryPasteboardReader(name: board.name).capture(
                    generation: board.changeCount, excludedApplications: [],
                    frontmostApplication: { reads += 1; return reads == 1 ? "local.first" : "local.second" })
            }
            return rejectedPartial && rejectedStale
        }
    }

    private static func runRestoreSafetyTests() throws {
        check("Restore safety: stale, expired & revoked restorations preserve current clipboard and Cut") {
            let board = makeBoard("rs1"); defer { board.releaseGlobally() }
            let owner = ClipboardCoordinator(board: board)
            let oldGen = board.changeCount
            board.clearContents(); board.setString("newer", forType: .string)
            let curGen = board.changeCount
            let valid = StoredHistoryPayload(payload: textPayload("older"), expiresAt: Date(timeIntervalSinceNow: 60))
            let expired = StoredHistoryPayload(payload: textPayload("exp"), expiresAt: Date(timeIntervalSinceNow: -1))
            let cut = owner.beginCut()
            return rejects(.stale, { try owner.restoreHistory(valid, item: UUID(), expectedGeneration: oldGen) }) &&
                rejects(.expired, { try owner.restoreHistory(expired, item: UUID(), expectedGeneration: curGen) }) &&
                rejects(.cancelled, { try owner.restoreHistory(valid, item: UUID(), expectedGeneration: curGen, isActive: { false }) }) &&
                owner.isPreparing(cut) && board.changeCount == curGen && board.string(forType: .string) == "newer"
        }

        try check("Restore safety: restoring cancels pending Cut and marks pasteboard to prevent recapture") {
            let board = makeBoard("rs2"); defer { board.releaseGlobally() }
            let owner = ClipboardCoordinator(board: board)
            let cut = owner.beginCut()
            try owner.restoreHistory(StoredHistoryPayload(payload: textPayload("restored"), expiresAt: Date(timeIntervalSinceNow: 60)),
                                     item: UUID(), expectedGeneration: board.changeCount)
            return !owner.isPreparing(cut) && owner.paste() == .ordinary && rejects(.invalidContent, {
                _ = try HistoryPasteboardReader(name: board.name).capture(
                    generation: board.changeCount, excludedApplications: [], frontmostApplication: { "local.synthetic" })
            })
        }
    }

    private static func runInMemoryLifecycleTests() throws {
        try check("InMemoryHistory: capture, single delete, restore, clear-keeps-running, 24h TTL & FIFO cap") {
            let board = makeBoard("mem"); defer { board.releaseGlobally() }
            let suite = "local.TinyCutPaste.memtest.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }

            var now = Date()
            var currentApp = "com.apple.Notes"
            let coordinator = ClipboardCoordinator(board: board)
            let reader = StubReader()
            let history = InMemoryHistory(clipboard: coordinator, reader: reader, defaults: defaults,
                                          now: { now }, frontmostApp: { currentApp })
            history.start()
            defer { history.stop() }

            func capture(_ text: String, app: String = "com.apple.Notes") -> Bool {
                currentApp = app
                let before = history.entries.count
                board.clearContents(); board.setString(text, forType: .string)
                reader.nextResult = .success(HistoryCapture(generation: board.changeCount, payload: textPayload(text), sourceApplication: app))
                history.poll()
                return waitUntil { history.entries.count == before + 1 }
            }

            guard capture("Café résumé"),
                  history.activeEntries().count == 1 else { return false }

            // Excluded app ignored
            history.addExcludedApplications(["com.secret.Vault"])
            currentApp = "com.secret.Vault"
            board.clearContents(); board.setString("top secret", forType: .string)
            reader.nextResult = .success(HistoryCapture(generation: board.changeCount, payload: textPayload("top secret"), sourceApplication: "com.secret.Vault"))
            history.poll()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            guard history.entries.count == 1 else { return false }

            // Restore cancels pending Cut and does not recapture
            let entryID = history.entries[0].id
            _ = coordinator.beginCut()
            try history.restore(id: entryID)
            guard !coordinator.active, board.string(forType: .string) == "Café résumé" else { return false }
            history.poll()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            guard history.entries.count == 1 else { return false }

            // Single-item delete removes only that entry, updates bytes, and keeps history active
            guard capture("keep-me") else { return false }
            let deleteTargetID = history.entries[0].id
            let bytesBeforeDelete = history.totalBytes
            guard history.delete(id: deleteTargetID),
                  !history.delete(id: deleteTargetID),
                  history.entries.count == 1,
                  history.entries[0].metadata.title == "Café résumé",
                  history.totalBytes < bytesBeforeDelete else { return false }

            // Clear removes all items but history continues capturing
            history.clear()
            guard history.entries.isEmpty, history.totalBytes == 0 else { return false }
            guard capture("after clear") else { return false }

            // 24h TTL prunes expired entry automatically
            now = now.addingTimeInterval(HistoryLimits.retention + 1)
            guard history.activeEntries().isEmpty else { return false }

            // Entry count cap (FIFO eviction at HistoryLimits.entries = 200)
            for i in 0..<(HistoryLimits.entries + 5) {
                guard capture("item-\(i)") else { return false }
                if history.entries.count == HistoryLimits.entries { break }
            }
            // Insert 3 more past cap to verify eviction keeps newest and caps at 200
            for i in 0..<3 {
                board.clearContents(); board.setString("overflow-\(i)", forType: .string)
                reader.nextResult = .success(HistoryCapture(generation: board.changeCount, payload: textPayload("overflow-\(i)"), sourceApplication: "com.apple.Notes"))
                history.poll()
                _ = waitUntil { history.entries.first?.metadata.title == "overflow-\(i)" }
            }
            return history.entries.count == HistoryLimits.entries &&
                history.entries.first?.metadata.title == "overflow-2"
        }

        check("Memory retention: InMemoryHistory has no retain cycles and byteCount enforces RAM budget") {
            let board = makeBoard("leak"); defer { board.releaseGlobally() }
            let suite = "local.TinyCutPaste.leaktest.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }

            weak var weakHistory: InMemoryHistory?
            var capturedByteCount = 0
            do {
                let coordinator = ClipboardCoordinator(board: board)
                let reader = StubReader()
                let history = InMemoryHistory(clipboard: coordinator, reader: reader, defaults: defaults,
                                              frontmostApp: { "com.apple.Notes" })
                weakHistory = history
                history.start()
                let bigText = String(repeating: "A", count: 500_000)
                board.clearContents(); board.setString(bigText, forType: .string)
                reader.nextResult = .success(HistoryCapture(generation: board.changeCount,
                    payload: textPayload(bigText), sourceApplication: "com.apple.Notes"))
                history.poll()
                guard waitUntil({ history.entries.count == 1 }) else { return false }
                capturedByteCount = history.totalBytes
                guard capturedByteCount == 500_000 else { return false }
                history.stop()
                guard history.entries.isEmpty && history.totalBytes == 0 else { return false }
            }
            return weakHistory == nil && capturedByteCount == 500_000
        }
    }
}
