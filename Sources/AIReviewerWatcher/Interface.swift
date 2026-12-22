import AppKit

// Shared look for the window. Every page has the same three parts: where you are, a list that already answers the
// usual question, and one thing in full. Cool grey surfaces a shade apart, hairlines instead of boxes and shadows,
// system type with mono kept for code, and colour only for what needs a look. The score scale is the one ornament.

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

    /// The thing being read.
    static let page = adaptive(light: hex(0xFFFFFF), dark: hex(0x1D2024))
    static let panel = adaptive(light: hex(0xEEF0F3), dark: hex(0x272B31))
    static let list = adaptive(light: hex(0xF8F9FA), dark: hex(0x212429))
    /// Secondary buttons and messages.
    static let raised = adaptive(light: hex(0xFFFFFF), dark: hex(0x2B3036))
    /// Text editors, logs and code.
    static let inset = adaptive(light: hex(0xF3F5F7), dark: hex(0x272C32))
    static let code = adaptive(light: hex(0xEBEEF2), dark: hex(0x343A42))
    static let hover = adaptive(light: hex(0x1B1F24, alpha: 0.05), dark: hex(0xFFFFFF, alpha: 0.05))
    static let selection = adaptive(light: hex(0xDFE6F5), dark: hex(0x2F3D5E))
    static let edge = adaptive(light: hex(0xDFE3E8), dark: hex(0x3A4048))
    static let ink = adaptive(light: hex(0x1B1F24), dark: hex(0xECEFF3))
    static let inkMuted = adaptive(light: hex(0x55606B), dark: hex(0xAEB7C2))
    static let inkSubtle = adaptive(light: hex(0x5F6873), dark: hex(0xA0A9B5))
    static let accent = adaptive(light: hex(0x2B56C6), dark: hex(0x8CAAF5))
    static let onAccent = adaptive(light: hex(0xFFFFFF), dark: hex(0x10182B))
    static let pass = adaptive(light: hex(0x1F6A43), dark: hex(0x6CC793))
    static let warn = adaptive(light: hex(0x9C4F00), dark: hex(0xF0A64A))
    static let fail = adaptive(light: hex(0xB4262A), dark: hex(0xFF8E8B))
    /// Marks on the score scale for findings that are only notes, and the two zones that are more than that.
    static let note = adaptive(light: hex(0x7D8794), dark: hex(0x8E98A5))
    static let warnZone = adaptive(light: hex(0xFBECD9), dark: hex(0x46331A))
    static let failZone = adaptive(light: hex(0xF9DFDF), dark: hex(0x4D2626))

    /// The colour of a score, on the same thresholds as the verdict.
    static func score(_ score: Int?, note: NSColor = Theme.note) -> NSColor {
        guard let score, score >= ReviewScore.warn else {
            return note
        }
        return score >= ReviewScore.fail ? fail : warn
    }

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

    static let sidebarWidth: CGFloat = 172
    static let listWidth: CGFloat = 366
    static let paneInset: CGFloat = 28
    static let formLabelWidth: CGFloat = 176
    static let formWidth: CGFloat = 680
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
        layer?.cornerRadius = 6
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
        NSSize(width: ceil(attributedTitle.size().width) + (style == .quiet ? 0 : 24), height: 26)
    }

    /// A quiet button is only text until the pointer is over it, so its text is what lines up with everything else.
    override var alignmentRectInsets: NSEdgeInsets {
        style == .quiet ? NSEdgeInsets(top: 0, left: 7, bottom: 0, right: 7) : NSEdgeInsets()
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
            textColor = Theme.accent
        }
        title = label
        attributedTitle = NSAttributedString(string: label, attributes: [
            .font: Theme.text(13, style == .primary ? .medium : .regular),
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

/// One parsed line of a review report: `[score|category] path:line - description`. The path can be missing.
struct ReviewFindingLine {
    let score: Int?
    let category: String
    let location: String
    let description: String

    private static let pattern = try? NSRegularExpression(pattern: #"^\[([0-9]+)\|([^\]]*)\]\s+(?:(\S+)\s+-\s+)?(.*)$"#)

    init(_ line: String) {
        guard let match = Self.pattern?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
            score = nil
            category = ""
            location = ""
            description = line
            return
        }
        func group(_ index: Int) -> String {
            Range(match.range(at: index), in: line).map { String(line[$0]) } ?? ""
        }
        score = Int(group(1))
        category = group(2)
        // Older reports name the reviewer's own copy of a file; the repository has it without that folder.
        let file = group(3)
        location = file.hasPrefix("snapshots/") ? String(file.dropFirst("snapshots/".count)) : file
        description = group(4)
    }
}

/// Settings that belong together: a label on the left, a control on the right, hairlines in between.
final class FormSection: NSView {
    private let stack = NSStackView()

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        stack.pin(to: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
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
            let hintLabel = textLabel(hint, size: 12, color: Theme.inkMuted, wraps: true)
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
            labels.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            labels.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            labels.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 11),
            controlStack.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            controlStack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            controlStack.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 9),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 46),
            controlStack.leadingAnchor.constraint(equalTo: labels.trailingAnchor, constant: 20)
        ]
        if stretch {
            // The label keeps a fixed column so fields line up down the page.
            constraints.append(labels.widthAnchor.constraint(equalToConstant: Theme.formLabelWidth))
        } else {
            // A switch or a short number: the label takes the row and the control sits at the end.
            controlStack.setHuggingPriority(.required, for: .horizontal)
            controlStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        NSLayoutConstraint.activate(constraints)
        append(row)
    }

    /// Something that spans the section, such as a prompt editor or a line of status.
    func addBlock(_ view: NSView, top: CGFloat = 12, bottom: CGFloat = 12) {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        view.pin(to: container, NSEdgeInsets(top: top, left: 0, bottom: bottom, right: 0))
        append(container)
    }
}

func reviewDate(_ isoDate: String) -> Date? {
    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return ISO8601DateFormatter().date(from: isoDate) ?? withFraction.date(from: isoDate)
}

/// "today", "yesterday" or "19 Dec", for use inside a sentence.
func dayInWords(_ date: Date, now: Date = Date()) -> String {
    let calendar = Calendar.current
    if calendar.isDate(date, inSameDayAs: now) {
        return "today"
    }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
        return "yesterday"
    }
    let formatter = DateFormatter()
    formatter.setLocalizedDateFormatFromTemplate(calendar.isDate(date, equalTo: now, toGranularity: .year) ? "d MMM" : "d MMM yyyy")
    return "on \(formatter.string(from: date))"
}

func clockTime(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateStyle = .none
    formatter.timeStyle = .short
    return formatter.string(from: date)
}

/// "Today at 09:18", for the top of a review.
func fullReviewTime(_ isoDate: String) -> String {
    guard let date = reviewDate(isoDate) else {
        return isoDate
    }
    let day = dayInWords(date)
    let start = day.hasPrefix("on ") ? String(day.dropFirst(3)) : day.prefix(1).uppercased() + day.dropFirst()
    return "\(start) at \(clockTime(date))"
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

/// One side of the split view. What it holds is given the pane's size and never the other way round, so a long line on
/// one page cannot move the divider or keep the window from being made smaller.
final class PaneView: NSView {
    private let held: NSView

    init(holding view: NSView) {
        held = view
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        view.translatesAutoresizingMaskIntoConstraints = true
        view.autoresizingMask = []
        addSubview(view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        if held.frame != bounds, bounds.width > 0 {
            held.frame = bounds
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

extension NSView {
    func pin(to other: NSView, _ insets: NSEdgeInsets = NSEdgeInsets()) {
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: other.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: other.trailingAnchor, constant: -insets.right),
            topAnchor.constraint(equalTo: other.topAnchor, constant: insets.top),
            bottomAnchor.constraint(equalTo: other.bottomAnchor, constant: -insets.bottom)
        ])
    }
}
