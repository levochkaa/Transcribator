import AppKit

/// A menu row with a checkmark. Clicking it runs the action and keeps the menu open, unlike a plain `NSMenuItem`.
@MainActor
final class MenuToggleView: NSView {
    private let title: () -> String
    private let isOn: () -> Bool
    private let isEnabled: () -> Bool
    private let action: () -> Void
    private let label = NSTextField(labelWithString: "")
    private let check = NSImageView()
    private var enabled = true
    private var hovered = false
    private var pressed = false
    private var trackingArea: NSTrackingArea?

    /// Set by the menu delegate when keyboard navigation or the mouse highlights this row.
    var isHighlightedRow = false {
        didSet { if oldValue != isHighlightedRow { updateAppearance() } }
    }

    private var highlighted: Bool { enabled && (hovered || pressed || isHighlightedRow) }

    /// Height of a standard menu row, measured from a real menu so custom rows line up with native ones.
    static let rowHeight: CGFloat = {
        let menu = NSMenu()
        menu.addItem(withTitle: "A", action: nil, keyEquivalent: "")
        let one = menu.size.height
        menu.addItem(withTitle: "B", action: nil, keyEquivalent: "")
        return max(18, menu.size.height - one)
    }()

    /// Matches the checkmark macOS 26 draws for native items with `state == .on`.
    static let checkImage = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 16.8, weight: .bold))

    // Measured against a native checked item on macOS 26, in a menu that reserves the state column.
    private static let checkX: CGFloat = 13
    private static let textX: CGFloat = 29
    private static let trailing: CGFloat = 20

    init(
        title: @escaping () -> String,
        isOn: @escaping () -> Bool,
        isEnabled: @escaping () -> Bool,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.isOn = isOn
        self.isEnabled = isEnabled
        self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: 200, height: Self.rowHeight))
        autoresizingMask = [.width]
        label.font = .menuFont(ofSize: 0)
        label.lineBreakMode = .byTruncatingTail
        check.image = Self.checkImage
        addSubview(check)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func refresh() {
        label.stringValue = title()
        enabled = isEnabled()
        let on = isOn()
        check.isHidden = !on
        setAccessibilityLabel(label.stringValue)
        setAccessibilityValue(on)
        setAccessibilityEnabled(enabled)
        updateAppearance()
        let width = Self.textX + label.intrinsicContentSize.width + Self.trailing
        if frame.width < width { setFrameSize(NSSize(width: width, height: frame.height)) }
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let checkSize = check.intrinsicContentSize
        check.frame = NSRect(x: Self.checkX, y: (bounds.height - checkSize.height) / 2, width: checkSize.width, height: checkSize.height)
        let labelHeight = label.intrinsicContentSize.height
        label.frame = NSRect(x: Self.textX, y: (bounds.height - labelHeight) / 2, width: bounds.width - Self.textX - Self.trailing / 2, height: labelHeight)
    }

    private func updateAppearance() {
        let color: NSColor = !enabled ? .disabledControlTextColor : highlighted ? .selectedMenuItemTextColor : .labelColor
        label.textColor = color
        check.contentTintColor = color
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard highlighted else { return }
        let base = NSColor.selectedContentBackgroundColor
        (pressed ? base.shadow(withLevel: 0.25) ?? base : base).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 5, yRadius: 5).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        pressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard enabled else { return }
        pressed = true
        updateAppearance()
    }

    override func mouseDragged(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        guard enabled, pressed != inside else { return }
        pressed = inside
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        updateAppearance()
        guard enabled, inside else { return }
        action()
    }

    override func accessibilityPerformPress() -> Bool {
        guard enabled else { return false }
        action()
        return true
    }
}
