import AppKit
import CoreGraphics
import LookupCore
import ScreenCaptureKit
import Vision
import VisionKit

/// Screen Recording permission needed by ScreenCaptureKit to freeze the screen
/// for Live Text.
enum ScreenCapture {
    static var isSupported: Bool { ImageAnalyzer.isSupported }
    static var isGranted: Bool { CGPreflightScreenCaptureAccess() }

    @discardableResult
    static func requestAccess() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    static func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    /// Captures the display under the pointer at native backing resolution,
    /// excluding Lookup's own windows.
    @MainActor
    static func captureActiveScreen() async throws -> (CGImage, NSScreen) {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
                ?? NSScreen.main
                ?? NSScreen.screens.first,
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else {
            throw CaptureError.noDisplay
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.noDisplay
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
        let filter = SCContentFilter(display: display, excludingWindows: ownWindows)
        let config = SCStreamConfiguration()
        let scale = max(1, Int(screen.backingScaleFactor.rounded()))
        config.width = display.width * scale
        config.height = display.height * scale
        config.showsCursor = false
        config.scalesToFit = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return (image, screen)
    }

    enum CaptureError: Error {
        case noDisplay
    }
}

/// Fast (~40ms) per-word bounding boxes via VNDetectTextRectanglesRequest so
/// the hovered word can be highlighted smoothly before a single click triggers
/// Apple's Live Text selection.
private enum WordBoxes {
    static func detect(in image: CGImage, viewSize: CGSize) -> [CGRect] {
        let request = VNDetectTextRectanglesRequest()
        request.reportCharacterBoxes = true
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        guard (try? handler.perform([request])) != nil, let results = request.results else { return [] }

        var rects: [CGRect] = []
        rects.reserveCapacity(results.count * 6)
        for observation in results {
            let lineRect = denormalize(observation.boundingBox, in: viewSize)
            guard let chars = observation.characterBoxes, !chars.isEmpty else {
                rects.append(lineRect)
                continue
            }
            let sorted = chars
                .map { denormalize($0.boundingBox, in: viewSize) }
                .sorted { $0.minX < $1.minX }
            let splitGap = max(lineRect.height * 0.25, 3)
            var current = sorted[0]
            for box in sorted.dropFirst() {
                if box.minX - current.maxX > splitGap {
                    rects.append(paddedWordRect(current, lineRect: lineRect))
                    current = box
                } else {
                    current = current.union(box)
                }
            }
            rects.append(paddedWordRect(current, lineRect: lineRect))
        }
        return rects
    }

    private static func denormalize(_ norm: CGRect, in size: CGSize) -> CGRect {
        CGRect(
            x: norm.minX * size.width,
            y: norm.minY * size.height,
            width: norm.width * size.width,
            height: norm.height * size.height)
    }

    /// Keeps vertical height consistent with the line so short words ("on", "is")
    /// highlight cleanly alongside taller words.
    private static func paddedWordRect(_ word: CGRect, lineRect: CGRect) -> CGRect {
        let minY = min(word.minY, lineRect.minY)
        let maxY = max(word.maxY, lineRect.maxY)
        return CGRect(x: word.minX, y: minY, width: word.width, height: maxY - minY)
    }
}

/// Transparent overlay above ImageAnalysisOverlayView that draws a soft rounded
/// pill around the hovered word without intercepting mouse clicks or drags.
private final class WordHighlightView: NSView {
    var onMouseMove: ((NSPoint) -> Void)?
    var onMouseExit: (() -> Void)?

    var highlightedRect: CGRect? {
        didSet {
            guard highlightedRect != oldValue else { return }
            updateHighlightLayer()
        }
    }

    private let highlightLayer = CALayer()
    private var trackingArea: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        highlightLayer.cornerRadius = 5
        highlightLayer.cornerCurve = .continuous
        highlightLayer.borderWidth = 1.5
        highlightLayer.isHidden = true
        layer?.addSublayer(highlightLayer)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Pass all clicks and drags through to ImageAnalysisOverlayView below.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        // .activeAlways ensures hover events arrive even while another app is active.
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        onMouseMove?(pt)
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExit?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            highlightLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.22).cgColor
            highlightLayer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor
        }
    }

    private func updateHighlightLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let rect = highlightedRect {
            highlightLayer.frame = rect.insetBy(dx: -3, dy: -2)
            highlightLayer.isHidden = false
        } else {
            highlightLayer.isHidden = true
        }
        CATransaction.commit()
    }
}

/// Draggable Liquid Glass HUD pill so the user can move it aside if it covers
/// text near the top of the screen.
private final class LiveTextHUDView: NSGlassEffectView {
    var onDrag: ((CGFloat, CGFloat) -> Void)?
    private(set) var isDragging = false
    private var lastLocation: NSPoint = .zero

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        lastLocation = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let current = event.locationInWindow
        let dx = current.x - lastLocation.x
        let dy = current.y - lastLocation.y
        lastLocation = current
        onDrag?(dx, dy)
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
    }
}

/// Full-screen non-activating panel that freezes the display in place, even
/// over macOS Full Screen apps (like fullscreen YouTube), without switching Spaces.
private final class LiveTextPanel: NSPanel {
    var onCancel: (() -> Void)?

    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        if let onCancel { onCancel() } else { close() }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        if key == "w" {
            close()
            return true
        }
        if key == "c" {
            return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
        }
        return false
    }
}

/// Freezes the active screen with Apple's VisionKit Live Text overlay so the
/// user can hover to highlight any word, single-click it to look it up, or
/// drag-select a phrase on screen (videos, images, unselectable UI).
@MainActor
final class LiveTextController: NSObject, ImageAnalysisOverlayViewDelegate, NSWindowDelegate {
    var onLookUp: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var onNeedsPermission: (() -> Void)?

    private let analyzer = ImageAnalyzer()
    private var panel: LiveTextPanel?
    private var overlayView: ImageAnalysisOverlayView?
    private var highlightView: WordHighlightView?
    private var hudView: LiveTextHUDView?
    private var hudCenterX: NSLayoutConstraint?
    private var hudTop: NSLayoutConstraint?
    private var spinner: NSProgressIndicator?
    private var iconView: NSImageView?
    private var statusLabel: NSTextField?
    private var analysisTask: Task<Void, Never>?
    private var wordBoxTask: Task<Void, Never>?
    private var eventMonitor: Any?
    private var wordRects: [CGRect] = []
    private var hoveredWordRect: CGRect?
    private var mouseDownLocation: NSPoint?
    private var synthesizingClick = false
    private var didCommit = false
    private var menuOpen = false
    private var isStarting = false

    var isShown: Bool { panel?.isVisible == true }

    func toggle() {
        if isShown {
            close()
        } else {
            start()
        }
    }

    func start() {
        guard !isShown, !isStarting else { return }
        guard ScreenCapture.isSupported else {
            NSSound.beep()
            return
        }
        guard ScreenCapture.isGranted else {
            ScreenCapture.requestAccess()
            onNeedsPermission?()
            return
        }
        isStarting = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isStarting = false }
            do {
                let (image, screen) = try await ScreenCapture.captureActiveScreen()
                present(image: image, on: screen)
            } catch {
                if !ScreenCapture.isGranted {
                    ScreenCapture.requestAccess()
                    onNeedsPermission?()
                } else {
                    NSSound.beep()
                }
            }
        }
    }

    func close() {
        analysisTask?.cancel()
        analysisTask = nil
        wordBoxTask?.cancel()
        wordBoxTask = nil
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
        overlayView?.delegate = nil
        overlayView?.analysis = nil
        overlayView = nil
        highlightView = nil
        hudView = nil
        hudCenterX = nil
        hudTop = nil
        spinner = nil
        iconView = nil
        statusLabel = nil
        wordRects = []
        hoveredWordRect = nil
        mouseDownLocation = nil
        synthesizingClick = false
        let closing = panel
        panel = nil
        closing?.delegate = nil
        closing?.close()
    }

    // MARK: - Overlay presentation

    private func present(image: CGImage, on screen: NSScreen) {
        close()
        didCommit = false
        menuOpen = false

        let panel = LiveTextPanel(screen: screen)
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.cancelToInput() }

        let root = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        let imageView = NSImageView(frame: root.bounds)
        imageView.autoresizingMask = [.width, .height]
        imageView.imageScaling = .scaleAxesIndependently
        imageView.image = NSImage(cgImage: image, size: screen.frame.size)
        root.addSubview(imageView)

        let overlay = ImageAnalysisOverlayView(frame: root.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.trackingImageView = imageView
        overlay.delegate = self
        overlay.preferredInteractionTypes = .textSelection
        overlay.isSupplementaryInterfaceHidden = true
        root.addSubview(overlay)

        let highlight = WordHighlightView(frame: root.bounds)
        highlight.autoresizingMask = [.width, .height]
        highlight.onMouseMove = { [weak self] pt in self?.updateHover(at: pt) }
        highlight.onMouseExit = { [weak self] in self?.clearHover() }
        root.addSubview(highlight)

        let hud = makeHUD()
        hud.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(hud)
        // Clear both the menu bar and any MacBook camera notch.
        let topClearance = max(screen.frame.maxY - screen.visibleFrame.maxY, 36) + 12
        let centerX = hud.centerXAnchor.constraint(equalTo: root.centerXAnchor)
        let top = hud.topAnchor.constraint(equalTo: root.topAnchor, constant: topClearance)
        NSLayoutConstraint.activate([centerX, top])
        hud.onDrag = { [weak self, weak root] dx, dy in
            guard let self, let root, let hud = self.hudView else { return }
            let margin: CGFloat = 12
            let maxX = max(0, (root.bounds.width - hud.frame.width) / 2 - margin)
            let maxTop = max(margin, root.bounds.height - hud.frame.height - margin)
            self.hudCenterX?.constant = min(max(-maxX, (self.hudCenterX?.constant ?? 0) + dx), maxX)
            // AppKit window Y increases upward, so dragging up decreases top offset.
            self.hudTop?.constant = min(max(margin, (self.hudTop?.constant ?? topClearance) - dy), maxTop)
        }

        panel.contentView = root
        self.panel = panel
        self.overlayView = overlay
        self.highlightView = highlight
        self.hudView = hud
        self.hudCenterX = centerX
        self.hudTop = top

        installEventMonitor()
        panel.makeKeyAndOrderFront(nil)

        let viewSize = screen.frame.size
        wordBoxTask = Task.detached(priority: .userInitiated) { [weak self] in
            let detected = WordBoxes.detect(in: image, viewSize: viewSize)
            await MainActor.run { [weak self] in
                guard let self, self.panel === panel else { return }
                self.wordRects = detected
                self.updateHover(at: panel.mouseLocationOutsideOfEventStream)
            }
        }

        analysisTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let analysis = try await analyzer.analyze(
                    image,
                    orientation: .up,
                    configuration: ImageAnalyzer.Configuration(.text))
                guard !Task.isCancelled, self.panel === panel else { return }
                overlay.analysis = analysis
                let hasText = analysis.hasResults(for: .text)
                    && !analysis.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                updateHUD(state: hasText ? .ready : .noText)
                updateHover(at: panel.mouseLocationOutsideOfEventStream)
            } catch {
                guard !Task.isCancelled, self.panel === panel else { return }
                updateHUD(state: .noText)
            }
        }
    }

    private enum HUDState {
        case scanning, ready, noText
    }

    private func makeHUD() -> LiveTextHUDView {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.startAnimation(nil)

        let icon = NSImageView(image: NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: nil)!)
        icon.symbolConfiguration = .init(pointSize: 14, weight: .medium)
        icon.contentTintColor = .labelColor
        icon.isHidden = true

        let label = NSTextField(labelWithString: L("liveText.scanning", "Scanning screen…"))
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 14),
        ])

        let keycap = Keycap("esc", available: true)

        let closeButton = NSButton()
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill",
                                    accessibilityDescription: L("footer.close", "Close"))
        closeButton.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        closeButton.isBordered = false
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(dismissAction)

        let row = NSStackView(views: [spinner, icon, label, divider, keycap, closeButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.setCustomSpacing(10, after: label)
        row.setCustomSpacing(10, after: divider)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 11)

        let glass = LiveTextHUDView()
        glass.style = .regular
        glass.cornerRadius = 18
        glass.contentView = row
        glass.heightAnchor.constraint(equalToConstant: 36).isActive = true
        let interactive = NSSelectorFromString("setEffectIsInteractive:")
        if #available(macOS 27.0, *), glass.responds(to: interactive) {
            glass.setValue(true, forKey: "effectIsInteractive")
        }

        self.spinner = spinner
        self.iconView = icon
        self.statusLabel = label
        return glass
    }

    private func updateHUD(state: HUDState) {
        switch state {
        case .scanning:
            spinner?.isHidden = false
            spinner?.startAnimation(nil)
            iconView?.isHidden = true
            statusLabel?.stringValue = L("liveText.scanning", "Scanning screen…")
        case .ready:
            spinner?.stopAnimation(nil)
            spinner?.isHidden = true
            iconView?.isHidden = false
            statusLabel?.stringValue = L("liveText.hint", "Click a word or drag to select")
        case .noText:
            spinner?.stopAnimation(nil)
            spinner?.isHidden = true
            iconView?.isHidden = false
            statusLabel?.stringValue = L("liveText.noText", "No text found on screen")
        }
    }

    @objc private func dismissAction() {
        close()
    }

    private func cancelToInput() {
        guard isShown else { return }
        close()
        onCancel?()
    }

    // MARK: - Hover highlight

    private func updateHover(at windowPoint: NSPoint) {
        guard NSEvent.pressedMouseButtons == 0, !menuOpen,
              let overlay = overlayView, overlay.analysis != nil
        else {
            clearHover()
            return
        }
        if isPointInHUD(windowPoint) {
            clearHover()
            return
        }
        let point = overlay.convert(windowPoint, from: nil)
        guard overlay.bounds.contains(point) else {
            clearHover()
            return
        }
        // Only highlight real recognized text (never stray UI shapes from fast box detection).
        if let rect = wordRect(at: point),
           overlayHasText(overlay, at: point) || overlayHasText(overlay, at: NSPoint(x: rect.midX, y: rect.midY))
        {
            hoveredWordRect = rect
            highlightView?.highlightedRect = rect
        } else {
            clearHover()
        }
    }

    /// VisionKit's `hasText(at:)` uses top-left (flipped) coordinates even
    /// though `ImageAnalysisOverlayView` is unflipped in AppKit. Keep AppKit
    /// coordinates for highlights and mouse events, and flip only here.
    private func overlayHasText(_ overlay: ImageAnalysisOverlayView, at appKitPoint: NSPoint) -> Bool {
        overlay.hasText(at: NSPoint(x: appKitPoint.x, y: overlay.bounds.height - appKitPoint.y))
    }

    private func clearHover() {
        hoveredWordRect = nil
        highlightView?.highlightedRect = nil
    }

    private func wordRect(at point: NSPoint) -> CGRect? {
        // Exact hit first (prefer smallest box if overlapping), then a 3pt tolerance.
        let exact = wordRects.filter { $0.contains(point) }
        if let best = exact.min(by: { $0.width * $0.height < $1.width * $1.height }) {
            return best
        }
        let near = wordRects.filter { $0.insetBy(dx: -3, dy: -2).contains(point) }
        return near.min(by: { $0.width * $0.height < $1.width * $1.height })
    }

    private func isPointInHUD(_ windowPoint: NSPoint) -> Bool {
        guard let hud = hudView else { return false }
        return hud.bounds.contains(hud.convert(windowPoint, from: nil))
    }

    // MARK: - Selection & keyboard handling

    private func installEventMonitor() {
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .mouseMoved, .leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self, !self.synthesizingClick, let panel = self.panel, event.window === panel else { return event }
            if event.type == .mouseMoved {
                self.updateHover(at: event.locationInWindow)
                return event
            }
            if event.type == .keyDown {
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if event.keyCode == 53 {  // Esc
                    self.cancelToInput()
                    return nil
                }
                if event.keyCode == 36 || event.keyCode == 76 {  // Return / Enter
                    if self.commitSelectedText() { return nil }
                }
                if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
                    self.close()
                    return nil
                }
                return event
            }
            if event.type == .leftMouseDown {
                if self.isPointInHUD(event.locationInWindow) {
                    self.mouseDownLocation = nil
                    return event
                }
                self.mouseDownLocation = event.locationInWindow
                self.highlightView?.highlightedRect = nil
                return event
            }
            if event.type == .leftMouseUp {
                if self.hudView?.isDragging == true || self.isPointInHUD(event.locationInWindow) { return event }
                let upLocation = event.locationInWindow
                let downLocation = self.mouseDownLocation ?? upLocation
                let hovered = self.hoveredWordRect
                self.mouseDownLocation = nil
                let dragDistance = hypot(upLocation.x - downLocation.x, upLocation.y - downLocation.y)
                // Let ImageAnalysisOverlayView finish updating selectedText first.
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.didCommit else { return }
                    if self.commitSelectedText() { return }
                    if dragDistance < 4 {
                        self.selectWordWithSingleClick(at: upLocation, hoveredRect: hovered)
                    }
                }
            }
            return event
        }
    }

    /// Synthesizes the missing second click of a double-click so Apple's Live
    /// Text selects the exact word under the pointer (including CJK segmentation)
    /// on a single user click without turning into a triple-click (full line).
    private func selectWordWithSingleClick(at windowPoint: NSPoint, hoveredRect: CGRect?) {
        guard !didCommit, let panel, let overlay = overlayView, overlay.analysis != nil else { return }
        let overlayPoint = overlay.convert(windowPoint, from: nil)
        let targetWindowPoint: NSPoint
        if overlayHasText(overlay, at: overlayPoint) {
            targetWindowPoint = windowPoint
        } else if let hoveredRect {
            let center = NSPoint(x: hoveredRect.midX, y: hoveredRect.midY)
            guard overlayHasText(overlay, at: center) else { return }
            targetWindowPoint = overlay.convert(center, to: nil)
        } else {
            return
        }

        // The user's click 1 has already reached ImageAnalysisOverlayView;
        // send only click 2 first so it selects a single word, not the line.
        synthesizingClick = true
        let now = ProcessInfo.processInfo.systemUptime
        sendSyntheticClick(count: 2, at: targetWindowPoint, timestamp: now, eventBase: 100, on: panel)
        if cleanQuery(overlay.selectedText).isEmpty {
            // If click 1 timed out (e.g. a long press) or missed text before snapping,
            // send a fresh 1+2 pair.
            overlay.resetSelection()
            sendSyntheticClick(count: 1, at: targetWindowPoint, timestamp: now + 0.02, eventBase: 102, on: panel)
            sendSyntheticClick(count: 2, at: targetWindowPoint, timestamp: now + 0.04, eventBase: 104, on: panel)
        }
        synthesizingClick = false

        if commitSelectedText() { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            _ = self?.commitSelectedText()
        }
    }

    private func sendSyntheticClick(count: Int, at location: NSPoint, timestamp: TimeInterval, eventBase: Int, on panel: NSPanel) {
        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: location,
            modifierFlags: [],
            timestamp: timestamp,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: eventBase,
            clickCount: count,
            pressure: 1),
           let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: location,
            modifierFlags: [],
            timestamp: timestamp + 0.005,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: eventBase + 1,
            clickCount: count,
            pressure: 0)
        {
            panel.sendEvent(down)
            panel.sendEvent(up)
        }
    }

    @discardableResult
    private func commitSelectedText() -> Bool {
        guard !didCommit, let overlay = overlayView else { return false }
        let selected = overlay.selectedText
        let cleaned = cleanQuery(selected)
        guard !cleaned.isEmpty else { return false }
        didCommit = true
        close()
        onLookUp?(selected)
        return true
    }

    @objc private func lookUpFromMenu() {
        _ = commitSelectedText()
    }

    // MARK: - ImageAnalysisOverlayViewDelegate

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        // Only auto-commit once no mouse button is held and no context menu is
        // open, so drag-selecting a phrase or right-clicking is never cut short.
        guard !synthesizingClick, NSEvent.pressedMouseButtons == 0, !menuOpen else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.synthesizingClick, NSEvent.pressedMouseButtons == 0, !self.menuOpen else { return }
            _ = self.commitSelectedText()
        }
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, willOpen menu: NSMenu) {
        menuOpen = true
        clearHover()
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, didClose menu: NSMenu) {
        menuOpen = false
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldHandleKeyDownEvent event: NSEvent) -> Bool {
        if event.keyCode == 53 {  // Esc
            cancelToInput()
            return false
        }
        if event.keyCode == 36 || event.keyCode == 76 {  // Return / Enter
            if commitSelectedText() { return false }
        }
        return true
    }

    func overlayView(
        _ overlayView: ImageAnalysisOverlayView,
        updatedMenuFor menu: NSMenu,
        for event: NSEvent,
        at point: CGPoint
    ) -> NSMenu {
        if !cleanQuery(overlayView.selectedText).isEmpty {
            let item = NSMenuItem(
                title: L("liveText.menu.lookUp", "Look Up in Lookup"),
                action: #selector(lookUpFromMenu),
                keyEquivalent: "")
            item.target = self
            menu.insertItem(item, at: 0)
            menu.insertItem(.separator(), at: 1)
        }
        return menu
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        if isShown { close() }
    }
}
