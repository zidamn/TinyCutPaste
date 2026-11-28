import AppKit
import ApplicationServices

enum ShortcutPolicy {
    static let modifiers: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]

    static func candidate(code: Int64, flags: CGEventFlags) -> Bool {
        return (code == 7 || code == 9) && flags.intersection(modifiers) == .maskCommand
    }

    static func copies(code: Int64, flags: CGEventFlags) -> Bool {
        code == 8 && flags.intersection(modifiers) == .maskCommand
    }
}

final class FinderKeyboard {
    private let owner: NativeCoordinator
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var suppressedKeys = Set<Int64>()

    init(owner: NativeCoordinator) { self.owner = owner }
    var running: Bool { FinderPermissions.granted && (tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false) }

    func start() -> Bool {
        guard FinderPermissions.granted else { stop(); return false }
        if let tap { CGEvent.tapEnable(tap: tap, enable: true); return running }
        let types: [CGEventType] = [.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                return Unmanaged<FinderKeyboard>.fromOpaque(context).takeUnretainedValue().handle(type, event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap, let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else { return false }
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return running
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil; suppressedKeys.removeAll()
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            suppressedKeys.removeAll(); owner.cancel()
            if let tap, FinderPermissions.granted { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if [.leftMouseDown, .rightMouseDown, .scrollWheel].contains(type) {
            owner.userInput(); return Unmanaged.passUnretained(event)
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp {
            if suppressedKeys.remove(code) != nil { return nil }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        let repeatKey = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if repeatKey, suppressedKeys.contains(code) { return nil }
        owner.userInput()
        // Cheap filters precede every AX or pasteboard call. No normal text,
        // clipboard contents or keystrokes are logged or retained.
        if ShortcutPolicy.copies(code: code, flags: event.flags) { owner.cancel() }
        let moveFlags: CGEventFlags = [.maskCommand, .maskAlternate]
        if code == 9, event.flags.intersection(ShortcutPolicy.modifiers) == moveFlags,
           NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" {
            owner.cancel() // An explicit native move also consumes our pending Cut.
        }
        if code == 9, !owner.activeCut { return Unmanaged.passUnretained(event) }
        guard ShortcutPolicy.candidate(code: code, flags: event.flags), let focus = FinderFocus.capture() else {
            return Unmanaged.passUnretained(event)
        }
        if code == 7 {
            guard !repeatKey, owner.beginKeyboardCut(focus: focus) else {
                suppressedKeys.insert(code); return nil
            }
            suppressedKeys.insert(code)
            return nil
        }
        guard owner.keyboardPaste(focus: focus) else { return Unmanaged.passUnretained(event) }
        suppressedKeys.insert(code)
        return nil // Finder receives native Move Item Here, or a guarded deferred paste.
    }
}
