import Carbon
import Foundation

enum HotKeyPreset: String, CaseIterable, Identifiable {
    case controlOptionS = "controlOptionS"
    case controlOptionH = "controlOptionH"
    case controlOptionSpace = "controlOptionSpace"
    case commandShiftBackslash = "commandShiftBackslash"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .controlOptionS:
            return "⌃⌥S (Control + Option + S)"
        case .controlOptionH:
            return "⌃⌥H (Control + Option + H)"
        case .controlOptionSpace:
            return "⌃⌥Space (Control + Option + Space)"
        case .commandShiftBackslash:
            return "⌘⇧\\ (Command + Shift + \\)"
        }
    }

    var keyCode: UInt32 {
        switch self {
        case .controlOptionS:
            return UInt32(kVK_ANSI_S)
        case .controlOptionH:
            return UInt32(kVK_ANSI_H)
        case .controlOptionSpace:
            return UInt32(kVK_Space)
        case .commandShiftBackslash:
            return UInt32(kVK_ANSI_Backslash)
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .controlOptionS, .controlOptionH, .controlOptionSpace:
            return UInt32(controlKey | optionKey)
        case .commandShiftBackslash:
            return UInt32(cmdKey | shiftKey)
        }
    }
}

/// 基于 Carbon RegisterEventHotKey 的零权限全局快捷键管理器
@MainActor
final class GlobalHotKeyManager {
    private static let signature: OSType = 0x53544F57 // 'STOW'
    private static let hotKeyIDValue: UInt32 = 1

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private let onTrigger: @MainActor () -> Void

    init(onTrigger: @escaping @MainActor () -> Void) {
        self.onTrigger = onTrigger
        installEventHandler()
    }

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    func update(enabled: Bool, preset: HotKeyPreset) {
        unregister()
        guard enabled else { return }
        register(preset: preset)
    }

    private func installEventHandler() {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let userData = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }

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

            guard status == noErr,
                  hotKeyID.signature == GlobalHotKeyManager.signature,
                  hotKeyID.id == GlobalHotKeyManager.hotKeyIDValue
            else {
                return OSStatus(eventNotHandledErr)
            }

            let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in
                manager.onTrigger()
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventSpec,
            userData,
            &eventHandlerRef
        )
    }

    private func register(preset: HotKeyPreset) {
        let hotKeyID = EventHotKeyID(
            signature: Self.signature,
            id: Self.hotKeyIDValue
        )

        RegisterEventHotKey(
            preset.keyCode,
            preset.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    private func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
    }
}
