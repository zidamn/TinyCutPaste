import AppKit

extension ClipboardCoordinator {
    /// All bytes/codec validation precedes this main-thread commit. The caller
    /// supplies the generation from the start of restoration so delayed storage
    /// reads cannot overwrite a later Copy. No file URLs are representable here.
    func restoreHistory(_ stored: StoredHistoryPayload, item id: UUID, expectedGeneration: Int,
                        isActive: () -> Bool = { true }) throws {
        precondition(Thread.isMainThread)
        try stored.payload.validate()
        guard stored.expiresAt > Date() else { throw HistoryFailure.expired }
        let items = try stored.payload.items.map { value -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for representation in value.representations {
                guard item.setData(representation.data, forType: .init(representation.type.rawValue)) else { throw HistoryFailure.invalidContent }
            }
            guard item.setData(Data(), forType: HistoryClipboardPolicy.generatedType),
                  item.setData(Data(), forType: HistoryClipboardPolicy.restoredType),
                  item.setString("", forType: HistoryClipboardPolicy.sourceType) else { throw HistoryFailure.invalidContent }
            return item
        }
        try commitHistory(items, item: id, expectedGeneration: expectedGeneration) {
            guard isActive() else { throw HistoryFailure.cancelled }
            guard stored.expiresAt > Date() else { throw HistoryFailure.expired }
        }
    }
}
