import AppKit

// Shared look for the manager window: flat neutral surfaces a shade apart, hairline edges instead of shadows,
// system type with mono reserved for code, and one cobalt accent. Every color adapts to light and dark.

@MainActor
enum Theme {
    static func adaptive(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    static func hex(_ value: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: alpha
        )
    }

    /// Main content background.
    static let page = adaptive(light: hex(0xFCFCFC), dark: hex(0x0E0E0E))
    /// Sidebar and status strip.
    static let panel = adaptive(light: hex(0xF4F4F5), dark: hex(0x141414))
    /// Cards, fields, and secondary buttons.
    static let raised = adaptive(light: hex(0xFFFFFF), dark: hex(0x1B1B1D))
    /// Text editors and code blocks set into a card.
    static let inset = adaptive(light: hex(0xF7F7F8), dark: hex(0x111112))
    static let hover = adaptive(light: hex(0x000000, alpha: 0.04), dark: hex(0xFFFFFF, alpha: 0.05))
    static let selection = adaptive(light: hex(0x000000, alpha: 0.065), dark: hex(0xFFFFFF, alpha: 0.085))
    static let edge = adaptive(light: hex(0xE4E4E7), dark: hex(0xFFFFFF, alpha: 0.09))
    static let ink = adaptive(light: hex(0x18181B), dark: hex(0xF4F4F5))
    static let inkMuted = adaptive(light: hex(0x5C5C66), dark: hex(0xAAAAB3))
    static let inkSubtle = adaptive(light: hex(0x73737D), dark: hex(0x8E8E98))
    static let accent = adaptive(light: hex(0x2F5BEA), dark: hex(0x6C93FF))
    static let onAccent = adaptive(light: hex(0xFFFFFF), dark: hex(0x0B1229))
    static let pass = adaptive(light: hex(0x0A7A54), dark: hex(0x34D399))
    static let warn = adaptive(light: hex(0x9A5B00), dark: hex(0xFBBF24))
    static let fail = adaptive(light: hex(0xDC2626), dark: hex(0xF87171))

    static func tint(_ color: NSColor, _ amount: CGFloat = 0.12) -> NSColor {
        NSColor(name: nil) { appearance in
            var resolved = color
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.sRGB) ?? color
            }
            return resolved.withAlphaComponent(amount)
        }
    }

    static func text(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        .systemFont(ofSize: size, weight: weight)
    }

    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedSystemFont(ofSize: size, weight: weight)
    }

    static let sidebarWidth: CGFloat = 216
    static let topBarHeight: CGFloat = 52
    static let formLabelWidth: CGFloat = 200
}

/// A flat filled rectangle with an optional hairline border. Colors re-resolve when the appearance changes.
class SurfaceView: NSView {
    var fill: NSColor? { didSet { needsDisplay = true } }
    var stroke: NSColor? { didSet { needsDisplay = true } }
    var radius: CGFloat { didSet { needsDisplay = true } }

    init(fill: NSColor? = nil, stroke: NSColor? = nil, radius: CGFloat = 0) {
        self.fill = fill
        self.stroke = stroke
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = fill?.cgColor
        layer?.borderColor = stroke?.cgColor
        layer?.borderWidth = stroke == nil ? 0 : 1
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
    }
}

@MainActor
func hairline(vertical: Bool = false) -> NSView {
    let line = SurfaceView(fill: Theme.edge)
    if vertical {
        line.widthAnchor.constraint(equalToConstant: 1).isActive = true
    } else {
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
    }
    return line
}

@MainActor
func textLabel(
    _ string: String,
    size: CGFloat = 13,
    weight: NSFont.Weight = .regular,
    color: NSColor = Theme.ink,
    mono: Bool = false,
    wraps: Bool = false
) -> NSTextField {
    let label = wraps ? NSTextField(wrappingLabelWithString: string) : NSTextField(labelWithString: string)
    label.font = mono ? Theme.mono(size, weight) : Theme.text(size, weight)
    label.textColor = color
    label.translatesAutoresizingMaskIntoConstraints = false
    if wraps {
        label.isSelectable = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    } else {
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    return label
}

/// Push button drawn in the window's own style. `primary` is the one action a view is asking for.
final class ActionButton: NSButton {
    enum Style {
        case primary
        case secondary
        case quiet
    }

    var style: Style { didSet { refresh() } }
    var label: String { didSet { refresh() } }
    private var hovering = false
    private var hoverArea: NSTrackingArea?

    init(_ label: String, style: Style = .secondary, target: AnyObject?, action: Selector?) {
        self.style = style
        self.label = label
        super.init(frame: .zero)
        self.target = target
        self.action = action
        title = label
        isBordered = false
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isEnabled: Bool { didSet { refresh() } }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(attributedTitle.size().width) + 24, height: 28)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        refresh()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        refresh()
    }

    private func refresh() {
        let textColor: NSColor
        switch style {
        case .primary:
            textColor = Theme.onAccent
        case .secondary:
            textColor = Theme.ink
        case .quiet:
            textColor = Theme.inkMuted
        }
        title = label
        attributedTitle = NSAttributedString(string: label, attributes: [
            .font: Theme.text(12.5, .medium),
            .foregroundColor: textColor
        ])
        alphaValue = isEnabled ? 1 : 0.4
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch style {
            case .primary:
                layer?.backgroundColor = (hovering && isEnabled
                    ? Theme.accent.blended(withFraction: 0.12, of: .black) ?? Theme.accent
                    : Theme.accent).cgColor
                layer?.borderWidth = 0
            case .secondary:
                layer?.backgroundColor = (hovering && isEnabled
                    ? Theme.raised.blended(withFraction: 0.06, of: Theme.ink) ?? Theme.raised
                    : Theme.raised).cgColor
                layer?.borderColor = Theme.edge.cgColor
                layer?.borderWidth = 1
            case .quiet:
                layer?.backgroundColor = (hovering && isEnabled ? Theme.hover : NSColor.clear).cgColor
                layer?.borderWidth = 0
            }
        }
        invalidateIntrinsicContentSize()
    }
}

/// A small on/off filter. Keeps `state` like a checkbox so existing logic can read it.
final class ChipButton: NSButton {
    private let label: String

    init(_ label: String, target: AnyObject?, action: Selector?) {
        self.label = label
        super.init(frame: .zero)
        self.target = target
        self.action = action
        title = label
        isBordered = false
        setButtonType(.onOff)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var state: NSControl.StateValue { didSet { refresh() } }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(attributedTitle.size().width) + 22, height: 24)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    override func sendAction(_ action: Selector?, to target: Any?) -> Bool {
        refresh()
        return super.sendAction(action, to: target)
    }

    private func refresh() {
        let isOn = state == .on
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Theme.text(12, .medium),
            .foregroundColor: isOn ? Theme.accent : Theme.inkMuted
        ]
        attributedTitle = NSAttributedString(string: label, attributes: attributes)
        attributedAlternateTitle = NSAttributedString(string: label, attributes: attributes)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (isOn ? Theme.tint(Theme.accent, 0.12) : NSColor.clear).cgColor
            layer?.borderColor = (isOn ? Theme.tint(Theme.accent, 0.35) : Theme.edge).cgColor
            layer?.borderWidth = 1
        }
    }
}

/// One destination in the sidebar.
final class SidebarItem: NSView {
    private let iconView = NSImageView()
    private let titleLabel: NSTextField
    private let background = SurfaceView(radius: 7)
    private let onSelect: () -> Void
    private var hovering = false
    private var hoverArea: NSTrackingArea?

    var isSelected = false {
        didSet {
            refresh()
            setAccessibilitySelected(isSelected)
        }
    }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
    }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " || event.charactersIgnoringModifiers == "\r" {
            onSelect()
        } else {
            super.keyDown(with: event)
        }
    }

    init(title: String, symbol: String, onSelect: @escaping () -> Void) {
        self.onSelect = onSelect
        titleLabel = textLabel(title, size: 13, weight: .medium, color: Theme.inkMuted)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)

        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(background)
        addSubview(iconView)
        addSubview(titleLabel)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        refresh()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        refresh()
    }

    override func mouseDown(with event: NSEvent) {
        onSelect()
    }

    override func accessibilityPerformPress() -> Bool {
        onSelect()
        return true
    }

    override var mouseDownCanMoveWindow: Bool { false }

    private func refresh() {
        background.fill = isSelected ? Theme.selection : (hovering ? Theme.hover : nil)
        titleLabel.textColor = isSelected ? Theme.ink : Theme.inkMuted
        iconView.contentTintColor = isSelected ? Theme.ink : Theme.inkMuted
    }
}

/// A small filled circle used for watcher and engine state.
final class StatusDot: SurfaceView {
    init(color: NSColor = Theme.inkSubtle) {
        super.init(fill: color, radius: 4)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 8),
            heightAnchor.constraint(equalToConstant: 8)
        ])
    }
}

/// Selection for list rows: a soft rounded fill that never turns the text white.
final class ListRowView: NSTableRowView {
    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else {
            return
        }
        Theme.selection.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 8, dy: 1), xRadius: 7, yRadius: 7).fill()
    }
}

/// What a commit row shows: the outcome a reader cares about, not just that a review ran.
struct ReviewRowPresentation {
    let symbol: String
    let color: NSColor
    let trailing: String
    let dimmed: Bool
}

final class ReviewRowCell: NSTableCellView {
    private let iconView = NSImageView()
    private let subjectLabel = textLabel("", size: 13, weight: .medium)
    private let metaLabel = textLabel("", size: 11.5, color: Theme.inkMuted)
    private let trailingLabel = textLabel("", size: 11.5, weight: .medium)

    init() {
        super.init(frame: .zero)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        trailingLabel.alignment = .right
        trailingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailingLabel.setContentHuggingPriority(.required, for: .horizontal)
        metaLabel.maximumNumberOfLines = 1
        metaLabel.cell?.usesSingleLineMode = true
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(iconView)
        addSubview(subjectLabel)
        addSubview(metaLabel)
        addSubview(trailingLabel)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            iconView.centerYAnchor.constraint(equalTo: subjectLabel.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            subjectLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            subjectLabel.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            subjectLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingLabel.leadingAnchor, constant: -10),
            trailingLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            trailingLabel.firstBaselineAnchor.constraint(equalTo: subjectLabel.firstBaselineAnchor),
            metaLabel.leadingAnchor.constraint(equalTo: subjectLabel.leadingAnchor),
            metaLabel.topAnchor.constraint(equalTo: subjectLabel.bottomAnchor, constant: 3),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(subject: String, meta: NSAttributedString, presentation: ReviewRowPresentation) {
        subjectLabel.stringValue = subject
        subjectLabel.textColor = presentation.dimmed ? Theme.inkMuted : Theme.ink
        subjectLabel.font = Theme.text(13, presentation.dimmed ? .regular : .medium)
        metaLabel.attributedStringValue = meta
        iconView.image = NSImage(systemSymbolName: presentation.symbol, accessibilityDescription: presentation.trailing)
        iconView.contentTintColor = presentation.color
        trailingLabel.stringValue = presentation.trailing
        trailingLabel.textColor = presentation.dimmed ? Theme.inkSubtle : presentation.color
    }
}

/// One parsed line of a review report: `[score|category] path:line - description`.
struct ReviewFindingLine {
    let score: Int?
    let category: String
    let location: String
    let description: String

    init(_ line: String) {
        let pattern = #"^\[([0-9]+)\|([^\]]*)\]\s+(\S+)\s+-\s+(.*)$"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
           match.numberOfRanges == 5 {
            func group(_ index: Int) -> String {
                Range(match.range(at: index), in: line).map { String(line[$0]) } ?? ""
            }
            score = Int(group(1))
            category = group(2)
            location = group(3)
            description = group(4)
        } else {
            score = nil
            category = ""
            location = ""
            description = line
        }
    }

    /// Matches the report verdict thresholds: 95 and above fails the commit, 80 and above warns.
    @MainActor
    var color: NSColor {
        guard let score else {
            return Theme.inkMuted
        }
        if score >= 95 {
            return Theme.fail
        }
        return score >= 80 ? Theme.warn : Theme.inkMuted
    }
}

final class FindingRowView: NSView {
    init(_ finding: ReviewFindingLine) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let chip = SurfaceView(fill: Theme.tint(finding.color, 0.13), radius: 5)
        let scoreLabel = textLabel(finding.score.map(String.init) ?? "–", size: 11, weight: .semibold, color: finding.color, mono: true)
        scoreLabel.alignment = .center
        chip.addSubview(scoreLabel)

        let locationLabel = textLabel(finding.location, size: 11.5, color: Theme.inkMuted, mono: true)
        locationLabel.lineBreakMode = .byTruncatingMiddle
        locationLabel.isSelectable = true
        let categoryLabel = textLabel(finding.category, size: 11.5, color: Theme.inkSubtle)
        categoryLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        categoryLabel.setContentHuggingPriority(.required, for: .horizontal)
        let descriptionLabel = textLabel(finding.description, size: 13, wraps: true)

        addSubview(chip)
        addSubview(locationLabel)
        addSubview(categoryLabel)
        addSubview(descriptionLabel)
        NSLayoutConstraint.activate([
            chip.leadingAnchor.constraint(equalTo: leadingAnchor),
            chip.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            chip.widthAnchor.constraint(equalToConstant: 34),
            chip.heightAnchor.constraint(equalToConstant: 20),
            scoreLabel.centerXAnchor.constraint(equalTo: chip.centerXAnchor),
            scoreLabel.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
            locationLabel.leadingAnchor.constraint(equalTo: chip.trailingAnchor, constant: 10),
            locationLabel.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
            locationLabel.trailingAnchor.constraint(lessThanOrEqualTo: categoryLabel.leadingAnchor, constant: -10),
            categoryLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            categoryLabel.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
            descriptionLabel.leadingAnchor.constraint(equalTo: locationLabel.leadingAnchor),
            descriptionLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            descriptionLabel.topAnchor.constraint(equalTo: chip.bottomAnchor, constant: 6),
            descriptionLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}

/// A rounded label such as "Fail" or "Ready".
final class BadgeView: SurfaceView {
    init(_ text: String, color: NSColor) {
        super.init(fill: Theme.tint(color, 0.13), radius: 6)
        let label = textLabel(text, size: 12, weight: .semibold, color: color)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 24)
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
    }
}

/// A group of settings: rows with a label on the left and a control on the right, split by hairlines.
final class FormCard: SurfaceView {
    private let stack = NSStackView()

    init() {
        super.init(fill: Theme.raised, stroke: Theme.edge, radius: 10)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    private func append(_ view: NSView) {
        if !stack.arrangedSubviews.isEmpty {
            let line = hairline()
            stack.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    /// `controls` share the space to the right of the label; the first one stretches unless `stretch` is false.
    func addRow(title: String, hint: String? = nil, controls: [NSView], stretch: Bool = true) {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let labels = NSStackView()
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        labels.translatesAutoresizingMaskIntoConstraints = false
        labels.addArrangedSubview(textLabel(title, size: 13))
        if let hint {
            let hintLabel = textLabel(hint, size: 11.5, color: Theme.inkMuted, wraps: true)
            hintLabel.isSelectable = false
            labels.addArrangedSubview(hintLabel)
            hintLabel.widthAnchor.constraint(lessThanOrEqualTo: labels.widthAnchor).isActive = true
        }

        let controlStack = NSStackView(views: controls)
        controlStack.orientation = .horizontal
        controlStack.alignment = .centerY
        controlStack.spacing = 8
        controlStack.translatesAutoresizingMaskIntoConstraints = false
        for control in controls {
            control.translatesAutoresizingMaskIntoConstraints = false
            // Without this, VoiceOver reads a field or a switch without saying what it is for.
            if !(control is NSButton) {
                control.setAccessibilityLabel(control.accessibilityLabel() ?? title)
            }
        }
        if stretch, let first = controls.first {
            first.setContentHuggingPriority(.defaultLow, for: .horizontal)
            first.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        row.addSubview(labels)
        row.addSubview(controlStack)
        var constraints = [
            labels.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
            labels.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            labels.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 10),
            controlStack.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -16),
            controlStack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            controlStack.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 9),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ]
        constraints.append(controlStack.leadingAnchor.constraint(equalTo: labels.trailingAnchor, constant: 16))
        if stretch {
            // The label keeps a fixed column so fields line up down the card.
            constraints.append(labels.widthAnchor.constraint(equalToConstant: Theme.formLabelWidth))
        } else {
            // A switch or a short number: the label takes the row and the control sits at the end.
            controlStack.setHuggingPriority(.required, for: .horizontal)
            controlStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        NSLayoutConstraint.activate(constraints)
        append(row)
    }

    /// A block that spans the card, such as a prompt editor or a note.
    func addBlock(_ view: NSView, insets: NSEdgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 14, right: 16)) {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: insets.left),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -insets.right),
            view.topAnchor.constraint(equalTo: container.topAnchor, constant: insets.top),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -insets.bottom)
        ])
        append(container)
    }
}

/// "2 minutes ago" style time for commit rows, falling back to a short date after a week.
func relativeReviewTime(_ isoDate: String, now: Date = Date()) -> String {
    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard let date = ISO8601DateFormatter().date(from: isoDate) ?? withFraction.date(from: isoDate) else {
        return String(isoDate.prefix(16)).replacingOccurrences(of: "T", with: " ")
    }
    let seconds = now.timeIntervalSince(date)
    if seconds < 60 {
        return "just now"
    }
    if seconds < 3_600 {
        return "\(Int(seconds / 60))m ago"
    }
    if seconds < 86_400 {
        return "\(Int(seconds / 3_600))h ago"
    }
    if seconds < 7 * 86_400 {
        return "\(Int(seconds / 86_400))d ago"
    }
    let formatter = DateFormatter()
    formatter.dateFormat = Calendar.current.isDate(date, equalTo: now, toGranularity: .year) ? "d MMM" : "d MMM yyyy"
    return formatter.string(from: date)
}

func fullReviewTime(_ isoDate: String) -> String {
    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard let date = ISO8601DateFormatter().date(from: isoDate) ?? withFraction.date(from: isoDate) else {
        return isoDate
    }
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
}

/// A scroll view whose document always matches its width, so long prompts wrap instead of running off the edge.
final class WrappingScrollView: NSScrollView {
    var onWidthChange: (() -> Void)?
    private var lastWidth: CGFloat = 0

    override func layout() {
        super.layout()
        let width = contentSize.width
        guard width > 0, abs(width - lastWidth) > 0.5 else {
            return
        }
        lastWidth = width
        if let documentView, abs(documentView.frame.width - width) > 0.5 {
            documentView.setFrameSize(NSSize(width: width, height: documentView.frame.height))
        }
        DispatchQueue.main.async { [weak self] in
            self?.onWidthChange?()
        }
    }
}

/// Empty chrome that moves the window when dragged and zooms it on a double click, like a title bar.
final class WindowDragView: NSView {
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.performZoom(nil)
        } else {
            window?.performDrag(with: event)
        }
    }
}
