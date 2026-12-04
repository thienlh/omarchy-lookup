import AppKit

/// The bottom bar: what the keys do right now. The panel has no menu bar of
/// its own while another app is active, so this is the only place its
/// shortcuts can be discovered. It follows the selection, and an action that
/// does not apply is dimmed and announced as unavailable, not hidden, so the
/// layout does not jump.
final class Footer: NSView {
    struct Hint: Equatable {
        let label: String
        let keys: String
        var available = true
    }

    private let stack = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        let divider = NSBox()
        divider.boxType = .separator
        stack.orientation = .horizontal
        stack.spacing = 14
        stack.alignment = .centerY
        for view in [divider, stack] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.inset - 6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 0.5),
            heightAnchor.constraint(equalToConstant: Self.height),
        ])
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    static let height: CGFloat = 36

    var hints: [Hint] = [] {
        didSet {
            guard hints != oldValue else { return }
            stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            hints.forEach { stack.addArrangedSubview(Self.view(for: $0)) }
        }
    }

    private static func view(for hint: Hint) -> NSView {
        let label = NSTextField(labelWithString: hint.label)
        label.font = .systemFont(ofSize: 12)
        label.textColor = hint.available ? .secondaryLabelColor : .tertiaryLabelColor
        let row = NSStackView(views: [label, Keycap(hint.keys, available: hint.available)])
        row.spacing = 6
        row.alignment = .centerY
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.staticText)
        row.setAccessibilityLabel(hint.label + " " + hint.keys + (hint.available ? "" : " " + L("footer.unavailable", "(unavailable)")))
        return row
    }
}

/// A key drawn as a keycap: a hairline rounded box around the glyphs.
final class Keycap: NSView {
    init(_ keys: String, available: Bool) {
        super.init(frame: .zero)
        let label = NSTextField(labelWithString: keys)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = available ? .secondaryLabelColor : .tertiaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            widthAnchor.constraint(greaterThanOrEqualTo: label.widthAnchor, constant: 12),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 22),
            { let fit = widthAnchor.constraint(equalTo: label.widthAnchor, constant: 12); fit.priority = .defaultHigh; return fit }(),
            heightAnchor.constraint(equalToConstant: 20),
        ])
        updateBorder()
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// A CGColor does not follow light and dark mode by itself.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorder()
    }

    private func updateBorder() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}
