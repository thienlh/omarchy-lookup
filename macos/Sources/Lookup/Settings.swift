import AppKit
import LookupCore
import ServiceManagement
import SwiftUI

@MainActor
final class SettingsModel: ObservableObject {
    @Published var shortcut: Shortcut? = Shortcut.load()
    @Published var shortcutError: String?
    @Published var trusted = Selection.isTrusted
    @Published var loginItem = SMAppService.mainApp.status
    @Published var entries: Int?
    @Published var rebuilding: String?
    @Published var historyCount = 0
    @Published var japaneseDictionary: String?

    let engine: Engine
    /// Registers the shortcut and reports whether the system accepted it.
    var onShortcutChange: (Shortcut?) -> Bool = { _ in true }
    var onRecording: (Bool) -> Void = { _ in }
    private var timer: Timer?

    init(engine: Engine) {
        self.engine = engine
        refresh()
    }

    func refresh() {
        trusted = Selection.isTrusted
        loginItem = SMAppService.mainApp.status
        entries = engine.entryCount()
        historyCount = engine.history.read().count
        japaneseDictionary = engine.systemDictionary.displayName
    }

    /// The Accessibility and Login Items grants happen in System Settings, so
    /// watch for them while the window is open rather than asking for a reopen.
    func startWatching() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.trusted = Selection.isTrusted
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
            shortcutError = "\(new?.display ?? "") đang được ứng dụng khác dùng / is taken by another app. "
                + "Chọn tổ hợp khác / Choose another."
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
        rebuilding = "Đang bắt đầu / Starting…"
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

/// Labels are Vietnamese / English, like every other user-facing string here.
struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @AppStorage("wikipedia") private var wikipedia = true
    @AppStorage("hanViet") private var hanViet = true
    @AppStorage("copyFallback") private var copyFallback = true

    var body: some View {
        Form {
            Section {
                LabeledContent("Phím tắt / Shortcut") {
                    ShortcutRecorder(shortcut: model.shortcut, onChange: model.setShortcut, onRecording: model.onRecording)
                        .frame(width: 150, height: 24)
                }
                if let error = model.shortcutError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .settingsFootnote()
                }
                Toggle("Mở khi đăng nhập / Open at login", isOn: Binding(
                    get: { model.loginItem == .enabled || model.loginItem == .requiresApproval },
                    set: model.setLaunchAtLogin))
                if model.loginItem == .requiresApproval {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Cần cho phép trong Cài đặt hệ thống › Mục đăng nhập.\n"
                            + "Waiting for your approval in System Settings › Login Items.")
                            .settingsFootnote()
                        Button("Mở Mục đăng nhập / Open Login Items…") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                }
            } footer: {
                Text("Chọn một từ ở bất kỳ ứng dụng nào rồi bấm phím tắt. Bấm lại, hoặc Esc, để đóng.\n"
                    + "Select a word in any app and press the shortcut. Press it again, or Esc, to close.")
                    .settingsFootnote()
            }

            Section("Chữ đang chọn / Selected Text") {
                if model.trusted {
                    Label("Lookup đọc được chữ bạn chọn ở ứng dụng khác.\n"
                        + "Lookup can read the text you select in other apps.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Cho phép Trợ năng để phím tắt đọc được chữ bạn đã chọn.\n"
                            + "Allow Accessibility access so the shortcut can read the text you have selected.")
                        Text("Nếu không, phím tắt mở ô tìm trống; menu Dịch vụ (Look Up in Lookup) vẫn dùng được.\n"
                            + "Without it, the shortcut opens an empty search, and the Services menu (Look Up in Lookup) still works in most apps.")
                            .settingsFootnote()
                        Button("Mở Quyền riêng tư / Open Privacy & Security…") {
                            Selection.requestTrust()
                            Selection.openPrivacySettings()
                        }
                    }
                }
                Toggle("Sao chép khi ứng dụng không chia sẻ / Copy the selection when an app does not share it",
                       isOn: $copyFallback)
                Text("Trình duyệt và ứng dụng Electron thường giấu chữ đang chọn. Khi đó Lookup bấm ⌘C giúp bạn rồi trả lại clipboard.\n"
                    + "Browsers and Electron apps often hide their selection. Lookup then presses ⌘C for you and puts your clipboard back afterwards.")
                    .settingsFootnote()
            }

            Section {
                Toggle("Tóm tắt Wikipedia / Wikipedia summary", isOn: $wikipedia)
                Toggle("Hán-Việt từ / from hvdic.thivien.net", isOn: $hanViet)
            } header: {
                Text("Trực tuyến / Online")
            } footer: {
                Text("Từ điển offline luôn đứng trước. Khi bật, từ bạn tra cũng được gửi tới Wikipedia tiếng Anh và hvdic.thivien.net.\n"
                    + "The offline dictionaries always come first. With these on, your lookups are also sent to English Wikipedia and hvdic.thivien.net.")
                    .settingsFootnote()
            }

            Section("Từ điển / Dictionaries") {
                LabeledContent("Anh-Nhật / Nhật-Anh") {
                    if let name = model.japaneseDictionary {
                        Text(name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    } else {
                        Button("Mở Từ điển / Open Dictionary…") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Dictionary.app"))
                        }
                    }
                }
                if model.japaneseDictionary == nil {
                    Text("Bật “Japanese - English” trong cài đặt của ứng dụng Từ điển (Dictionary.app) để tra tiếng Nhật.\n"
                        + "Enable “Japanese - English” in Dictionary.app Settings to look up Japanese.")
                        .settingsFootnote()
                }
                LabeledContent("Chỉ mục / Index") {
                    if let rebuilding = model.rebuilding {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(rebuilding).lineLimit(1)
                        }
                    } else if let entries = model.entries {
                        Text("\(entries.formatted()) mục / entries")
                    } else {
                        Text("Chưa tải / Not downloaded yet")
                    }
                }
                HStack {
                    Button("Mở trong Finder / Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([model.engine.paths.appDir])
                    }
                    Spacer()
                    Button(model.entries == nil ? "Tải về / Download" : "Lập lại chỉ mục / Rebuild Index", action: model.rebuild)
                        .disabled(model.rebuilding != nil)
                }
                LabeledContent("Lịch sử / History") {
                    HStack {
                        Text("\(model.historyCount) từ / words").foregroundStyle(.secondary)
                        Button("Xoá / Clear", action: model.clearHistory)
                            .disabled(model.historyCount == 0)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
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
        title = recording ? "Gõ phím / Type…" : (shortcut?.display ?? "Ghi / Record")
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
