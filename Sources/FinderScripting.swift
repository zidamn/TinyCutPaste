import Foundation
import ScriptingBridge
import ApplicationServices
import Darwin
import OSLog

/// Read-only Finder queries. The caller must revalidate focus and its operation
/// token/generation before using a reply; this adapter does not move files.
final class FinderScripting {
    static let bundleURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app", isDirectory: true)
    // Serialize across instances as well: Scripting Bridge maintains application
    // contexts, including the error delegate and timeout, internally.
    private static let worker = DispatchQueue(label: "local.TinyCutPaste.finder-scripting", qos: .userInitiated)
    private static let diagnostics = Logger(subsystem: "local.TinyCutPaste", category: "finder-scripting")

    func selection(desktop: Bool, completion: @escaping (Result<[URL], Error>) -> Void) {
        Self.query(operation: "selection", completion: completion) { try $0.selection(desktop: desktop) }
    }

    func insertion(completion: @escaping (Result<URL, Error>) -> Void) {
        Self.query(operation: "insertion", completion: completion) { try $0.insertion() }
    }

    private static func query<Value>(operation: String, completion: @escaping (Result<Value, Error>) -> Void,
                                     read: @escaping (Session) throws -> Value) {
        worker.async {
            let result = Result<Value, Error> {
                try autoreleasepool { try read(Session()) }
            }
            if case let .failure(error as Failure) = result {
                diagnostics.error("Finder query \(operation, privacy: .public) failed: \(error.diagnostic, privacy: .public)")
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // Public SBObject glue APIs, using only properties declared by the system
    // Finder.sdef. No dynamically named selectors, KVC, or script interpreter.
    private enum Property: AEKeyword {
        case selection = 0x73656c65 // sele
        case insertion = 0x70696e73 // pins
        case desktop = 0x6465736b   // desk
        case url = 0x7055524c      // pURL (text, not an alias coercion)
    }

    private final class ErrorDelegate: NSObject, SBApplicationDelegate {
        private(set) var failure: Failure?

        func eventDidFail(_ event: UnsafePointer<AppleEvent>, withError error: Error) -> Any? {
            // Never retain the event, offending object, paths, or NSError's
            // userInfo. Returning nil handles the error instead of raising SB's
            // default Objective-C exception. The first error wins for this query.
            if failure == nil { failure = .appleEvent(Failure.number(error)) }
            return nil
        }
    }

    private final class Session {
        private let application: SBApplication
        private let errors = ErrorDelegate()
        private let deadline = ProcessInfo.processInfo.systemUptime + 2

        init() throws {
            // Do not let Launch Services resolve an arbitrary app with the same
            // identifier. Finder lives at this sealed system location.
            let finder = FinderScripting.bundleURL
            guard Bundle(url: finder)?.bundleIdentifier == "com.apple.finder",
                  let application = SBApplication(url: finder) else { throw Failure.unavailable }
            self.application = application
            application.delegate = errors
            application.sendMode = AESendMode(kAEWaitReply | kAENeverInteract | kAEDontRecord)
            application.timeout = 120 // Apple Event Manager ticks: two seconds.
            guard application.isRunning else { throw Failure.unavailable }
            try checkDeadline()
        }

        deinit { application.delegate = nil }

        private func checkDeadline() throws {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timedOut }
        }

        private func evaluate<Value>(_ read: () -> Value) throws -> Value {
            if let failure = errors.failure { throw failure }
            try checkDeadline()
            // One budget for the whole query, rather than two seconds multiplied
            // by the number of items. Always use a finite, positive tick count.
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            application.timeout = max(1, min(120, Int(remaining * 60)))
            let value = read()
            if let failure = errors.failure { throw failure }
            try checkDeadline()
            return value
        }

        private func get(_ object: SBObject) throws -> Any {
            let value = try evaluate { object.get() }
            if let error = object.lastError() { throw Failure.appleEvent(Failure.number(error)) }
            guard let value else { throw Failure.invalidReply }
            return value
        }

        private func url(of object: SBObject) throws -> URL {
            let value = try get(object.property(withCode: Property.url.rawValue))
            if !(value is String) {
                let kind = value is URL ? "URL" : value is SBObject ? "object" : value is NSArray ? "array" : "other"
                diagnostics.error("Finder URL reply kind: \(kind, privacy: .public)")
            }
            return try Validation.fileURL(value)
        }

        func insertion() throws -> URL {
            // Finder exposes insertion as a specifier. Resolve the container
            // before asking it for the item's URL property.
            guard let location = try get(application.property(withCode: Property.insertion.rawValue)) as? SBObject else {
                throw Failure.invalidReply
            }
            let url = try url(of: location)
            _ = try Validation.directoryIdentity(url)
            try checkDeadline()
            return url
        }

        func selection(desktop: Bool) throws -> [URL] {
            var reply = try get(application.property(withCode: Property.selection.rawValue))
            if let references = reply as? SBElementArray {
                guard let evaluated = try evaluate({ references.get() }) else { throw Failure.invalidReply }
                reply = evaluated
            }
            // get() must supply an evaluated list. Do not enumerate a live
            // SBElementArray, whose count/subscripts can send unbudgeted events.
            guard !(reply is SBElementArray), let items = reply as? NSArray else { throw Failure.invalidReply }
            try Validation.selectionCount(items.count)
            var urls: [URL] = []
            urls.reserveCapacity(items.count)
            for value in items {
                guard let item = value as? SBObject else { throw Failure.invalidReply }
                urls.append(try url(of: item))
            }
            if desktop {
                let actualDesktop = try url(of: application.property(withCode: Property.desktop.rawValue))
                let destination = try insertion()
                try Validation.desktopSelection(urls, desktop: actualDesktop, insertion: destination)
            }
            try checkDeadline()
            return urls
        }
    }

    // Pure reply validation is kept separate so offline tests need not construct
    // an SBApplication, read the clipboard, or request Automation permission.
    enum Validation {
        static func selectionCount(_ count: Int) throws {
            guard (0...10_000).contains(count) else { throw Failure.tooManyItems }
        }

        static func fileURL(_ value: Any) throws -> URL {
            guard let text = value as? String,
                  // Bound parsing work even for an entirely percent-encoded path.
                  text.utf8.count <= Int(PATH_MAX) * 3 + 32,
                  !text.utf8.contains(0), text.removingPercentEncoding != nil,
                  let parts = URLComponents(string: text), parts.scheme?.lowercased() == "file",
                  parts.user == nil, parts.password == nil, parts.port == nil,
                  parts.host == nil || parts.host == "" || parts.host?.lowercased() == "localhost",
                  parts.query == nil, parts.fragment == nil,
                  !parts.percentEncodedPath.lowercased().contains("%2f"),
                  let path = parts.percentEncodedPath.removingPercentEncoding,
                  path.hasPrefix("/"), !path.hasPrefix("//"),
                  !path.utf8.contains(0), path.utf8.count < Int(PATH_MAX),
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
                  let url = URL(string: text), url.isFileURL, url.baseURL == nil else {
                throw Failure.invalidURL
            }
            // Keep the literal file URL. In particular, do not resolve a selected
            // symlink/alias, standardize the path, or normalize Unicode names.
            return url
        }

        struct DirectoryIdentity: Equatable {
            let device: dev_t
            let inode: ino_t
        }

        static func directoryIdentity(_ url: URL) throws -> DirectoryIdentity {
            // Follow only the directory being identified, never a selected leaf.
            var info = stat()
            guard url.isFileURL, !url.path.utf8.contains(0), url.path.utf8.count < Int(PATH_MAX),
                  stat(url.path, &info) == 0, info.st_mode & UInt16(S_IFMT) == UInt16(S_IFDIR) else {
                throw Failure.invalidDirectory
            }
            return DirectoryIdentity(device: info.st_dev, inode: info.st_ino)
        }

        static func desktopSelection(_ urls: [URL], desktop: URL, insertion: URL) throws {
            let expected = try directoryIdentity(desktop)
            // If Finder is still reporting a background window, fail closed;
            // never fall back to that window's selection or target folder.
            guard try directoryIdentity(insertion) == expected else { throw Failure.desktopMismatch }
            for url in urls {
                guard try directoryIdentity(url.deletingLastPathComponent()) == expected else {
                    throw Failure.desktopMismatch
                }
            }
        }
    }

    private enum Failure: LocalizedError {
        case unavailable, invalidReply, invalidURL, invalidDirectory, tooManyItems, desktopMismatch, timedOut
        case appleEvent(Int)

        static func number(_ error: Error) -> Int {
            let value = error as NSError
            return (value.userInfo["ErrorNumber"] as? NSNumber)?.intValue ?? value.code
        }

        var diagnostic: String {
            switch self {
            case .unavailable: return "unavailable"
            case .invalidReply: return "invalidReply"
            case .invalidURL: return "invalidURL"
            case .invalidDirectory: return "invalidDirectory"
            case .tooManyItems: return "tooManyItems"
            case .desktopMismatch: return "desktopMismatch"
            case .timedOut: return "timedOut"
            case let .appleEvent(code): return "appleEvent(\(code))"
            }
        }

        var errorDescription: String? {
            switch self {
            case .appleEvent(-1743):
                return "Allow TinyCutPaste to control Finder in System Settings → Privacy & Security → Automation."
            case .timedOut, .appleEvent(-1712):
                return "Finder is busy. Try again."
            case .unavailable:
                return "Finder is not available. Try again in Finder."
            case .tooManyItems:
                return "Select no more than 10,000 items."
            case .desktopMismatch:
                return "Finder could not confirm a Desktop selection. Select the Desktop items again."
            case .invalidDirectory:
                return "Choose a regular Finder folder."
            case .invalidURL, .invalidReply, .appleEvent:
                return "Finder could not return local file URLs. Try again in a regular Finder folder."
            }
        }
    }
}
