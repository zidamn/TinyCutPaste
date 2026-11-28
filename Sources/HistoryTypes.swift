import Foundation

/// Values kept in history are immutable encoded data, never archived Cocoa objects.
enum HistoryContentType: String, Codable, CaseIterable {
    case text = "public.utf8-plain-text"
    case png = "public.png"
    case tiff = "public.tiff"

    static let legacyTIFF = "NeXT TIFF v4.0 pasteboard type"
    static func forPasteboardType(_ value: String) -> HistoryContentType? {
        if let exact = HistoryContentType(rawValue: value) { return exact }
        return value == legacyTIFF ? .tiff : nil
    }

    static func coalescedPasteboardTypes(_ values: [String]) -> [String] {
        let canonicalTIFFPresent = values.contains(tiff.rawValue)
        var seen: Set<HistoryContentType> = []
        var result: [String] = []
        for value in values {
            guard let type = forPasteboardType(value), !seen.contains(type) else { continue }
            let selected = type == .tiff && canonicalTIFFPresent ? type.rawValue : value
            result.append(selected)
            seen.insert(type)
        }
        return result
    }

    var isImage: Bool { self != .text }
}

enum HistoryFailure: String, Error, LocalizedError, Equatable {
    case unavailable, invalidContent, tooLarge, stale, publication, expired, cancelled
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Clipboard access is needed to capture copies."
        case .invalidContent: return "This clipboard content is not supported."
        case .tooLarge: return "This clipboard item exceeds the in-memory limit."
        case .stale: return "The clipboard changed. Try again."
        case .publication: return "Could not write to the clipboard. Try again."
        case .expired: return "This history item has expired."
        case .cancelled: return "The request was cancelled."
        }
    }
}

struct HistoryLimits {
    static let retention: TimeInterval = 24 * 60 * 60
    static let entries = 200
    static let retainedBytes = 128 * 1_024 * 1_024
    static let payloadBytes = 64 * 1_024 * 1_024
    static let textBytes = 1 * 1_024 * 1_024
    static let items = 32
    static let imagePixels = 64_000_000
    static let imageDimension = 32_768
    static let imageFrames = 64
    static let thumbnailPixels = 256
    static let thumbnailBytes = 192 * 1_024
}

struct HistoryRepresentation: Equatable {
    let type: HistoryContentType
    let data: Data
}

struct HistoryItem: Equatable {
    let representations: [HistoryRepresentation]
}

struct HistoryPayload: Equatable {
    let items: [HistoryItem]

    func validate() throws {
        guard (1...HistoryLimits.items).contains(items.count) else { throw HistoryFailure.invalidContent }
        var bytes = 0
        var textBytes = 0
        for item in items {
            let representations = item.representations
            guard !representations.isEmpty, representations.count <= HistoryContentType.allCases.count,
                  Set(representations.map(\.type)).count == representations.count else {
                throw HistoryFailure.invalidContent
            }
            for representation in representations {
                guard !representation.data.isEmpty else { throw HistoryFailure.invalidContent }
                guard representation.data.count <= HistoryLimits.payloadBytes - bytes else { throw HistoryFailure.tooLarge }
                bytes += representation.data.count
                if representation.type == .text {
                    guard representation.data.count <= HistoryLimits.textBytes - textBytes else { throw HistoryFailure.tooLarge }
                    textBytes += representation.data.count
                    guard String(data: representation.data, encoding: .utf8) != nil else { throw HistoryFailure.invalidContent }
                }
            }
        }
    }

    var byteCount: Int { items.reduce(0) { $0 + $1.representations.reduce(0) { $0 + $1.data.count } } }
}

struct HistoryMetadata: Equatable {
    enum Kind: String { case text, image, mixed }
    let kind: Kind
    let title: String
    let excerpt: String
    let searchText: String
    let itemCount: Int
    let sourceApplication: String?
    let thumbnail: Data?
}

struct PreparedHistoryEntry {
    let payload: HistoryPayload
    let metadata: HistoryMetadata
}

struct StoredHistoryPayload {
    let payload: HistoryPayload
    let expiresAt: Date
}

struct HistoryEntry: Equatable {
    let id: UUID
    let capturedAt: Date
    let expiresAt: Date
    let payload: HistoryPayload
    let metadata: HistoryMetadata

    var byteCount: Int {
        payload.byteCount + (metadata.thumbnail?.count ?? 0) + metadata.searchText.utf8.count
    }
}
