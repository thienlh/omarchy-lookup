import AppKit
import LookupCore

/// What the panel offers when there is a choice to make rather than an entry
/// to read: recent words with an empty field, and when the query matches no
/// headword, the headwords it is a prefix of.
enum ListRow: Equatable {
    case header(String)
    case word(String, query: String, detail: String, recent: Bool)

    var isSelectable: Bool {
        if case .header = self { return false }
        return true
    }
}

/// Shared geometry: rows sit at the same inset as the search field and use
/// its radius, so the highlight's corners nest inside the panel's the way the
/// field's do. Apple asks for shapes "concentric to their containers".
enum Metrics {
    static let panelRadius: CGFloat = 18
    static let inset: CGFloat = 8
    static let innerRadius: CGFloat = panelRadius - inset
    static let rowHeight: CGFloat = 32
    static let headerHeight: CGFloat = 26
}

final class ResultList: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let scrollView = NSScrollView()
    let tableView = NSTableView()
    var rows: [ListRow] = [] {
        didSet {
            let index = tableView.selectedRow
            let previous = oldValue.indices.contains(index) ? oldValue[index] : nil
            tableView.reloadData()
            // Only preserve an explicit suggestion selection across a header refresh
            // for the same query; Recent lists always start at the most recent item.
            if case .word(let word, let query, _, false) = previous,
               let kept = rows.firstIndex(where: {
                   if case .word(let w, let q, _, false) = $0 { w == word && q == query } else { false }
               })
            {
                select(kept)
            } else {
                resetSelection()
            }
        }
    }

    var onOpen: (ListRow) -> Void = { _ in }
    var onSelectionChange: () -> Void = {}

    override init() {
        super.init()
        let column = NSTableColumn(identifier: .init("row"))
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = .zero
        tableView.selectionHighlightStyle = .regular
        tableView.focusRingType = .none
        tableView.floatsGroupRows = false
        tableView.gridStyleMask = []
        // The field keeps the keyboard; the list is driven from it, as in Rex
        // and Spotlight, so typing never stops to move a selection.
        tableView.refusesFirstResponder = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(clicked)
        tableView.setAccessibilityLabel(L("panel.list.accessibilityLabel", "Results"))

        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
    }

    var selectedRow: ListRow? {
        let index = tableView.selectedRow
        return rows.indices.contains(index) ? rows[index] : nil
    }

    /// Height of every row together, for sizing the panel to fit.
    var contentHeight: CGFloat {
        rows.reduce(0) { $0 + height(of: $1) }
    }

    /// Recent lists select the most recent word; suggestions start unselected
    /// so Return commits the typed field unless the user navigates or clicks.
    func resetSelection() {
        let isRecent = rows.contains { if case .word(_, _, _, true) = $0 { true } else { false } }
        select(isRecent ? rows.firstIndex(where: \.isSelectable) : nil)
    }

    /// Move the highlight, skipping section headers. On suggestions, stepping up
    /// past the first row clears the selection so Return commits the field again.
    func move(_ step: Int) {
        var index = tableView.selectedRow
        if index < 0 {
            guard step > 0 else { return }
            index = -1
        }
        repeat {
            index += step
        } while rows.indices.contains(index) && !rows[index].isSelectable
        if rows.indices.contains(index) {
            select(index)
        } else if step < 0, case .word(_, _, _, false) = selectedRow {
            select(nil)
        }
    }

    private func select(_ index: Int?) {
        guard let index else {
            tableView.deselectAll(nil)
            markHighlighted()
            onSelectionChange()
            return
        }
        tableView.selectRowIndexes([index], byExtendingSelection: false)
        tableView.scrollRowToVisible(index)
        markHighlighted()
        onSelectionChange()
    }

    @objc private func clicked() {
        let index = tableView.clickedRow
        guard rows.indices.contains(index), rows[index].isSelectable else { return }
        onOpen(rows[index])
    }

    private func height(of row: ListRow) -> CGFloat {
        if case .header = row { return Metrics.headerHeight }
        return Metrics.rowHeight
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { height(of: rows[row]) }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { !rows[row].isSelectable }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { rows[row].isSelectable }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { RowBackground() }

    func tableViewSelectionDidChange(_ notification: Notification) {
        markHighlighted()
        onSelectionChange()
    }

    private func markHighlighted() {
        tableView.enumerateAvailableRowViews { rowView, _ in
            (rowView.view(atColumn: 0) as? RowCell)?.isHighlighted = rowView.isSelected
        }
    }

    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        (rowView.view(atColumn: 0) as? RowCell)?.isHighlighted = rowView.isSelected
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let title):
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            label.textColor = .secondaryLabelColor
            return RowCell(icon: nil, title: NSAttributedString(attributedString: label.attributedStringValue),
                           detail: nil, header: true)
        case .word(let word, let query, let detail, let recent):
            let title = NSMutableAttributedString(string: word, attributes: Self.plain)
            let matched = matchedPrefixLength(word, query)
            if matched > 0 {
                let range = NSRange(word.startIndex..<word.index(word.startIndex, offsetBy: matched), in: word)
                title.addAttributes(Self.matched, range: range)
            }
            return RowCell(icon: recent ? "clock.arrow.circlepath" : "text.book.closed",
                           title: title, detail: detail, header: false)
        }
    }

    /// Typed letters are bold and tinted, so it is clear why a word is listed.
    private static let plain: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor,
    ]
    private static let matched: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.controlAccentColor,
    ]
}

/// The selection: a rounded rectangle at the field's inset and radius, in a
/// muted accent so the white text on it stays legible.
final class RowBackground: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: Metrics.inset, dy: 1)
        NSColor.controlAccentColor.withAlphaComponent(0.4).setFill()
        NSBezierPath(roundedRect: rect, xRadius: Metrics.innerRadius, yRadius: Metrics.innerRadius).fill()
    }

    // Never the emphasized style: it would turn the row's text white. The
    // muted tint keeps normal text legible in light and dark mode alike.
    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override func drawBackground(in dirtyRect: NSRect) {}

    // Group rows draw a hairline under themselves; the headers here are
    // labels, not dividers.
    override func drawSeparator(in dirtyRect: NSRect) {}
}

final class RowCell: NSTableCellView {
    private let title: NSAttributedString

    /// On the highlighted row the tinted match would sit on a tint of the
    /// same colour, so it keeps its weight but takes the label colour. Set by
    /// the list rather than through the emphasized background style, which
    /// turns text white and is unreadable on the muted highlight in light mode.
    var isHighlighted = false {
        didSet {
            guard isHighlighted != oldValue, let field = textField else { return }
            guard isHighlighted else {
                field.attributedStringValue = title
                return
            }
            let plain = NSMutableAttributedString(attributedString: title)
            plain.addAttribute(.foregroundColor, value: NSColor.labelColor, range: NSRange(location: 0, length: plain.length))
            field.attributedStringValue = plain
        }
    }

    init(icon: String?, title: NSAttributedString, detail: String?, header: Bool) {
        self.title = title
        super.init(frame: .zero)
        let titleField = NSTextField(labelWithAttributedString: title)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var views: [NSView] = []
        if let icon, let image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) {
            let imageView = NSImageView(image: image)
            imageView.symbolConfiguration = .init(pointSize: 13, weight: .regular)
            imageView.contentTintColor = .secondaryLabelColor
            imageView.widthAnchor.constraint(equalToConstant: 18).isActive = true
            views.append(imageView)
        }
        views.append(titleField)
        views.append(NSView())  // pushes the detail to the trailing edge
        if let detail, !detail.isEmpty {
            let detailField = NSTextField(labelWithString: detail)
            detailField.font = .systemFont(ofSize: 12)
            detailField.textColor = .tertiaryLabelColor
            detailField.alignment = .right
            detailField.setContentCompressionResistancePriority(.required, for: .horizontal)
            views.append(detailField)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = header ? .lastBaseline : .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let horizontal = Metrics.inset + 12
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontal),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontal),
            header ? stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
                : stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        textField = titleField
        setAccessibilityLabel([title.string, detail].compactMap { $0 }.joined(separator: ", "))
    }

    required init?(coder: NSCoder) { fatalError() }
}
