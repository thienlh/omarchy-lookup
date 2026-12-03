import AppKit
import LookupCore

/// A Spotlight-style floating panel. Non-activating, so summoning it over
/// another app leaves that app frontmost: the selection you looked up stays
/// selected, and closing the panel puts you straight back.
final class LookupPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        titleVisibility = .hidden
        // Not transparent: on macOS 26 a standard titlebar is what draws the
        // scroll edge effect; the old transparent-titlebar path cuts content
        // off with a hard line instead.
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        minSize = NSSize(width: 420, height: 260)
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    /// A non-activating panel is key while another app is active, and then
    /// the main menu does not see its key equivalents. Route the standard
    /// editing ones by hand so ⌘C, ⌘A and ⌘F still work.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        let shift = flags.contains(.shift)
        let action: Selector? = switch key {
        case "c": #selector(NSText.copy(_:))
        case "x": #selector(NSText.cut(_:))
        case "v": #selector(NSText.paste(_:))
        case "a": #selector(NSText.selectAll(_:))
        case "z": shift ? Selector(("redo:")) : Selector(("undo:"))
        case "w": #selector(NSWindow.performClose(_:))
        case "f", "g": #selector(NSResponder.performTextFinderAction(_:))
        case ",": #selector(AppDelegate.showSettings(_:))
        case "q": #selector(NSApplication.terminate(_:))
        default: nil
        }
        guard let action else { return false }
        if action == #selector(NSResponder.performTextFinderAction(_:)) {
            let item = NSMenuItem()
            item.tag = key == "f" ? NSTextFinder.Action.showFindInterface.rawValue
                : (shift ? NSTextFinder.Action.previousMatch.rawValue : NSTextFinder.Action.nextMatch.rawValue)
            return NSApp.sendAction(action, to: nil, from: item)
        }
        return NSApp.sendAction(action, to: nil, from: self)
    }
}

/// The large, borderless field at the top of the panel.
final class QueryField: NSTextField {
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        font = .systemFont(ofSize: 19, weight: .regular)
        usesSingleLineMode = true
        lineBreakMode = .byTruncatingTail
        cell?.isScrollable = true
        cell?.wraps = false
    }

    required init?(coder: NSCoder) { fatalError() }
}

@MainActor
final class LookupController: NSObject, NSTextFieldDelegate, NSTextViewDelegate, NSWindowDelegate {
    let engine: Engine
    let panel = LookupPanel()
    private let renderer = Renderer()

    private let field = QueryField()
    private let spinner = NSProgressIndicator()
    private let scrollView = NSTextView.scrollableTextView()
    private var textView: NSTextView { scrollView.documentView as! NSTextView }
    private let setupView = SetupView()

    /// What is on screen, so an online answer can be merged in when it lands.
    private var result: SearchResult?
    private var hanViet: HanVietEntry?
    private var article: Article?
    private var onlineTask: Task<Void, Never>?
    private var setupTask: Task<Void, Never>?
    private var recorded: String?
    private var positioned = false

    init(engine: Engine) {
        self.engine = engine
        super.init()
        build()
    }

    // MARK: - Layout

    /// Liquid Glass, as Apple lays it out: glass is the control layer and
    /// floats above the content, never under it. So the entry sits on the
    /// plain window background ("Don't use Liquid Glass in the content
    /// layer", HIG Materials), and only the search field is glass, a capsule
    /// that the entry scrolls beneath. It is a titlebar accessory because that
    /// is how AppKit gives a custom bar the system's scroll edge effect.
    private func build() {
        panel.delegate = self
        panel.setFrameAutosaveName("LookupPanel")
        panel.titlebarSeparatorStyle = .none

        let content = NSView()
        panel.contentView = content

        panel.addTitlebarAccessoryViewController(searchBar())

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        // Insets itself below the titlebar and the search bar, so the entry
        // starts clear of the glass but can still scroll up under it.
        scrollView.automaticallyAdjustsContentInsets = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 26, height: 12)
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.delegate = self
        textView.linkTextAttributes = [
            .foregroundColor: NSColor.linkColor,
            .cursor: NSCursor.pointingHand,
        ]

        setupView.isHidden = true
        setupView.onStart = { [weak self] in self?.runSetup() }

        for view in [scrollView, setupView] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            // Full height: under the titlebar too, which the window has made
            // full-size content, so text scrolls beneath the glass.
            scrollView.topAnchor.constraint(equalTo: content.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            setupView.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
            setupView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            setupView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            setupView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
    }

    private func searchBar() -> NSTitlebarAccessoryViewController {
        let icon = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)!)
        icon.symbolConfiguration = .init(pointSize: 16, weight: .medium)
        icon.contentTintColor = .secondaryLabelColor

        field.delegate = self
        field.placeholderString = "Tra từ / Look up"
        field.setAccessibilityLabel("Look up")

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.toolTip = "Đang hỏi Wikipedia / Asking online sources…"

        let row = NSStackView(views: [icon, field, spinner])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)

        // Regular, not clear: it carries text, and the glass sits over text.
        let glass = NSGlassEffectView()
        glass.style = .regular
        glass.cornerRadius = Self.barHeight / 2
        glass.contentView = row
        // "Should be enabled for glass that is ... the container of
        // interactive controls" (NSGlassEffectView.h). It is macOS 27 API, so
        // set by name: a direct reference fails to compile against the macOS
        // 26 SDK even inside an availability check.
        let interactive = NSSelectorFromString("setEffectIsInteractive:")
        if #available(macOS 27.0, *), glass.responds(to: interactive) {
            glass.setValue(true, forKey: "effectIsInteractive")
        }

        let bar = NSView(frame: NSRect(x: 0, y: 0, width: 620, height: Self.barHeight + 14))
        glass.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            glass.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            glass.topAnchor.constraint(equalTo: bar.topAnchor),
            glass.heightAnchor.constraint(equalToConstant: Self.barHeight),
        ])

        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .bottom
        // Left on, the accessory clamps itself to 36pt and clips the capsule;
        // off, it keeps the bar's own frame height.
        accessory.automaticallyAdjustsSize = false
        accessory.view = bar
        if #available(macOS 26.1, *) {
            accessory.preferredScrollEdgeEffectStyle = .soft
        }
        return accessory
    }

    private static let barHeight: CGFloat = 46

    // MARK: - Showing

    var isShown: Bool { panel.isVisible }

    func show(query: String? = nil) {
        if !positioned { place() }
        let last = engine.history.read().last
        field.placeholderString = last.map { "Tra từ / Look up — \($0)" } ?? "Tra từ / Look up"
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        if !engine.hasIndex {
            showSetup()
            if let query { field.stringValue = cleanQuery(query) }
            return
        }
        setupView.isHidden = true
        scrollView.isHidden = false
        if let query {
            field.stringValue = cleanQuery(query)
            lookUp(commit: true)
        } else {
            // Nothing selected: a fresh search, not the last one left on
            // screen. The previous word lives on in the placeholder.
            field.stringValue = ""
            lookUp(commit: false)
        }
        field.currentEditor()?.selectAll(nil)
    }

    func close() {
        panel.close()
    }

    /// Upper third of the screen the pointer is on, like Spotlight; after the
    /// first time the user's own placement (autosaved) wins.
    private func place() {
        positioned = true
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        var frame = panel.frame
        if !panel.setFrameUsingName("LookupPanel") || !area.intersects(panel.frame) {
            frame.origin = NSPoint(x: area.midX - frame.width / 2, y: area.maxY - area.height * 0.16 - frame.height)
            panel.setFrame(frame, display: false)
        }
    }

    // MARK: - Looking up

    private var query: String { cleanQuery(field.stringValue) }

    private func lookUp(commit: Bool) {
        onlineTask?.cancel()
        spinner.stopAnimation(nil)
        let q = query
        guard !q.isEmpty else {
            result = nil
            showRecent()
            return
        }
        let found: SearchResult
        do {
            found = try engine.search(q)
        } catch {
            show(renderer.message("Không đọc được chỉ mục / Could not read the index", error.localizedDescription))
            return
        }
        let changed = found.query != result?.query
        result = found
        if changed {
            hanViet = nil
            article = nil
        }
        if commit { record(q) }

        let sources = OnlineSources.saved()
        onlineTask = Task { [weak self] in
            guard let self else { return }
            let plan = await engine.plan(found, sources: sources)
            // A section whose source was switched off since it was fetched
            // goes, even for the same word.
            if !plan.hanViet { hanViet = nil }
            if !plan.wikipedia { article = nil }
            let pending = (plan.hanViet && hanViet == nil) || (plan.wikipedia && article == nil)
            render(pending: pending, resetScroll: changed)
            guard pending else { return }
            // While typing, wait for a pause before asking the network.
            if !commit {
                try? await Task.sleep(for: .milliseconds(450))
                if Task.isCancelled { return }
            }
            spinner.startAnimation(nil)
            defer { if !Task.isCancelled { spinner.stopAnimation(nil) } }
            await withTaskGroup(of: Void.self) { group in
                if plan.hanViet {
                    group.addTask { @MainActor [engine = self.engine] in
                        let entry = await engine.hanViet.entry(q)
                        guard !Task.isCancelled else { return }
                        self.hanViet = entry
                        self.render(pending: true, resetScroll: false)
                    }
                }
                if plan.wikipedia {
                    group.addTask { @MainActor in
                        let summary = await Wikipedia.summary(q)
                        guard !Task.isCancelled else { return }
                        self.article = summary
                        self.render(pending: true, resetScroll: false)
                    }
                }
            }
            if !Task.isCancelled { render(pending: false, resetScroll: false) }
        }
    }

    private func render(pending: Bool, resetScroll: Bool) {
        guard let result else { return }
        show(renderer.result(result, hanViet: hanViet, article: article, pending: pending), resetScroll: resetScroll)
    }

    private func show(_ text: NSAttributedString, resetScroll: Bool = true) {
        let origin = scrollView.contentView.bounds.origin
        textView.textStorage?.setAttributedString(text)
        if resetScroll {
            textView.scroll(.zero)
        } else {
            scrollView.contentView.scroll(to: origin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func showRecent() {
        hanViet = nil
        article = nil
        show(renderer.recent(Array(engine.history.read().suffix(12).reversed())))
    }

    private func record(_ q: String) {
        guard recorded != q else { return }
        recorded = q
        engine.history.record(q)
    }

    // MARK: - First run

    private func showSetup() {
        scrollView.isHidden = true
        setupView.isHidden = false
        if setupTask == nil { setupView.state = .idle }
    }

    private func runSetup() {
        guard setupTask == nil else { return }
        setupView.state = .running("Đang bắt đầu / Starting…", 0)
        let setup = Setup(paths: engine.paths)
        setupTask = Task { [weak self] in
            do {
                try await setup.run { step in
                    Task { @MainActor in
                        self?.setupView.state = .running(step.message, Double(step.index) / Double(step.count))
                    }
                }
                guard let self else { return }
                engine.reopen()
                setupTask = nil
                setupView.isHidden = true
                scrollView.isHidden = false
                if query.isEmpty { showRecent() } else { lookUp(commit: true) }
                panel.makeFirstResponder(field)
            } catch {
                self?.setupTask = nil
                self?.setupView.state = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Delegates

    func controlTextDidChange(_ notification: Notification) {
        guard engine.hasIndex, setupTask == nil else { return }
        lookUp(commit: false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let clip = scrollView.contentView
        let page = clip.bounds.height - 40
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if !engine.hasIndex { runSetup() } else { lookUp(commit: true) }
        case #selector(NSResponder.cancelOperation(_:)):
            close()
        case #selector(NSResponder.moveUp(_:)):
            scrollBy(-48)
        case #selector(NSResponder.moveDown(_:)):
            scrollBy(48)
        case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)):
            scrollBy(-page)
        case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)):
            scrollBy(page)
        default:
            return false
        }
        return true
    }

    private func scrollBy(_ delta: CGFloat) {
        let clip = scrollView.contentView
        let maxY = max(0, textView.frame.height - clip.bounds.height)
        let y = min(max(0, clip.bounds.origin.y + delta), maxY)
        clip.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        guard let url else { return false }
        if let word = WordLink.word(url) {
            field.stringValue = word
            lookUp(commit: true)
            panel.makeFirstResponder(field)
            field.currentEditor()?.moveToEndOfDocument(nil)
            return true
        }
        guard url.scheme == "https" || url.scheme == "http" else { return true }
        NSWorkspace.shared.open(url)
        return true
    }

    func windowDidResignKey(_ notification: Notification) {
        // Click anywhere else and it goes away, as Spotlight does.
        if panel.isVisible && panel.attachedSheet == nil { close() }
    }

    func windowWillClose(_ notification: Notification) {
        onlineTask?.cancel()
        spinner.stopAnimation(nil)
        // The word left on screen is the one that was looked up.
        if engine.hasIndex, result != nil, !query.isEmpty { record(query) }
        recorded = nil
    }
}

/// Shown in place of results until the dictionaries are downloaded.
final class SetupView: NSView {
    enum State {
        case idle
        case running(String, Double)
        case failed(String)
    }

    var onStart: (() -> Void)?
    var state: State = .idle { didSet { update() } }

    private let title = NSTextField(labelWithString: "Tải từ điển / Download the dictionaries")
    private let detail = NSTextField(wrappingLabelWithString: """
        Anh-Việt, Việt-Anh và Anh-Nhật (~12 MB) được tải một lần và lập chỉ mục trên máy này (~105 MB). \
        Sau đó tra từ hoàn toàn offline.

        Anh-Việt, Việt-Anh and Anh-Nhật (~12 MB) are downloaded once and indexed on this Mac (~105 MB). \
        After that, lookups work offline.
        """)
    private let progress = NSProgressIndicator()
    private let status = NSTextField(labelWithString: "")
    private let button = NSButton(title: "Tải về / Download", target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        let icon = NSImageView(image: NSImage(systemSymbolName: "character.book.closed", accessibilityDescription: nil)!)
        icon.symbolConfiguration = .init(pointSize: 44, weight: .light)
        icon.contentTintColor = .secondaryLabelColor
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        title.alignment = .center
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .center
        progress.style = .bar
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.alignment = .center
        status.lineBreakMode = .byTruncatingMiddle
        // The one action on this screen: glass, tinted to suggest prominence.
        button.bezelStyle = .glass
        button.tintProminence = .primary
        button.keyEquivalent = "\r"
        button.controlSize = .extraLarge
        button.target = self
        button.action = #selector(start)

        let stack = NSStackView(views: [icon, title, detail, progress, status, button])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.setCustomSpacing(18, after: detail)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(equalTo: widthAnchor, constant: -80),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            progress.widthAnchor.constraint(equalTo: stack.widthAnchor, multiplier: 0.7),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        update()
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func start() {
        onStart?()
    }

    private func update() {
        switch state {
        case .idle:
            progress.isHidden = true
            status.stringValue = ""
            button.isHidden = false
            button.title = "Tải về / Download"
        case .running(let message, let fraction):
            progress.isHidden = false
            progress.doubleValue = fraction
            status.stringValue = message
            status.textColor = .secondaryLabelColor
            button.isHidden = true
        case .failed(let message):
            progress.isHidden = true
            status.stringValue = message
            status.textColor = .systemRed
            button.isHidden = false
            button.title = "Thử lại / Try Again"
        }
    }
}
