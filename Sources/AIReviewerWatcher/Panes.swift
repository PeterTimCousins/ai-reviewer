import AppKit

// The parts the pages are made of: things you can press, rows in a list, and the 10 to 100 score scale.

/// Something drawn by hand that is pressed like a button, with the pointer, the keyboard or VoiceOver.
class PressableView: NSView {
    var onPress: () -> Void
    private(set) var hovering = false
    private var hoverArea: NSTrackingArea?

    init(label: String, onPress: @escaping () -> Void) {
        self.onPress = onPress
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func refresh() {}

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override var mouseDownCanMoveWindow: Bool { false }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6).fill()
    }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .downArrow?:
            window?.selectNextKeyView(self)
        case .upArrow?:
            window?.selectPreviousKeyView(self)
        default:
            if [" ", "\r"].contains(event.charactersIgnoringModifiers) {
                onPress()
            } else {
                super.keyDown(with: event)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        onPress()
    }

    override func accessibilityPerformPress() -> Bool {
        onPress()
        return true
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
}

/// One destination in the sidebar.
final class SidebarItem: PressableView {
    private let titleLabel: NSTextField
    private let background = SurfaceView(radius: 6)

    var isSelected = false {
        didSet {
            refresh()
            setAccessibilitySelected(isSelected)
        }
    }

    init(title: String, onPress: @escaping () -> Void) {
        titleLabel = textLabel(title, size: 13)
        super.init(label: title, onPress: onPress)
        addSubview(background)
        addSubview(titleLabel)
        background.pin(to: self)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        refresh()
    }

    override func refresh() {
        background.fill = isSelected ? Theme.selection : (hovering ? Theme.hover : nil)
        titleLabel.font = Theme.text(13, isSelected ? .semibold : .regular)
    }
}

/// A label that says when it changes. Used for messages, which show for a while and then make way.
final class MessageLabel: NSTextField {
    var onChange: ((String) -> Void)?

    override var stringValue: String {
        didSet {
            onChange?(stringValue)
        }
    }
}

/// How a review came out, in the words used everywhere: the list, a review, and Activity.
struct ReviewOutcome {
    let text: String
    let tone: ActivityTone

    init(verdict: String?, scores: [Int]) {
        let toFix = scores.filter { $0 >= ReviewScore.fail }.count
        let toLookAt = scores.filter { $0 >= ReviewScore.warn }.count
        if toFix > 0 {
            (text, tone) = ("\(toFix) to fix", .fail)
        } else if toLookAt > 0 {
            (text, tone) = ("\(toLookAt) to look at", .warn)
        } else if !scores.isEmpty {
            (text, tone) = (scores.count == 1 ? "1 note" : "\(scores.count) notes", .neutral)
        } else {
            (text, tone) = verdict == "PASS" ? ("Clean", .pass) : ("Reviewed", .neutral)
        }
    }
}

@MainActor
func toneColor(_ tone: ActivityTone) -> NSColor {
    switch tone {
    case .pass:
        return Theme.pass
    case .warn:
        return Theme.warn
    case .fail:
        return Theme.fail
    case .neutral, .quiet:
        return Theme.inkMuted
    }
}

// MARK: Score scale

/// Where a score sits between the two ends of the scale.
private func scalePosition(_ score: Int, from left: CGFloat, to right: CGFloat) -> CGFloat {
    let span = CGFloat(ReviewScore.highest - ReviewScore.lowest)
    let clamped = min(ReviewScore.highest, max(ReviewScore.lowest, score))
    return left + CGFloat(clamped - ReviewScore.lowest) / span * (right - left)
}

/// How often each step of five on the scale was used, for more findings than fit as separate marks.
private func scoreSteps(_ scores: [Int]) -> [(score: Int, count: Int)] {
    Dictionary(grouping: scores) { $0 / 5 * 5 }.map { ($0.key, $0.value.count) }.sorted { $0.score < $1.score }
}

/// The scale at the size of a word: every finding is a mark, and the tinted end is what needs a look.
final class MiniScaleView: NSView {
    var scores: [Int] = [] {
        didSet {
            needsDisplay = true
        }
    }
    /// How often each score was used, rather than one mark for each finding.
    var asBars = false {
        didSet {
            needsDisplay = true
        }
    }

    init(_ scores: [Int] = []) {
        self.scores = scores
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 92),
            heightAnchor.constraint(equalToConstant: 16)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func draw(_ dirtyRect: NSRect) {
        let left: CGFloat = 3, right = bounds.width - 3
        Theme.edge.setFill()
        NSRect(x: left, y: 2, width: right - left, height: 1).fill()
        let warn = zoneStart(ReviewScore.warn, from: left, to: right)
        Theme.tint(Theme.warn, 0.6).setFill()
        NSRect(x: warn, y: 2, width: right - warn, height: 1.5).fill()

        let steps = scoreSteps(scores)
        let tallest = steps.map(\.count).max() ?? 0
        guard !asBars, tallest <= 3 || scores.count <= 16 else {
            for step in steps {
                Theme.score(step.score).setFill()
                let height = max(2, 12 * (CGFloat(step.count) / CGFloat(tallest)).squareRoot())
                NSRect(x: scalePosition(step.score, from: left, to: right) - 1.5, y: 4, width: 3, height: height).fill()
            }
            return
        }
        var stacked: [Int: Int] = [:]
        for score in scores {
            let level = stacked[score, default: 0]
            stacked[score] = level + 1
            let radius: CGFloat = score >= ReviewScore.warn ? 2.6 : 1.7
            let center = NSPoint(x: scalePosition(score, from: left, to: right), y: min(14, 5.5 + CGFloat(level) * 3.6))
            Theme.score(score).setFill()
            NSBezierPath(ovalIn: NSRect(
                x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2
            )).fill()
        }
    }
}

/// Where the part of the scale from `score` upwards starts: just before it, so its own marks are inside.
private func zoneStart(_ score: Int, from left: CGFloat, to right: CGFloat) -> CGFloat {
    scalePosition(score, from: left, to: right) - 2.5 / CGFloat(ReviewScore.highest - ReviewScore.lowest) * (right - left)
}

/// The scale in full. With `onPick` every finding is a mark that leads to it; without, it shows how often each part
/// of the scale is used.
final class ScoreScaleView: NSView {
    private let scores: [Int]
    private var marks: [ScoreMark] = []
    private static let axis: CGFloat = 50

    init(_ scores: [Int], labels: [String] = [], onPick: ((Int) -> Void)? = nil) {
        self.scores = scores
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 70).isActive = true
        if let onPick {
            for (index, score) in scores.enumerated() {
                let mark = ScoreMark(score: score, label: labels.indices.contains(index) ? labels[index] : "") {
                    onPick(index)
                }
                mark.translatesAutoresizingMaskIntoConstraints = true
                marks.append(mark)
                addSubview(mark)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    private func position(_ score: Int) -> CGFloat {
        scalePosition(score, from: 8, to: bounds.width - 8)
    }

    override func layout() {
        super.layout()
        needsDisplay = true
        let tallest = Dictionary(grouping: scores) { $0 }.values.map(\.count).max() ?? 1
        // Equal scores stack, closer together when there are many, so ten findings always show as ten marks.
        let step = min(13, 32 / CGFloat(max(1, tallest - 1)))
        var stacked: [Int: Int] = [:]
        for (mark, score) in zip(marks, scores) {
            let level = stacked[score, default: 0]
            stacked[score] = level + 1
            mark.frame = NSRect(x: position(score) - 8, y: 41 - CGFloat(level) * step - 8, width: 16, height: 16)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let warn = zoneStart(ReviewScore.warn, from: 8, to: bounds.width - 8)
        let fail = zoneStart(ReviewScore.fail, from: 8, to: bounds.width - 8)
        Theme.warnZone.setFill()
        NSRect(x: warn, y: 4, width: fail - warn, height: Self.axis - 4).fill()
        Theme.failZone.setFill()
        NSRect(x: fail, y: 4, width: bounds.width - fail, height: Self.axis - 4).fill()

        if marks.isEmpty {
            let steps = scoreSteps(scores)
            let tallest = CGFloat(steps.map(\.count).max() ?? 1)
            let width = max(4, (position(15) - position(10)) - 4)
            for step in steps {
                Theme.score(step.score).setFill()
                let height = max(3, 40 * (CGFloat(step.count) / tallest).squareRoot())
                let bar = NSRect(x: position(step.score) - width / 2, y: Self.axis - height, width: width, height: height)
                NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
            }
        }
        Theme.note.setFill()
        NSRect(x: 0, y: Self.axis, width: bounds.width, height: 1).fill()

        func write(_ text: String, at x: CGFloat, align: CGFloat) {
            let string = NSAttributedString(string: text, attributes: [
                .font: Theme.text(11.5), .foregroundColor: Theme.inkMuted
            ])
            string.draw(at: NSPoint(x: x - string.size().width * align, y: Self.axis + 5))
        }
        write("\(ReviewScore.lowest)", at: 2, align: 0)
        write("Notes", at: position(45), align: 0.5)
        write("\(ReviewScore.warn), look", at: warn, align: 0)
        write("\(ReviewScore.fail), fix", at: bounds.width, align: 1)
    }
}

private final class ScoreMark: PressableView {
    private let score: Int

    init(score: Int, label: String, onPress: @escaping () -> Void) {
        self.score = score
        super.init(label: "Score \(score), \(label)", onPress: onPress)
        toolTip = "\(score): \(label)"
    }

    override func refresh() {
        needsDisplay = true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius: CGFloat = score >= ReviewScore.warn ? 6 : 4.5
        let dot = NSBezierPath(ovalIn: bounds.insetBy(dx: 8 - radius, dy: 8 - radius))
        Theme.score(score).setFill()
        dot.fill()
        if hovering {
            Theme.ink.setStroke()
            dot.lineWidth = 1.5
            dot.stroke()
        }
    }
}

// MARK: Lists

/// Selection that never turns the text white.
final class ListRowView: NSTableRowView {
    var isHeading = false

    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawBackground(in dirtyRect: NSRect) {
        Theme.list.setFill()
        bounds.fill()
        if !isHeading {
            Theme.edge.setFill()
            NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        Theme.selection.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - 1).fill()
    }
}

/// "engine/returns, 13 today" above the commits it covers.
final class ListHeadingCell: NSTableCellView {
    private let label = textLabel("", size: 12)

    init() {
        super.init(frame: .zero)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(name: String, detail: String) {
        label.attributedStringValue = headingText(name: name, detail: detail)
    }
}

@MainActor
func headingText(name: String, detail: String) -> NSAttributedString {
    let line = NSMutableParagraphStyle()
    line.lineBreakMode = .byTruncatingMiddle
    let text = NSMutableAttributedString(string: name, attributes: [
        .font: Theme.text(12, .semibold), .foregroundColor: Theme.ink, .paragraphStyle: line
    ])
    if !detail.isEmpty {
        text.append(NSAttributedString(string: ", \(detail)", attributes: [
            .font: Theme.text(12), .foregroundColor: Theme.inkMuted, .paragraphStyle: line
        ]))
    }
    return text
}

/// What a row in a list says: what it is, a quiet line about it, and how it is doing.
struct ListRowContent {
    var title: String
    var detail: NSAttributedString
    var scores: [Int]?
    var state = ""
    var stateColor: NSColor
    var quiet = false
    var scoresAsBars = false

    @MainActor
    init(
        title: String, detail: NSAttributedString, scores: [Int]? = nil, state: String = "",
        stateColor: NSColor = Theme.inkMuted, quiet: Bool = false
    ) {
        self.title = title
        self.detail = detail
        self.scores = scores
        self.state = state
        self.stateColor = stateColor
        self.quiet = quiet
    }

    @MainActor
    init(title: String, detail: String, scores: [Int]? = nil, state: String = "", stateColor: NSColor = Theme.inkMuted) {
        self.init(
            title: title,
            detail: NSAttributedString(string: detail, attributes: [.font: Theme.text(12), .foregroundColor: Theme.inkMuted]),
            scores: scores, state: state, stateColor: stateColor
        )
    }
}

/// The inside of a row, the same for commits, agents, engines and settings.
final class ListRowBody: NSView {
    private let titleLabel = textLabel("", size: 13, weight: .medium)
    private let detailLabel = textLabel("", size: 12, color: Theme.inkMuted)
    private let stateLabel = textLabel("", size: 12, weight: .semibold)
    private let scale = MiniScaleView()
    private var titleEnd: NSLayoutConstraint?
    private var titleEndAtScale: NSLayoutConstraint?

    static let titleWidthTaken: CGFloat = 16 + 92 + 14 + 16

    /// Titles take two lines when they need them; everything else is fixed.
    static func height(title: String, width: CGFloat) -> CGFloat {
        let needed = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]).width
        return needed + 4 > width - titleWidthTaken ? 71 : 54
    }

    init(titleLines: Int = 2) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        titleLabel.maximumNumberOfLines = titleLines
        titleLabel.lineBreakMode = titleLines == 1 ? .byTruncatingTail : .byWordWrapping
        titleLabel.cell?.wraps = titleLines > 1
        titleLabel.cell?.truncatesLastVisibleLine = true
        detailLabel.lineBreakMode = .byTruncatingTail
        stateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        stateLabel.setContentHuggingPriority(.required, for: .horizontal)
        for view in [titleLabel, detailLabel, stateLabel, scale] {
            addSubview(view)
        }
        let end = titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16)
        let endAtScale = titleLabel.trailingAnchor.constraint(equalTo: scale.leadingAnchor, constant: -14)
        titleEnd = end
        titleEndAtScale = endAtScale
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            endAtScale,
            scale.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            scale.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: stateLabel.leadingAnchor, constant: -10),
            stateLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stateLabel.firstBaselineAnchor.constraint(equalTo: detailLabel.firstBaselineAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show(_ content: ListRowContent) {
        titleLabel.stringValue = content.title
        titleLabel.textColor = content.quiet ? Theme.inkMuted : Theme.ink
        titleLabel.font = Theme.text(13, content.quiet ? .regular : .medium)
        titleLabel.toolTip = content.title
        detailLabel.attributedStringValue = content.detail
        stateLabel.stringValue = content.state
        stateLabel.textColor = content.stateColor
        stateLabel.font = Theme.text(12, content.stateColor == Theme.inkMuted ? .regular : .semibold)
        scale.isHidden = content.scores == nil
        scale.scores = content.scores ?? []
        scale.asBars = content.scoresAsBars
        titleEnd?.isActive = false
        titleEndAtScale?.isActive = false
        (content.scores == nil ? titleEnd : titleEndAtScale)?.isActive = true
    }
}

final class ReviewRowCell: NSTableCellView {
    private let body = ListRowBody()

    init() {
        super.init(frame: .zero)
        addSubview(body)
        body.pin(to: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show(_ content: ListRowContent) {
        body.show(content)
    }
}

/// A row in the short lists of agents, engines and settings.
final class PaneRow: PressableView {
    private let background = SurfaceView()
    private let body = ListRowBody(titleLines: 1)

    var isSelected = false {
        didSet {
            refresh()
            setAccessibilitySelected(isSelected)
        }
    }

    init(_ content: ListRowContent, onPress: @escaping () -> Void) {
        super.init(label: content.title, onPress: onPress)
        let line = hairline()
        for view in [background, body, line] {
            addSubview(view)
        }
        background.pin(to: self)
        body.pin(to: self)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 55),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        show(content)
    }

    func show(_ content: ListRowContent) {
        body.show(content)
        setAccessibilityValue([content.detail.string, content.state].filter { !$0.isEmpty }.joined(separator: ", "))
    }

    override func refresh() {
        background.fill = isSelected ? Theme.selection : (hovering ? Theme.hover : nil)
    }
}

// MARK: Findings

/// Text with `code` set apart, the way the agents write it.
@MainActor
func findingText(_ text: String, size: CGFloat = 13, color: NSColor = Theme.ink, singleLine: Bool = false) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = singleLine ? 0 : 3
    paragraph.lineBreakMode = singleLine ? .byTruncatingTail : .byWordWrapping
    let result = NSMutableAttributedString()
    let parts = text.components(separatedBy: "`")
    for (index, part) in parts.enumerated() where !part.isEmpty {
        // An odd backtick at the end is not the start of code.
        let isCode = index % 2 == 1 && index < parts.count - 1
        var attributes: [NSAttributedString.Key: Any] = [
            .font: isCode ? Theme.mono(size - 1.5) : Theme.text(size), .foregroundColor: color, .paragraphStyle: paragraph
        ]
        if isCode {
            attributes[.backgroundColor] = Theme.code
        }
        result.append(NSAttributedString(string: part, attributes: attributes))
    }
    return result
}

@MainActor
private func findingBody(_ finding: ReviewFindingLine) -> NSTextField {
    let label = textLabel("", size: 13, wraps: true)
    label.allowsEditingTextAttributes = true
    label.attributedStringValue = findingText(finding.description)
    return label
}

/// A file and line that opens where it is.
final class LocationButton: NSButton {
    private let onPress: () -> Void

    init(_ location: String, onPress: @escaping () -> Void) {
        self.onPress = onPress
        super.init(frame: .zero)
        isBordered = false
        attributedTitle = NSAttributedString(string: location, attributes: [
            .font: Theme.mono(12), .foregroundColor: Theme.accent
        ])
        alignment = .left
        lineBreakMode = .byTruncatingMiddle
        toolTip = "Open \(location)"
        target = self
        action = #selector(press)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func press() {
        onPress()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

/// A finding you can be taken to from its mark on the scale.
protocol FindingView: NSView {
    @MainActor func reveal()
}

/// A finding that needs a look, in full.
final class FindingRowView: SurfaceView, FindingView {
    init(_ finding: ReviewFindingLine, open: @escaping () -> Void) {
        super.init()
        let score = textLabel(finding.score.map(String.init) ?? "–", size: 20, weight: .semibold,
                              color: Theme.score(finding.score, note: Theme.inkMuted))
        score.font = .monospacedDigitSystemFont(ofSize: 20, weight: .semibold)
        let location = LocationButton(finding.location, onPress: open)
        let category = textLabel(finding.category, size: 12, color: Theme.inkMuted)
        category.setContentCompressionResistancePriority(.required, for: .horizontal)
        category.setContentHuggingPriority(.required, for: .horizontal)
        let body = findingBody(finding)
        for view in [score, location, category, body] {
            addSubview(view)
        }
        let readable = body.widthAnchor.constraint(lessThanOrEqualToConstant: 560)
        let fill = body.trailingAnchor.constraint(equalTo: trailingAnchor)
        fill.priority = .defaultHigh
        NSLayoutConstraint.activate([
            score.leadingAnchor.constraint(equalTo: leadingAnchor),
            score.topAnchor.constraint(equalTo: topAnchor, constant: 11),
            location.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 50),
            location.firstBaselineAnchor.constraint(equalTo: score.firstBaselineAnchor),
            location.trailingAnchor.constraint(lessThanOrEqualTo: category.leadingAnchor, constant: -10),
            category.trailingAnchor.constraint(equalTo: trailingAnchor),
            category.firstBaselineAnchor.constraint(equalTo: score.firstBaselineAnchor),
            body.leadingAnchor.constraint(equalTo: location.leadingAnchor),
            body.topAnchor.constraint(equalTo: score.bottomAnchor, constant: 4),
            body.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            body.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            readable, fill
        ])
    }

    func reveal() {
        flash()
    }
}

/// A smaller finding: one line until it is opened.
final class NoteRowView: SurfaceView, FindingView {
    private let header: NoteHeader
    private let details = NSStackView()

    init(_ finding: ReviewFindingLine, open: @escaping () -> Void) {
        header = NoteHeader(finding)
        super.init()
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 4
        details.translatesAutoresizingMaskIntoConstraints = false
        details.edgeInsets = NSEdgeInsets(top: 0, left: 50, bottom: 14, right: 0)
        let body = findingBody(finding)
        if !finding.location.isEmpty {
            details.addArrangedSubview(LocationButton(finding.location, onPress: open))
        }
        details.addArrangedSubview(body)
        details.isHidden = true
        body.widthAnchor.constraint(lessThanOrEqualToConstant: 560).isActive = true

        let stack = NSStackView(views: [header, details])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        stack.pin(to: self)
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        details.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        header.onPress = { [weak self] in
            self?.setOpen(self?.details.isHidden == true)
        }
    }

    private func setOpen(_ open: Bool) {
        details.isHidden = !open
        header.isOpen = open
    }

    func reveal() {
        setOpen(true)
        flash()
    }
}

private final class NoteHeader: PressableView {
    private let line: NSTextField
    private let location: String

    var isOpen = false {
        didSet {
            // The full text is right below once it is open.
            line.isHidden = isOpen
            setAccessibilityExpanded(isOpen)
        }
    }

    init(_ finding: ReviewFindingLine) {
        location = finding.location
        line = textLabel("", size: 13)
        super.init(label: "Score \(finding.score ?? 0), \(finding.description)") {}
        setAccessibilityRole(.disclosureTriangle)
        setAccessibilityExpanded(false)
        let score = textLabel(finding.score.map(String.init) ?? "–", size: 14, weight: .semibold,
                              color: Theme.score(finding.score, note: Theme.inkMuted))
        score.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        line.attributedStringValue = findingText(finding.description, singleLine: true)
        line.maximumNumberOfLines = 1
        line.cell?.usesSingleLineMode = true
        let category = textLabel(finding.category, size: 12, color: Theme.inkMuted)
        category.setContentCompressionResistancePriority(.required, for: .horizontal)
        category.setContentHuggingPriority(.required, for: .horizontal)
        for view in [score, line, category] {
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 36),
            score.leadingAnchor.constraint(equalTo: leadingAnchor),
            score.centerYAnchor.constraint(equalTo: centerYAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 50),
            line.firstBaselineAnchor.constraint(equalTo: score.firstBaselineAnchor),
            line.trailingAnchor.constraint(lessThanOrEqualTo: category.leadingAnchor, constant: -12),
            category.trailingAnchor.constraint(equalTo: trailingAnchor),
            category.firstBaselineAnchor.constraint(equalTo: score.firstBaselineAnchor)
        ])
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

extension SurfaceView {
    /// Shows which one was meant, then fades.
    func flash() {
        layoutSubtreeIfNeeded()
        _ = enclosingScrollView?.documentView?.scrollToVisible(
            convert(bounds.insetBy(dx: 0, dy: -20), to: enclosingScrollView?.documentView)
        )
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer else {
            return
        }
        let animation = CABasicAnimation(keyPath: "backgroundColor")
        effectiveAppearance.performAsCurrentDrawingAppearance {
            animation.fromValue = Theme.selection.cgColor
        }
        animation.duration = 1
        layer.add(animation, forKey: "flash")
    }
}

/// Opens a finding's file at its line in a code editor, or shows it in Finder. The path was written by a model, so
/// it has to lead to a plain file inside the worktree, and is never run or opened by whatever app claims it.
@MainActor
func openFindingLocation(_ location: String, in worktree: String) -> Bool {
    let parts = location.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    let path = parts.first ?? ""
    let line = parts.dropFirst().first.flatMap { Int($0.prefix { $0.isNumber }) } ?? 1
    let root = URL(fileURLWithPath: worktree).resolvingSymlinksInPath().path
    let file = URL(fileURLWithPath: root).appendingPathComponent(path).resolvingSymlinksInPath()
    var isDirectory: ObjCBool = false
    guard !path.isEmpty, file.path.hasPrefix(root + "/"),
          FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
        return false
    }
    let escaped = file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path
    for editor in ["vscode", "cursor", "zed"] {
        if let url = URL(string: "\(editor)://file\(escaped):\(line)"), NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            return NSWorkspace.shared.open(url)
        }
    }
    NSWorkspace.shared.activateFileViewerSelecting([file])
    return true
}
