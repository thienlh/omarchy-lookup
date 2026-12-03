import AppKit
import LookupCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let engine = Engine()
    private lazy var controller = LookupController(engine: engine)
    private lazy var settings = SettingsModel(engine: engine)
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var hotKey: HotKey?

    func applicationWillFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["wikipedia": true, "hanViet": true, "copyFallback": true])
        NSApp.mainMenu = mainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "character.book.closed", accessibilityDescription: "Lookup")
        item.menu = statusMenu()
        item.behavior = .removalAllowed
        statusItem = item

        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        registerHotKey(Shortcut.load())
        settings.onShortcutChange = { [weak self] in self?.registerHotKey($0) ?? false }
        settings.onRecording = { [weak self] recording in
            // Carbon would swallow the combination before the recorder saw it.
            if recording { self?.hotKey = nil } else { self?.registerHotKey(Shortcut.load()) }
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

    /// Toggles, like Spotlight: pressed while the panel is up, it closes.
    private func hotKeyPressed() {
        if controller.isShown {
            controller.close()
            return
        }
        Task {
            let selected = await Selection.read(copyFallback: UserDefaults.standard.bool(forKey: "copyFallback"))
            controller.show(query: selected.flatMap { cleanQuery($0).isEmpty ? nil : $0 })
        }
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

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: settings)))
            window.title = "Cài đặt / Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            settingsWindow = window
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
            string: """
                Anh-Việt and Việt-Anh from the Open Vietnamese Dictionary Project; \
                Anh-Nhật is EJ-GENE95. Both are downloaded on first run, not bundled. \
                Online sections come from English Wikipedia (CC BY-SA 4.0) and hvdic.thivien.net.
                """,
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    // MARK: - Menus

    private func statusMenu() -> NSMenu {
        let menu = NSMenu()
        let look = menu.addItem(withTitle: "Look Up…", action: #selector(showLookup(_:)), keyEquivalent: "")
        look.tag = 1
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings(_:)), keyEquivalent: ",")
        menu.addItem(withTitle: "About Lookup", action: #selector(showAbout(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Lookup", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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
            item("About Lookup", #selector(showAbout(_:)), ""),
            .separator(),
            item("Settings…", #selector(showSettings(_:)), ","),
            .separator(),
            item("Quit Lookup", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            item("Find…", #selector(NSResponder.performTextFinderAction(_:)), "f",
                 tag: NSTextFinder.Action.showFindInterface.rawValue),
            item("Find Next", #selector(NSResponder.performTextFinderAction(_:)), "g",
                 tag: NSTextFinder.Action.nextMatch.rawValue),
        ])
        submenu("Window", [item("Close", #selector(NSWindow.performClose(_:)), "w")])
        return main
    }
}
