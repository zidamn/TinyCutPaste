import AppKit
import Foundation

enum FinderMenuPort {
    static let name = "local.TinyCutPaste.menu.v1"
    static let statusMessage: Int32 = 1
    static let submitMessage: Int32 = 2
    static let maximumBytes = 1_048_576
}

/// Local per-user Mach message port owned directly by TinyCutPaste.app.
/// When the app quits, the port vanishes cleanly and Finder disables Paste.
final class FinderMenuServer {
    private let statusProvider: () -> MenuStatus
    private let commandHandler: (MenuCommand) -> Void
    private var port: CFMessagePort?
    private var runLoopSource: CFRunLoopSource?

    init(status: @escaping () -> MenuStatus, receive: @escaping (MenuCommand) -> Void) {
        self.statusProvider = status
        self.commandHandler = receive
    }

    deinit { stop() }

    @discardableResult
    func start() -> Bool {
        guard port == nil else { return true }
        var context = CFMessagePortContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: CFMessagePortCallBack = { _, messageID, data, info in
            guard let info else { return nil }
            let server = Unmanaged<FinderMenuServer>.fromOpaque(info).takeUnretainedValue()
            return server.handle(messageID: messageID, data: data as Data?)
        }
        guard let created = CFMessagePortCreateLocal(nil, FinderMenuPort.name as CFString, callback, &context, nil),
              let source = CFMessagePortCreateRunLoopSource(nil, created, 0) else {
            return false
        }
        self.port = created
        self.runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return true
    }

    func stop() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let port {
            CFMessagePortInvalidate(port)
            self.port = nil
        }
    }

    private func handle(messageID: Int32, data: Data?) -> Unmanaged<CFData>? {
        switch messageID {
        case FinderMenuPort.statusMessage:
            let status = statusProvider()
            guard let encoded = try? JSONEncoder().encode(status) else { return nil }
            return Unmanaged.passRetained(encoded as CFData)
        case FinderMenuPort.submitMessage:
            guard let data, data.count <= FinderMenuPort.maximumBytes,
                  let command = try? JSONDecoder().decode(MenuCommand.self, from: data),
                  command.validate() else {
                return Unmanaged.passRetained(Data([0]) as CFData)
            }
            commandHandler(command)
            return Unmanaged.passRetained(Data([1]) as CFData)
        default:
            return nil
        }
    }
}

/// Client used inside the sandboxed FinderSync extension.
enum FinderMenuClient {
    static func hasCut() -> Bool {
        guard let port = CFMessagePortCreateRemote(nil, FinderMenuPort.name as CFString) else { return false }
        var reply: Unmanaged<CFData>?
        let status = CFMessagePortSendRequest(
            port,
            FinderMenuPort.statusMessage,
            nil,
            0.2,
            0.2,
            CFRunLoopMode.defaultMode.rawValue,
            &reply
        )
        guard status == kCFMessagePortSuccess,
              let data = reply?.takeRetainedValue() as Data?,
              let menuStatus = try? JSONDecoder().decode(MenuStatus.self, from: data) else {
            return false
        }
        return menuStatus.canPaste(generation: NSPasteboard.general.changeCount)
    }

    static func send(_ command: MenuCommand) {
        guard let payload = try? JSONEncoder().encode(command),
              payload.count <= FinderMenuPort.maximumBytes,
              let port = CFMessagePortCreateRemote(nil, FinderMenuPort.name as CFString) else {
            return
        }
        var reply: Unmanaged<CFData>?
        _ = CFMessagePortSendRequest(
            port,
            FinderMenuPort.submitMessage,
            payload as CFData,
            1.0,
            1.0,
            CFRunLoopMode.defaultMode.rawValue,
            &reply
        )
        _ = reply?.takeRetainedValue()
    }
}
