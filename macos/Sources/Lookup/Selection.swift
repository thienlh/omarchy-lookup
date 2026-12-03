import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Reads the text selected in whichever app is frontmost. Both ways need the
/// Accessibility permission; without it the shortcut opens an empty panel and
/// the Services menu is the permission-free route.
enum Selection {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    static func read(copyFallback: Bool) async -> String? {
        guard isTrusted else { return nil }
        if let text = accessibilitySelection(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return copyFallback ? await copySelection() : nil
    }

    /// The focused element's AXSelectedText. Native Cocoa text supports it;
    /// browsers and Electron apps often do not, hence the copy fallback.
    private static func accessibilitySelection() -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return nil }
        var selected: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            focused as! AXUIElement, kAXSelectedTextAttribute as CFString, &selected) == .success
        else { return nil }
        return selected as? String
    }

    /// Send ⌘C to the frontmost app, read what it copied, then put the
    /// clipboard back the way it was.
    ///
    /// The pasteboard does not say who wrote to it, so anything that might not
    /// be the frontmost app's copy is refused: more than one change in the
    /// window, content marked concealed (password managers), or a source
    /// marker naming another app. In those cases nothing is looked up and the
    /// clipboard is left alone, since restoring would clobber the newer write.
    /// What is left is an unmarked write from elsewhere (Universal Clipboard)
    /// landing in the same 300ms instead of the app's copy, which cannot be
    /// told apart; ⌘C on a selection is near-instant, so the window is short.
    private static func copySelection() async -> String? {
        let pasteboard = NSPasteboard.general
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let saved = pasteboard.pasteboardItems?.map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        } ?? []
        let before = pasteboard.changeCount

        // A private source, so the modifiers still held from the shortcut do
        // not merge into the ⌘C.
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: down)
            event?.flags = .maskCommand
            event?.post(tap: .cgSessionEventTap)
        }

        for _ in 0..<20 where pasteboard.changeCount == before {
            try? await Task.sleep(for: .milliseconds(15))
        }
        let after = pasteboard.changeCount
        guard after == before + 1 else { return nil }  // nothing copied, or more than one writer
        let types = pasteboard.types ?? []
        if types.contains(concealed) { return nil }
        if let origin = pasteboard.string(forType: sourceMarker), origin != frontmost { return nil }
        let text = pasteboard.string(forType: .string)
        if pasteboard.changeCount == after {
            pasteboard.clearContents()
            if !saved.isEmpty { pasteboard.writeObjects(saved) }
        }
        return text
    }

    /// Conventions from nspasteboard.org that clipboard writers use to mark
    /// secrets and to name the app a copy came from.
    private static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static let sourceMarker = NSPasteboard.PasteboardType("org.nspasteboard.source")
}
