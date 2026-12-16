import AppKit
import Carbon.HIToolbox

/// A global keyboard shortcut. Stored as the virtual key code plus Cocoa
/// modifier flags, with the key's label captured when it was recorded so the
/// display matches the user's keyboard layout.
struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt
    var key: String

    /// ⌃⌥⌘D: the system's Look Up is ⌃⌘D, and ⌃⌥D and ⌥⌘D are taken by
    /// window managers and the Dock.
    static let standard = Shortcut(
        keyCode: UInt32(kVK_ANSI_D), modifiers: NSEvent.ModifierFlags([.control, .option, .command]).rawValue, key: "D")

    /// ⌃⌥⌘L: freezes the screen with Apple Live Text to select any word on screen.
    static let standardLiveText = Shortcut(
        keyCode: UInt32(kVK_ANSI_L), modifiers: NSEvent.ModifierFlags([.control, .option, .command]).rawValue, key: "L")

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    var carbonModifiers: UInt32 {
        var out: UInt32 = 0
        if flags.contains(.command) { out |= UInt32(cmdKey) }
        if flags.contains(.option) { out |= UInt32(optionKey) }
        if flags.contains(.control) { out |= UInt32(controlKey) }
        if flags.contains(.shift) { out |= UInt32(shiftKey) }
        return out
    }

    var display: String {
        var s = ""
        if flags.contains(.control) { s += "⌃" }
        if flags.contains(.option) { s += "⌥" }
        if flags.contains(.shift) { s += "⇧" }
        if flags.contains(.command) { s += "⌘" }
        return s + key
    }

    var keyEquivalent: String { key.count == 1 ? key.lowercased() : "" }

    init(keyCode: UInt32, modifiers: UInt, key: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.key = key
    }

    /// From a key-down in the recorder. Nil without ⌃ or ⌥: a bare letter
    /// would eat that letter everywhere, and ⌘ or ⌘⇧ alone is where apps keep
    /// their own commands, so a global ⌘W would close nothing ever again.
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard !flags.intersection([.option, .control]).isEmpty else { return nil }
        let code = Int(event.keyCode)
        let named: [Int: String] = [
            kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
            kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
            kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
            kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        ]
        let label = named[code] ?? event.charactersIgnoringModifiers?.uppercased() ?? ""
        guard !label.isEmpty, code != kVK_Escape else { return nil }
        self.init(keyCode: UInt32(code), modifiers: flags.rawValue, key: label)
    }

    static func load(key: String = "shortcut", disabledKey: String = "shortcutDisabled", default fallback: Shortcut = .standard) -> Shortcut? {
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: key) else {
            return defaults.bool(forKey: disabledKey) ? nil : fallback
        }
        return try? JSONDecoder().decode(Shortcut.self, from: data)
    }

    static func save(_ shortcut: Shortcut?, key: String = "shortcut", disabledKey: String = "shortcutDisabled") {
        let defaults = UserDefaults.standard
        if let shortcut, let data = try? JSONEncoder().encode(shortcut) {
            defaults.set(data, forKey: key)
            defaults.set(false, forKey: disabledKey)
        } else {
            defaults.removeObject(forKey: key)
            defaults.set(true, forKey: disabledKey)
        }
    }

    static func loadLiveText() -> Shortcut? {
        load(key: "liveTextShortcut", disabledKey: "liveTextShortcutDisabled", default: .standardLiveText)
    }

    static func saveLiveText(_ shortcut: Shortcut?) {
        save(shortcut, key: "liveTextShortcut", disabledKey: "liveTextShortcutDisabled")
    }
}

/// Carbon's RegisterEventHotKey: the one global-shortcut API that needs no
/// Accessibility permission and works while another app is frontmost.
final class HotKey {
    private static var handler: EventHandlerRef?
    private static var nextID: UInt32 = 1
    private static var actions: [UInt32: () -> Void] = [:]
    private let id: UInt32
    private var ref: EventHotKeyRef?

    init?(_ shortcut: Shortcut, action: @escaping () -> Void) {
        let id = HotKey.nextID
        HotKey.nextID += 1
        self.id = id
        HotKey.installHandler()
        let hotKeyID = EventHotKeyID(signature: OSType(0x4C4B_5550), id: id)  // 'LKUP'
        let status = RegisterEventHotKey(
            shortcut.keyCode, shortcut.carbonModifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if status != noErr { return nil }
        HotKey.actions[id] = action
    }

    deinit {
        HotKey.actions.removeValue(forKey: id)
        if let ref { UnregisterEventHotKey(ref) }
    }

    private static func installHandler() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID)
            guard status == noErr else { return noErr }
            let id = hotKeyID.id
            DispatchQueue.main.async { HotKey.actions[id]?() }
            return noErr
        }, 1, &spec, nil, &handler)
    }
}
