import AppKit
import LookupCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let engine = Engine()
    private lazy var controller = LookupController(engine: engine)
    private lazy var liveText = LiveTextController()
    private lazy var settings = SettingsModel(engine: engine)
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var hotKey: HotKey?
    private var liveTextHotKey: HotKey?

    func applicationWillFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["wikipedia": true, "hanViet": true, "copyFallback": true])
        NSApp.mainMenu = mainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.statusBarIcon()
        item.menu = statusMenu()
        item.behavior = .removalAllowed
        statusItem = item

        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        liveText.onLookUp = { [weak self] text in
            self?.controller.show(query: text)
        }
        liveText.onCancel = { [weak self] in
            self?.controller.show(query: nil)
        }
        liveText.onNeedsPermission = { [weak self] in
            self?.showSettings(nil)
        }
        registerHotKey(Shortcut.load())
        registerLiveTextHotKey(Shortcut.loadLiveText())
        settings.onShortcutChange = { [weak self] in self?.registerHotKey($0) ?? false }
        settings.onLiveTextShortcutChange = { [weak self] in self?.registerLiveTextHotKey($0) ?? false }
        settings.onRecording = { [weak self] recording in
            // Carbon would swallow the combination before the recorder saw it.
            if recording {
                self?.hotKey = nil
                self?.liveTextHotKey = nil
            } else {
                self?.registerHotKey(Shortcut.load())
                self?.registerLiveTextHotKey(Shortcut.loadLiveText())
            }
        }

        // First launch: show the setup right away rather than wait to be found
        // in the menu bar.
        if !engine.hasIndex { controller.show() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Opening the app again from Finder or Spotlight brings up the panel.
        controller.show()
        return false
    }

    /// `lookup:serendipity` or `lookup://serendipity`, for Shortcuts, Raycast,
    /// Alfred and `open`.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return }
        let word = components.queryItems?.first(where: { $0.name == "q" })?.value
            ?? ((components.host ?? "") + components.path)
        controller.show(query: word.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    // MARK: - Shortcut

    /// False when the system refuses the combination, e.g. another app holds it.
    @discardableResult
    private func registerHotKey(_ shortcut: Shortcut?) -> Bool {
        hotKey = nil
        if let shortcut {
            hotKey = HotKey(shortcut) { [weak self] in self?.hotKeyPressed() }
            if hotKey == nil { return false }
        }
        if let item = statusItem?.menu?.item(withTag: 1) {
            item.keyEquivalent = shortcut?.keyEquivalent ?? ""
            item.keyEquivalentModifierMask = shortcut?.flags ?? []
        }
        return true
    }

    /// False when the system refuses the combination, e.g. another app holds it.
    @discardableResult
    private func registerLiveTextHotKey(_ shortcut: Shortcut?) -> Bool {
        liveTextHotKey = nil
        if let shortcut {
            liveTextHotKey = HotKey(shortcut) { [weak self] in self?.liveTextHotKeyPressed() }
            if liveTextHotKey == nil { return false }
        }
        if let item = statusItem?.menu?.item(withTag: 2) {
            item.keyEquivalent = shortcut?.keyEquivalent ?? ""
            item.keyEquivalentModifierMask = shortcut?.flags ?? []
        }
        return true
    }

    /// Toggles, like Spotlight: pressed while the panel or Live Text overlay
    /// is up, it closes. When watching YouTube with nothing selected, launches
    /// Live Text on screen directly.
    private func hotKeyPressed() {
        if liveText.isShown {
            liveText.close()
            return
        }
        if controller.isShown {
            controller.close()
            return
        }
        Task {
            switch await Selection.read(copyFallback: UserDefaults.standard.bool(forKey: "copyFallback")) {
            case .text(let selected):
                controller.show(query: cleanQuery(selected).isEmpty ? nil : selected)
            case .liveText where ScreenCapture.isSupported:
                liveText.start()
            case .liveText, .empty:
                controller.show(query: nil)
            }
        }
    }

    private func liveTextHotKeyPressed() {
        if liveText.isShown {
            liveText.close()
            return
        }
        if controller.isShown { controller.close() }
        liveText.start()
    }

    // MARK: - Services

    /// Services › Look Up in Lookup. Needs no permission at all: the app
    /// hands us the selection itself.
    @objc func lookUp(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let text = pasteboard.string(forType: .string) else { return }
        controller.show(query: text)
    }

    // MARK: - Actions

    @objc func showLookup(_ sender: Any?) {
        controller.show()
    }

    @objc func showLiveText(_ sender: Any?) {
        if controller.isShown { controller.close() }
        liveText.start()
    }

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let hosting = NSHostingController(rootView: SettingsView(model: settings))
            let window = NSWindow(contentViewController: hosting)
            window.title = L("settings.windowTitle", "Settings")
            window.styleMask = [.titled, .closable, .resizable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            let maxH = SettingsView.maxHeight
            window.contentMinSize = NSSize(width: 500, height: 420)
            window.contentMaxSize = NSSize(width: 500, height: maxH)
            window.setContentSize(NSSize(width: 500, height: min(SettingsView.preferredHeight, maxH)))
            window.center()
            settingsWindow = window
        } else if let window = settingsWindow {
            let maxH = SettingsView.maxHeight
            window.contentMaxSize = NSSize(width: 500, height: maxH)
            if window.contentLayoutRect.height > maxH {
                window.setContentSize(NSSize(width: 500, height: maxH))
            }
        }
        settings.startWatching()
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) == settingsWindow { settings.stopWatching() }
    }

    @objc func showAbout(_ sender: Any?) {
        let credits = NSAttributedString(
            string: L("about.credits", """
                Anh-Việt and Việt-Anh from the Open Vietnamese Dictionary Project (downloaded on first run, not bundled). \
                Japanese–English uses macOS’s built-in Dictionary. \
                Online sections come from English Wikipedia (CC BY-SA 4.0) and hvdic.thivien.net.
                """),
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    // MARK: - Menus

    /// The `book.closed` symbol with a rounded "V" on the cover instead of
    /// `character.book.closed`'s "A", matched to the menu bar's 13pt medium metrics.
    private static func statusBarIcon() -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        guard let book = NSImage(systemSymbolName: "book.closed", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        else { return nil }
        let image = NSImage(size: book.size, flipped: false) { rect in
            book.draw(in: rect)
            let fontSize = rect.height * 0.45
            let base = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
            let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: fontSize) } ?? base
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "V", attributes: [
                .font: font,
                .foregroundColor: NSColor.black,
            ]))
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            guard let ctx = NSGraphicsContext.current?.cgContext else { return true }
            let center = CGPoint(x: rect.minX + rect.width * (7.75 / 14.0), y: rect.minY + rect.height * (9.5 / 16.0))
            ctx.textPosition = CGPoint(x: center.x - bounds.midX, y: center.y - bounds.midY)
            CTLineDraw(line, ctx)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Lookup"
        return image
    }

    private func statusMenu() -> NSMenu {
        let menu = NSMenu()
        let look = menu.addItem(withTitle: L("menu.lookUp", "Look Up…"), action: #selector(showLookup(_:)), keyEquivalent: "")
        look.tag = 1
        let screen = menu.addItem(
            withTitle: L("menu.lookUpOnScreen", "Look Up on Screen…"),
            action: #selector(showLiveText(_:)),
            keyEquivalent: "")
        screen.tag = 2
        menu.addItem(.separator())
        menu.addItem(withTitle: L("menu.settings", "Settings…"), action: #selector(showSettings(_:)), keyEquivalent: ",")
        menu.addItem(withTitle: L("menu.about", "About Lookup"), action: #selector(showAbout(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: L("menu.quit", "Quit Lookup"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        return menu
    }

    /// An accessory app has no menu bar of its own, but key equivalents still
    /// go through this menu while its windows are key: without an Edit menu
    /// ⌘C and ⌘A would do nothing in the panel or Settings.
    private func mainMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        }
        func item(_ title: String, _ action: Selector?, _ key: String, _ mask: NSEvent.ModifierFlags = .command, tag: Int = 0)
            -> NSMenuItem
        {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = mask
            item.tag = tag
            return item
        }
        submenu("Lookup", [
            item(L("menu.about", "About Lookup"), #selector(showAbout(_:)), ""),
            .separator(),
            item(L("menu.settings", "Settings…"), #selector(showSettings(_:)), ","),
            .separator(),
            item(L("menu.quit", "Quit Lookup"), #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu(L("menu.edit", "Edit"), [
            item(L("menu.undo", "Undo"), Selector(("undo:")), "z"),
            item(L("menu.redo", "Redo"), Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item(L("menu.cut", "Cut"), #selector(NSText.cut(_:)), "x"),
            item(L("menu.copy", "Copy"), #selector(NSText.copy(_:)), "c"),
            item(L("menu.paste", "Paste"), #selector(NSText.paste(_:)), "v"),
            item(L("menu.selectAll", "Select All"), #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            item(L("menu.find", "Find…"), #selector(NSResponder.performTextFinderAction(_:)), "f",
                 tag: NSTextFinder.Action.showFindInterface.rawValue),
            item(L("menu.findNext", "Find Next"), #selector(NSResponder.performTextFinderAction(_:)), "g",
                 tag: NSTextFinder.Action.nextMatch.rawValue),
        ])
        submenu(L("menu.window", "Window"), [item(L("menu.close", "Close"), #selector(NSWindow.performClose(_:)), "w")])
        return main
    }
}
