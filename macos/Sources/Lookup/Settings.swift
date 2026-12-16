import AppKit
import LookupCore
import ServiceManagement
import SwiftUI

@MainActor
final class SettingsModel: ObservableObject {
    @Published var shortcut: Shortcut? = Shortcut.load()
    @Published var shortcutError: String?
    @Published var liveTextShortcut: Shortcut? = Shortcut.loadLiveText()
    @Published var liveTextShortcutError: String?
    @Published var trusted = Selection.isTrusted
    @Published var screenCaptureGranted = ScreenCapture.isGranted
    @Published var loginItem = SMAppService.mainApp.status
    @Published var entries: Int?
    @Published var rebuilding: String?
    @Published var historyCount = 0
    @Published var vietnameseDictionary: String?
    @Published var japaneseDictionary: String?

    let engine: Engine
    /// Registers the shortcut and reports whether the system accepted it.
    var onShortcutChange: (Shortcut?) -> Bool = { _ in true }
    var onLiveTextShortcutChange: (Shortcut?) -> Bool = { _ in true }
    var onRecording: (Bool) -> Void = { _ in }
    private var timer: Timer?

    init(engine: Engine) {
        self.engine = engine
        refresh()
    }

    func refresh() {
        trusted = Selection.isTrusted
        screenCaptureGranted = ScreenCapture.isGranted
        loginItem = SMAppService.mainApp.status
        entries = engine.entryCount()
        historyCount = engine.history.read().count
        vietnameseDictionary = engine.vietnameseDictionary.displayName
        japaneseDictionary = engine.systemDictionary.displayName
    }

    /// The Accessibility, Screen Recording and Login Items grants happen in
    /// System Settings, so watch for them while the window is open rather than
    /// asking for a reopen.
    func startWatching() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.trusted = Selection.isTrusted
                self?.screenCaptureGranted = ScreenCapture.isGranted
                self?.loginItem = SMAppService.mainApp.status
            }
        }
    }

    func stopWatching() {
        timer?.invalidate()
        timer = nil
    }

    /// Saved only once the system has accepted it. A combination another app
    /// holds is refused, and the working shortcut is put back.
    func setShortcut(_ new: Shortcut?) {
        if onShortcutChange(new) {
            shortcut = new
            shortcutError = nil
            Shortcut.save(new)
        } else {
            _ = onShortcutChange(shortcut)
            shortcutError = L("settings.shortcut.taken", "%@ is taken by another app. Choose another.", new?.display ?? "")
            NSSound.beep()
        }
    }

    func setLiveTextShortcut(_ new: Shortcut?) {
        if onLiveTextShortcutChange(new) {
            liveTextShortcut = new
            liveTextShortcutError = nil
            Shortcut.saveLiveText(new)
        } else {
            _ = onLiveTextShortcutChange(liveTextShortcut)
            liveTextShortcutError = L("settings.shortcut.taken", "%@ is taken by another app. Choose another.", new?.display ?? "")
            NSSound.beep()
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSSound.beep()
        }
        loginItem = SMAppService.mainApp.status
    }

    func rebuild() {
        guard rebuilding == nil else { return }
        rebuilding = L("setup.starting", "Starting…")
        let setup = Setup(paths: engine.paths)
        Task {
            do {
                try await setup.run { step in
                    Task { @MainActor in self.rebuilding = step.message }
                }
                engine.reopen()
                rebuilding = nil
            } catch {
                rebuilding = nil
                NSAlert(error: error).runModal()
            }
            refresh()
        }
    }

    func clearHistory() {
        engine.history.clear()
        refresh()
    }
}

/// Localized via standard macOS `.lproj` resources (`en` and `vi`).
struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @AppStorage("wikipedia") private var wikipedia = true
    @AppStorage("hanViet") private var hanViet = true
    @AppStorage("copyFallback") private var copyFallback = true

    var body: some View {
        Form {
            Section {
                LabeledContent(L("settings.shortcut", "Shortcut")) {
                    ShortcutRecorder(shortcut: model.shortcut, onChange: model.setShortcut, onRecording: model.onRecording)
                        .frame(width: 150, height: 24)
                }
                if let error = model.shortcutError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .settingsFootnote()
                }
                LabeledContent(L("settings.liveTextShortcut", "Look up on screen")) {
                    ShortcutRecorder(shortcut: model.liveTextShortcut, onChange: model.setLiveTextShortcut, onRecording: model.onRecording)
                        .frame(width: 150, height: 24)
                }
                if let error = model.liveTextShortcutError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .settingsFootnote()
                }
                Toggle(L("settings.openAtLogin", "Open at login"), isOn: Binding(
                    get: { model.loginItem == .enabled || model.loginItem == .requiresApproval },
                    set: model.setLaunchAtLogin))
                if model.loginItem == .requiresApproval {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("settings.loginApproval", "Waiting for your approval in System Settings › Login Items."))
                            .settingsFootnote()
                        Button(L("settings.openLoginItems", "Open Login Items…")) {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                }
            } footer: {
                Text(L("settings.general.footer",
                       "Select a word in any app and press the shortcut. Press it again, or Esc, to close."))
                    .settingsFootnote()
            }

            Section(L("settings.selectedText.header", "Selected Text")) {
                if model.trusted {
                    Label(L("settings.selectedText.trusted", "Lookup can read the text you select in other apps."),
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("settings.selectedText.untrusted",
                               "Allow Accessibility access so the shortcut can read the text you have selected."))
                        Text(L("settings.selectedText.untrustedFootnote",
                               "Without it, the shortcut opens an empty search, and the Services menu (Look Up in Lookup) still works in most apps."))
                            .settingsFootnote()
                        Button(L("settings.selectedText.openPrivacy", "Open Privacy & Security…")) {
                            Selection.requestTrust()
                            Selection.openPrivacySettings()
                        }
                    }
                }
                Toggle(L("settings.selectedText.copyFallback", "Copy the selection when an app does not share it"),
                       isOn: $copyFallback)
                Text(L("settings.selectedText.copyFallbackFootnote",
                       "Browsers and Electron apps often hide their selection. Lookup then presses ⌘C for you and puts your clipboard back afterwards."))
                    .settingsFootnote()
            }

            Section(L("settings.liveText.header", "Screen Live Text")) {
                if model.screenCaptureGranted {
                    Label(L("settings.liveText.granted", "Lookup can capture the screen for Live Text."),
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("settings.liveText.ungranted",
                               "Allow Screen Recording access to freeze the screen and look up words in videos or images with Live Text."))
                        Text(L("settings.liveText.ungrantedFootnote",
                               "Captures stay on your Mac and are discarded as soon as you close the overlay."))
                            .settingsFootnote()
                        Button(L("settings.liveText.openPrivacy", "Open Privacy & Security…")) {
                            ScreenCapture.requestAccess()
                            ScreenCapture.openPrivacySettings()
                        }
                    }
                }
            }

            Section {
                Toggle(L("settings.online.wikipedia", "Wikipedia summary"), isOn: $wikipedia)
                Toggle(L("settings.online.hanViet", "Hán-Việt from hvdic.thivien.net"), isOn: $hanViet)
            } header: {
                Text(L("settings.online.header", "Online"))
            } footer: {
                Text(L("settings.online.footer",
                       "The offline dictionaries always come first. With these on, your lookups are also sent to English Wikipedia and hvdic.thivien.net."))
                    .settingsFootnote()
            }

            Section(L("settings.dictionaries.header", "Dictionaries")) {
                LabeledContent(L("settings.dictionaries.vietnamese", "Vietnamese–English")) {
                    if let name = model.vietnameseDictionary {
                        Text(name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    } else {
                        Button(L("settings.dictionaries.openDictionary", "Open Dictionary…")) {
                            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Dictionary.app"))
                        }
                    }
                }
                if model.vietnameseDictionary == nil {
                    Text(L("settings.dictionaries.vietnameseFootnote",
                           "Enable “Vietnamese - English” in Dictionary.app Settings to fall back to Lạc Việt when the index has no entry."))
                        .settingsFootnote()
                }
                LabeledContent(L("settings.dictionaries.japanese", "Japanese–English")) {
                    if let name = model.japaneseDictionary {
                        Text(name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    } else {
                        Button(L("settings.dictionaries.openDictionary", "Open Dictionary…")) {
                            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Dictionary.app"))
                        }
                    }
                }
                if model.japaneseDictionary == nil {
                    Text(L("settings.dictionaries.japaneseFootnote",
                           "Enable “Japanese - English” in Dictionary.app Settings to look up Japanese."))
                        .settingsFootnote()
                }
                LabeledContent(L("settings.dictionaries.index", "Index")) {
                    if let rebuilding = model.rebuilding {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(rebuilding).lineLimit(1)
                        }
                    } else if let entries = model.entries {
                        Text(entries == 1
                             ? L("settings.dictionaries.entries.one", "%@ entry", entries.formatted())
                             : L("settings.dictionaries.entries.other", "%@ entries", entries.formatted()))
                    } else {
                        Text(L("settings.dictionaries.notDownloaded", "Not downloaded yet"))
                    }
                }
                HStack {
                    Button(L("settings.dictionaries.showInFinder", "Show in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([model.engine.paths.appDir])
                    }
                    Spacer()
                    Button(model.entries == nil
                           ? L("setup.download", "Download")
                           : L("settings.dictionaries.rebuildIndex", "Rebuild Index"),
                           action: model.rebuild)
                        .disabled(model.rebuilding != nil)
                }
                LabeledContent(L("settings.dictionaries.history", "History")) {
                    HStack {
                        Text(model.historyCount == 1
                             ? L("settings.dictionaries.words.one", "%@ word", model.historyCount.formatted())
                             : L("settings.dictionaries.words.other", "%@ words", model.historyCount.formatted()))
                            .foregroundStyle(.secondary)
                        Button(L("settings.dictionaries.clear", "Clear"), action: model.clearHistory)
                            .disabled(model.historyCount == 0)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500)
        .frame(minHeight: 420, idealHeight: Self.preferredHeight, maxHeight: Self.maxHeight)
    }

    static var maxHeight: CGFloat {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        let available = (screen?.visibleFrame.height ?? 900) - 80
        return max(420, available)
    }

    static var preferredHeight: CGFloat {
        min(maxHeight, 760)
    }
}

private extension View {
    func settingsFootnote() -> some View {
        font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Shortcut recorder

struct ShortcutRecorder: NSViewRepresentable {
    var shortcut: Shortcut?
    var onChange: (Shortcut?) -> Void
    var onRecording: (Bool) -> Void

    func makeNSView(context: Context) -> RecorderButton {
        let button = RecorderButton()
        button.onChange = onChange
        button.onRecording = onRecording
        button.shortcut = shortcut
        return button
    }

    func updateNSView(_ button: RecorderButton, context: Context) {
        button.onChange = onChange
        button.onRecording = onRecording
        button.shortcut = shortcut
    }
}

/// Click, then type the shortcut. Esc cancels; Delete clears it.
final class RecorderButton: NSButton {
    var onChange: (Shortcut?) -> Void = { _ in }
    var onRecording: (Bool) -> Void = { _ in }
    var shortcut: Shortcut? { didSet { updateTitle() } }
    private var recording = false { didSet { updateTitle(); onRecording(recording) } }

    init() {
        super.init(frame: .zero)
        bezelStyle = .push
        controlSize = .regular
        target = self
        action = #selector(toggle)
        updateTitle()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    @objc private func toggle() {
        recording.toggle()
        if recording { window?.makeFirstResponder(self) }
    }

    private func updateTitle() {
        title = recording ? L("settings.shortcut.type", "Type…")
            : (shortcut?.display ?? L("settings.shortcut.record", "Record"))
    }

    override func keyDown(with event: NSEvent) {
        guard recording else { return super.keyDown(with: event) }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags.isEmpty && Int(event.keyCode) == 53 {  // Esc
            recording = false
        } else if flags.isEmpty && (event.keyCode == 51 || event.keyCode == 117) {  // Delete
            recording = false
            onChange(nil)
        } else if let new = Shortcut(event: event) {
            recording = false
            onChange(new)
        } else {
            NSSound.beep()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘-combinations arrive here, not in keyDown.
        guard recording, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func resignFirstResponder() -> Bool {
        if recording { recording = false }
        return super.resignFirstResponder()
    }
}
