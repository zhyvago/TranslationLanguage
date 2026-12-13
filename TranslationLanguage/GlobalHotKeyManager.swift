import Carbon.HIToolbox
import Foundation

public nonisolated enum HotKeyAction: UInt32, Sendable {
    case translateToHUD = 1      // ⌥⌘T
    case translateAndReplace = 2 // ⌥⌘R
}

private nonisolated func hotKeyEventHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr, let action = HotKeyAction(rawValue: hotKeyID.id) else {
        return status
    }

    Task { @MainActor in
        GlobalHotKeyManager.shared.handle(action)
    }
    return noErr
}

@MainActor
final class GlobalHotKeyManager {
    static let shared = GlobalHotKeyManager()

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var onAction: ((HotKeyAction) -> Void)?

    private let signature: OSType = 0x53594E43 // "SYNC"

    private init() {}

    func register(onAction: @escaping (HotKeyAction) -> Void) {
        self.onAction = onAction
        unregister()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        InstallEventHandler(
            GetApplicationEventTarget(),
            hotKeyEventHandler,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )

        let modifiers = UInt32(cmdKey | optionKey)
        registerSingle(keyCode: UInt32(kVK_ANSI_T), modifiers: modifiers, action: .translateToHUD)
        registerSingle(keyCode: UInt32(kVK_ANSI_R), modifiers: modifiers, action: .translateAndReplace)
    }

    func unregister() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()

        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    fileprivate func handle(_ action: HotKeyAction) {
        onAction?(action)
    }

    private func registerSingle(keyCode: UInt32, modifiers: UInt32, action: HotKeyAction) {
        let hotKeyID = EventHotKeyID(signature: signature, id: action.rawValue)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs.append(ref)
        }
    }
}
