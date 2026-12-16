import AppKit
import ApplicationServices
import Carbon.HIToolbox
import LookupCore

/// Reads the text selected in whichever app is frontmost. Both ways need the
/// Accessibility permission; without it the shortcut opens an empty panel and
/// the Services menu is the permission-free route.
@MainActor
enum Selection {
    static var isTrusted: Bool { AXIsProcessTrusted() }
    private static var probedManualAXPIDs: Set<pid_t> = []

    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    enum Result: Equatable {
        case text(String)
        case liveText
        case empty
    }

    static func read(copyFallback: Bool) async -> Result {
        guard isTrusted, let initiatingPID = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            return .empty
        }
        if let text = accessibilitySelection() {
            if isYouTubeURL(text) { return .liveText }
            return isURL(text) ? .empty : .text(text)
        }
        // Chromium/Electron apps leave their accessibility tree off until
        // AXManualAccessibility is enabled; turn it on once per process and
        // re-read so web selections (including YouTube comments) work without ⌘C.
        if enableManualAccessibilityIfNeeded(pid: initiatingPID) {
            try? await Task.sleep(for: .milliseconds(100))
            // Abort if the user switched apps during the brief wait so we never
            // read or send ⌘C to a different app than the one invoked.
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == initiatingPID else {
                return .empty
            }
            if let text = accessibilitySelection() {
                if isYouTubeURL(text) { return .liveText }
                return isURL(text) ? .empty : .text(text)
            }
        }
        // On YouTube with nothing selected, jump straight to Live Text without
        // pressing ⌘C (which triggers the browser's Copy URL shortcut).
        if isWatchingYouTube(pid: initiatingPID) {
            return .liveText
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == initiatingPID else {
            return .empty
        }
        if copyFallback, let text = await copySelection(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if isYouTubeURL(text) { return .liveText }
            return isURL(text) ? .empty : .text(text)
        }
        return .empty
    }

    /// Enables Chromium/Electron's manual accessibility mode once per process.
    /// Returns true only when newly enabled so the caller can wait briefly for
    /// the renderer's AX tree to populate.
    private static func enableManualAccessibilityIfNeeded(pid: pid_t) -> Bool {
        guard !probedManualAXPIDs.contains(pid) else { return false }
        probedManualAXPIDs.insert(pid)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        return AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
    }

    /// Checks whether the frontmost window/web area is on YouTube via
    /// Accessibility so pressing the shortcut with nothing selected while
    /// watching YouTube can launch Live Text directly.
    ///
    /// Checks authoritative page URLs first (`AXWebArea.AXURL` — never a
    /// focused `AXLink`'s href — then `AXFocusedWindow.AXDocument`), and only
    /// falls back to the window title when no page URL is exposed.
    private static func isWatchingYouTube(pid: pid_t) -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        var elementValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &elementValue) == .success,
           let elementValue, CFGetTypeID(elementValue) == AXUIElementGetTypeID()
        {
            var current: AXUIElement? = (elementValue as! AXUIElement)
            for _ in 0..<12 {
                guard let el = current else { break }
                if axString(el, kAXRoleAttribute as CFString) == "AXWebArea" {
                    if let url = axURLString(el, kAXURLAttribute as CFString), !url.isEmpty {
                        return isYouTubeURL(url)
                    }
                    break
                }
                var parentValue: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentValue) == .success,
                      let parentValue, CFGetTypeID(parentValue) == AXUIElementGetTypeID()
                else { break }
                current = (parentValue as! AXUIElement)
            }
        }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var windowValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &windowValue) == .success,
              let windowValue, CFGetTypeID(windowValue) == AXUIElementGetTypeID()
        else { return false }
        let window = windowValue as! AXUIElement

        if let doc = axURLString(window, kAXDocumentAttribute as CFString), !doc.isEmpty {
            return isYouTubeURL(doc)
        }
        if let title = axString(window, kAXTitleAttribute as CFString) {
            return isYouTubeWindowTitle(title)
        }
        return false
    }

    private static func axString(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value as? String
    }

    private static func axURLString(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        if let url = value as? URL { return url.absoluteString }
        return value as? String
    }

    /// Reads the selection from the focused element or its enclosing AXWebArea.
    /// Native Cocoa views expose AXSelectedText; WebKit and Chromium expose
    /// web page selections via AXSelectedTextMarkerRange + AXStringForTextMarkerRange
    /// (even when focus stays on a separate element like YouTube's video player).
    private static func accessibilitySelection() -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var focusedValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedValue) == .success,
           let focusedValue, CFGetTypeID(focusedValue) == AXUIElementGetTypeID()
        {
            var current: AXUIElement? = (focusedValue as! AXUIElement)
            for _ in 0..<12 {
                guard let el = current else { break }
                if let text = selectedText(of: el) { return text }
                if axString(el, kAXRoleAttribute as CFString) == "AXWebArea" { break }
                var parentValue: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentValue) == .success,
                      let parentValue, CFGetTypeID(parentValue) == AXUIElementGetTypeID()
                else { break }
                current = (parentValue as! AXUIElement)
            }
        }
        return nil
    }

    private static func selectedText(of element: AXUIElement) -> String? {
        if let text = axString(element, kAXSelectedTextAttribute as CFString),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return text
        }
        var markerRange: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &markerRange) == .success,
           let markerRange
        {
            var textValue: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element, "AXStringForTextMarkerRange" as CFString, markerRange, &textValue) == .success,
               let text = textValue as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return text
            }
        }
        return nil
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
        // Ignore Finder file copies (which carry a file URL plus the filename as plain text).
        let text = types.contains(.fileURL) ? nil : pasteboard.string(forType: .string)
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
