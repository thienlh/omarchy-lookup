import AppKit
import LookupCore

/// A Spotlight-style floating panel. Non-activating, so summoning it over
/// another app leaves that app frontmost: the selection you looked up stays
/// selected, and closing the panel puts you straight back.
///
/// Borderless, so the search field can sit right at the top edge with no
/// titlebar strip above it. The panel draws its own rounded shape; see
/// `PanelBackground`.
final class LookupPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 400),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        animationBehavior = .utilityWindow
    }

    static let width: CGFloat = 600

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
        case "f", "g": #selector(NSResponder.performTextFinderAction(_:))
        case "\r", "\u{3}": shift ? #selector(LookupController.openSource(_:)) : #selector(LookupController.searchGoogle(_:))
        case ",": #selector(AppDelegate.showSettings(_:))
        case "q": #selector(NSApplication.terminate(_:))
        default: nil
        }
        if key == "w" {
            // performClose: needs a close button, which a borderless panel lacks.
            close()
            return true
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

/// The panel's own shape: the standard window background (content is never
/// glass), rounded with a continuous curve and outlined with the system
/// separator, the hairline a titled window would draw for itself.
final class PanelBackground: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Metrics.panelRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

/// The search field inside the glass.
final class QueryField: NSTextField {
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        font = .systemFont(ofSize: 17, weight: .regular)
        usesSingleLineMode = true
        lineBreakMode = .byTruncatingTail
        cell?.isScrollable = true
        cell?.wraps = false
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// A scroll view whose content fades out as it passes under the glass field.
/// With no titlebar there is no system scroll edge effect, and Apple's rule is
/// to keep controls legible over scrolling content; this is that soft edge.
final class FadingScrollView: NSScrollView {
    var fadeTop: CGFloat = 0 { didSet { needsLayout = true } }
    var fadeBottom: CGFloat = 0 { didSet { needsLayout = true } }
    private let fade = CAGradientLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        fade.colors = [NSColor.clear.cgColor, NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor]
        layer?.mask = fade
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        let height = max(bounds.height, 1)
        // The scroll view's backing layer has flipped geometry, so unit y=0 is
        // the top edge (measured: the other way round hid the bottom rows).
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        fade.locations = [0, NSNumber(value: Double(fadeTop / height)), NSNumber(value: Double(fadeBottom / height)), 1]
        CATransaction.commit()
    }
}

@MainActor
final class LookupController: NSObject, NSTextFieldDelegate, NSTextViewDelegate, NSWindowDelegate {
    enum Mode {
        case setup, list, entry
    }

    let engine: Engine
    let panel = LookupPanel()
    private let renderer = Renderer()

    private let field = QueryField()
    private let clearButton = NSButton()
    private let spinner = NSProgressIndicator()
    private let entryScroll = FadingScrollView()
    private let textView = NSTextView()
    private let list = ResultList()
    private let listScroll = FadingScrollView()
    private let footer = Footer()
    private let setupView = SetupView()

    private var mode: Mode = .entry
    /// What is on screen, so an online answer can be merged in when it lands.
    private var result: SearchResult?
    private var hanViet: HanVietEntry?
    private var article: Article?
    private var plan = OnlinePlan(hanViet: false, wikipedia: false)
    private var onlineTask: Task<Void, Never>?
    private var setupTask: Task<Void, Never>?
    private var recorded: String?
    private var topLeft: NSPoint?

    /// Field geometry: inset from the panel edges by the same amount as the
    /// list rows, with corners that nest inside the panel's.
    private static let fieldHeight: CGFloat = 44
    private static let headerHeight = Metrics.inset + fieldHeight + Metrics.inset
    private static let maxHeight: CGFloat = 600
    private static let setupHeight: CGFloat = 440

    init(engine: Engine) {
        self.engine = engine
        super.init()
        build()
    }

    // MARK: - Layout

    /// Liquid Glass, as Apple lays it out: glass is the control layer and
    /// floats above the content, never under it. So the entry sits on the
    /// plain window background ("Don't use Liquid Glass in the content
    /// layer", HIG Materials), and only the search field is glass.
    private func build() {
        panel.delegate = self
        let background = PanelBackground()
        panel.contentView = background

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 22, height: 10)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.delegate = self
        textView.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
        entryScroll.documentView = textView

        for scroll in [entryScroll, listScroll] {
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.automaticallyAdjustsContentInsets = false
            // Content starts below the field but scrolls up beneath it.
            scroll.contentInsets = NSEdgeInsets(top: Self.headerHeight, left: 0, bottom: 4, right: 0)
            scroll.scrollerInsets = NSEdgeInsets(top: Self.headerHeight, left: 0, bottom: 0, right: 0)
            scroll.fadeTop = Metrics.inset + Self.fieldHeight / 2
            scroll.fadeBottom = Self.headerHeight + 4
        }
        listScroll.documentView = list.tableView
        list.onOpen = { [weak self] in self?.open($0) }
        list.onSelectionChange = { [weak self] in self?.updateFooter() }

        setupView.onStart = { [weak self] in self?.runSetup() }

        let glass = searchBar()
        for view in [entryScroll, listScroll, setupView, footer, glass] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            background.addSubview(view)
        }
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: background.topAnchor, constant: Metrics.inset),
            glass.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: Metrics.inset),
            glass.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -Metrics.inset),
            glass.heightAnchor.constraint(equalToConstant: Self.fieldHeight),
            footer.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            setupView.topAnchor.constraint(equalTo: glass.bottomAnchor),
            setupView.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            setupView.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            setupView.bottomAnchor.constraint(equalTo: footer.topAnchor),
        ])
        for scroll in [entryScroll, listScroll] {
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: background.topAnchor),
                scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor),
                scroll.bottomAnchor.constraint(equalTo: footer.topAnchor),
            ])
        }
        setMode(.entry)
    }

    private func searchBar() -> NSView {
        let icon = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)!)
        icon.symbolConfiguration = .init(pointSize: 15, weight: .medium)
        icon.contentTintColor = .secondaryLabelColor

        field.delegate = self
        field.placeholderString = L("panel.search.placeholder", "Look up")
        field.setAccessibilityLabel(L("panel.search.placeholder", "Look up"))
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)

        clearButton.image = NSImage(systemSymbolName: "xmark.circle.fill",
                                    accessibilityDescription: L("panel.search.clear", "Clear"))
        clearButton.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        clearButton.isBordered = false
        clearButton.contentTintColor = .tertiaryLabelColor
        clearButton.target = self
        clearButton.action = #selector(clear)
        clearButton.isHidden = true

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.toolTip = L("panel.online.loading", "Asking online sources…")

        let row = NSStackView(views: [icon, field, spinner, clearButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 12)

        // Regular, not clear: it carries text, and the glass sits over text.
        let glass = NSGlassEffectView()
        glass.style = .regular
        glass.cornerRadius = Metrics.innerRadius
        glass.contentView = row
        // "Should be enabled for glass that is ... the container of
        // interactive controls" (NSGlassEffectView.h). It is macOS 27 API, so
        // set by name: a direct reference fails to compile against the macOS
        // 26 SDK even inside an availability check.
        let interactive = NSSelectorFromString("setEffectIsInteractive:")
        if #available(macOS 27.0, *), glass.responds(to: interactive) {
            glass.setValue(true, forKey: "effectIsInteractive")
        }
        return glass
    }

    private func setMode(_ new: Mode) {
        mode = new
        setupView.isHidden = new != .setup
        listScroll.isHidden = new != .list
        entryScroll.isHidden = new != .entry
        updateFooter()
    }

    // MARK: - Showing

    var isShown: Bool { panel.isVisible }

    func show(query: String? = nil) {
        let last = engine.history.read().last
        field.placeholderString = last.map { L("panel.search.placeholderWithLast", "Look up — %@", $0) }
            ?? L("panel.search.placeholder", "Look up")
        if !engine.hasIndex {
            if let query { field.stringValue = cleanQuery(query) }
            showSetup()
        } else if let query {
            field.stringValue = cleanQuery(query)
            lookUp(commit: true)
        } else {
            // Nothing selected: a fresh search, not the last one left on
            // screen. The previous word lives on in the placeholder.
            field.stringValue = ""
            lookUp(commit: false)
        }
        clearButton.isHidden = field.stringValue.isEmpty
        place()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func close() {
        panel.close()
    }

    /// Upper part of the screen the pointer is on, like Spotlight. After the
    /// user drags it, the top-left corner they chose is kept; the height
    /// always follows the content, growing downwards.
    private func place() {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        if let saved = UserDefaults.standard.string(forKey: "LookupPanelTopLeft").map(NSPointFromString),
           area.contains(saved)
        {
            topLeft = saved
        } else if topLeft == nil || !area.contains(topLeft!) {
            topLeft = NSPoint(x: area.midX - LookupPanel.width / 2, y: area.maxY - area.height * 0.16)
        }
        fit()
    }

    /// Size the panel to what it shows, top edge fixed.
    private func fit() {
        guard let topLeft else { return }
        let content: CGFloat
        switch mode {
        case .setup:
            content = Self.setupHeight - Self.headerHeight - Footer.height
        case .list:
            content = list.contentHeight + 8
        case .entry:
            panel.contentView?.layoutSubtreeIfNeeded()
            if let layout = textView.layoutManager, let container = textView.textContainer {
                layout.ensureLayout(for: container)
                // The entry ends in a newline, whose empty last line is not content.
                let trailing = layout.extraLineFragmentRect.height
                content = layout.usedRect(for: container).height - trailing + textView.textContainerInset.height * 2
            } else {
                content = 200
            }
        }
        let screenRoom = (NSScreen.screens.first { $0.frame.contains(topLeft) }?.visibleFrame.minY).map { topLeft.y - $0 - 20 }
        let height = min(max(Self.headerHeight + content + Footer.height, 150), min(Self.maxHeight, screenRoom ?? Self.maxHeight))
        let frame = NSRect(x: topLeft.x, y: topLeft.y - height, width: LookupPanel.width, height: height.rounded())
        if frame != panel.frame {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
    }

    // MARK: - Looking up

    private var query: String { cleanQuery(field.stringValue) }

    private func lookUp(commit: Bool) {
        onlineTask?.cancel()
        spinner.stopAnimation(nil)
        clearButton.isHidden = field.stringValue.isEmpty
        let q = query
        guard !q.isEmpty else {
            result = nil
            hanViet = nil
            article = nil
            showRecent()
            return
        }
        let found: SearchResult
        do {
            found = try engine.search(q)
        } catch {
            result = nil
            hanViet = nil
            article = nil
            showEntry(renderer.message(L("panel.error.readIndex", "Could not read the index"), error.localizedDescription))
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
            self.plan = plan
            // A section whose source was switched off since it was fetched
            // goes, even for the same word.
            if !plan.hanViet { hanViet = nil }
            if !plan.wikipedia { article = nil }
            let fetchHanViet = plan.hanViet && hanViet == nil
            let fetchWikipedia = plan.wikipedia && article == nil
            let pending = commit && (fetchHanViet || fetchWikipedia)
            present(pending: pending, committed: commit, resetScroll: changed)
            guard pending else { return }
            spinner.startAnimation(nil)
            defer { if !Task.isCancelled { spinner.stopAnimation(nil) } }
            await withTaskGroup(of: Void.self) { group in
                if fetchHanViet {
                    group.addTask { @MainActor [engine = self.engine] in
                        let entry = await engine.hanViet.entry(q)
                        guard !Task.isCancelled else { return }
                        self.hanViet = entry
                        self.present(pending: true, committed: true, resetScroll: false)
                    }
                }
                if fetchWikipedia {
                    group.addTask { @MainActor in
                        let summary = await Wikipedia.summary(q)
                        guard !Task.isCancelled else { return }
                        self.article = summary
                        self.present(pending: true, committed: true, resetScroll: false)
                    }
                }
            }
            if !Task.isCancelled { present(pending: false, committed: true, resetScroll: false) }
        }
    }

    /// Anything to read goes in the entry view. With nothing to read yet, the
    /// panel offers headword suggestions if any match the prefix; otherwise it
    /// shows the entry view (prompt to press ↩, loading status, or "not found")
    /// with a Google link.
    private func present(pending: Bool, committed: Bool, resetScroll: Bool) {
        guard let result else { return }
        if !result.hits.isEmpty || hanViet != nil || article != nil {
            showEntry(renderer.result(result, hanViet: hanViet, article: article), resetScroll: resetScroll)
            return
        }
        if !result.suggestions.isEmpty {
            let details = engine.dictionaries(for: result.suggestions)
            var rows: [ListRow] = [
                .header(committed && !pending
                        ? L("panel.list.didYouMean", "No “%@” — did you mean", result.query)
                        : L("panel.list.suggestions", "Suggestions")),
            ]
            rows += result.suggestions.map {
                .word($0, query: result.query, detail: details[$0]?.joined(separator: " · ") ?? "", recent: false)
            }
            showList(rows)
        } else {
            let status: Renderer.EmptyStatus = if pending {
                .asking(sourceNames)
            } else if !committed && plan.any {
                .pressReturn(sourceNames)
            } else {
                .notFound
            }
            let fallback = googleSearchURL ?? Google.searchURL(for: result.query)
            showEntry(renderer.result(result, hanViet: nil, article: nil, emptyStatus: status, googleURL: fallback))
        }
    }

    private var sourceNames: String {
        [plan.hanViet ? "hvdic" : nil, plan.wikipedia ? "Wikipedia" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    private func showEntry(_ text: NSAttributedString, resetScroll: Bool = true) {
        let origin = entryScroll.contentView.bounds.origin
        textView.textStorage?.setAttributedString(text)
        setMode(.entry)
        fit()
        if resetScroll {
            entryScroll.contentView.scroll(to: NSPoint(x: 0, y: -Self.headerHeight))
        } else {
            entryScroll.contentView.scroll(to: origin)
        }
        entryScroll.reflectScrolledClipView(entryScroll.contentView)
    }

    private func showList(_ rows: [ListRow], resetSelection: Bool = false) {
        if rows != list.rows {
            list.rows = rows
        } else if resetSelection || mode != .list {
            list.resetSelection()
        }
        setMode(.list)
        fit()
        listScroll.contentView.scroll(to: NSPoint(x: 0, y: -Self.headerHeight))
        listScroll.reflectScrolledClipView(listScroll.contentView)
    }

    private func showRecent() {
        let words = Array(engine.history.read().suffix(12).reversed())
        guard !words.isEmpty else {
            showEntry(renderer.recent([]))
            return
        }
        let details = engine.dictionaries(for: words)
        showList([.header(L("panel.list.recent", "Recent"))] + words.map {
            .word($0, query: "", detail: details[$0]?.joined(separator: " · ") ?? "", recent: true)
        }, resetSelection: true)
    }

    private func open(_ row: ListRow) {
        switch row {
        case .header:
            return
        case .word(let word, _, _, _):
            field.stringValue = word
            lookUp(commit: true)
            field.currentEditor()?.moveToEndOfDocument(nil)
        }
    }

    private var googleSearchURL: URL? {
        guard mode != .setup else { return nil }
        return Google.searchURL(for: field.stringValue)
    }

    /// ⌘↩: search the current input on Google.
    @objc func searchGoogle(_ sender: Any?) {
        guard let url = googleSearchURL else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// ⌘⇧↩: the page an online section came from.
    @objc func openSource(_ sender: Any?) {
        guard mode == .entry, let url = article?.url ?? hanViet?.url else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func clear() {
        field.stringValue = ""
        lookUp(commit: false)
        panel.makeFirstResponder(field)
    }

    private func record(_ q: String) {
        guard recorded != q else { return }
        recorded = q
        engine.history.record(q)
    }

    private func updateFooter() {
        let close = Footer.Hint(label: L("footer.close", "Close"), keys: "esc")
        let google = Footer.Hint(label: L("footer.searchGoogle", "Search Google"), keys: "⌘↩",
                                 available: googleSearchURL != nil)
        switch mode {
        case .setup:
            footer.hints = [Footer.Hint(label: L("footer.download", "Download"), keys: "↩", available: setupTask == nil), close]
        case .list:
            let open = Footer.Hint(label: L("footer.lookUp", "Look up"), keys: "↩",
                                   available: list.selectedRow?.isSelectable == true || !query.isEmpty)
            footer.hints = [Footer.Hint(label: L("footer.select", "Select"), keys: "↑↓"), open, google, close]
        case .entry:
            let source = article != nil ? "Wikipedia" : (hanViet != nil ? "hvdic" : nil)
            let openSource = Footer.Hint(
                label: source.map { L("footer.openSource", "Open %@", $0) } ?? L("footer.openPage", "Open page"),
                keys: "⌘⇧↩",
                available: source != nil)
            footer.hints = [openSource, google, close]
        }
    }

    // MARK: - First run

    private func showSetup() {
        if setupTask == nil { setupView.state = .idle }
        setMode(.setup)
        fit()
    }

    private func runSetup() {
        guard setupTask == nil else { return }
        setupView.state = .running(L("setup.starting", "Starting…"), 0)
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
                lookUp(commit: !query.isEmpty)
                panel.makeFirstResponder(field)
            } catch {
                self?.setupTask = nil
                self?.setupView.state = .failed(error.localizedDescription)
            }
            self?.updateFooter()
        }
        updateFooter()
    }

    // MARK: - Delegates

    func controlTextDidChange(_ notification: Notification) {
        clearButton.isHidden = field.stringValue.isEmpty
        guard engine.hasIndex, setupTask == nil else { return }
        updateFooter()
        lookUp(commit: false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let page = entryScroll.contentView.bounds.height - 40
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if !engine.hasIndex {
                runSetup()
            } else if mode == .list, let row = list.selectedRow {
                open(row)
            } else {
                lookUp(commit: true)
            }
        case #selector(NSResponder.cancelOperation(_:)):
            close()
        case #selector(NSResponder.moveUp(_:)):
            if mode == .list { list.move(-1) } else { scrollBy(-48) }
        case #selector(NSResponder.moveDown(_:)):
            if mode == .list { list.move(1) } else { scrollBy(48) }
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
        let clip = entryScroll.contentView
        let minY = -Self.headerHeight
        let maxY = max(minY, textView.frame.height - clip.bounds.height + 4)
        let y = min(max(minY, clip.bounds.origin.y + delta), maxY)
        clip.scroll(to: NSPoint(x: 0, y: y))
        entryScroll.reflectScrolledClipView(clip)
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

    func windowDidMove(_ notification: Notification) {
        let frame = panel.frame
        topLeft = NSPoint(x: frame.minX, y: frame.maxY)
        UserDefaults.standard.set(NSStringFromPoint(topLeft!), forKey: "LookupPanelTopLeft")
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

    private let title = NSTextField(labelWithString: L("setup.title", "Download the dictionaries"))
    private let detail = NSTextField(wrappingLabelWithString: L("setup.detail", """
        Anh-Việt and Việt-Anh (~10 MB) are downloaded once and indexed on this Mac (~95 MB). \
        Japanese–English uses macOS’s built-in Dictionary. After that, lookups work offline.
        """))
    private let progress = NSProgressIndicator()
    private let status = NSTextField(labelWithString: "")
    private let button = NSButton(title: L("setup.download", "Download"), target: nil, action: nil)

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
            button.title = L("setup.download", "Download")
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
            button.title = L("setup.tryAgain", "Try Again")
        }
    }
}
