import AppKit
import SwiftUI

/// What a control says about itself when the pointer rests on it.
///
/// The system tooltip is one line of grey text, late, in the system's
/// language. That is enough for "Back". It is not enough for the controls
/// whose meaning decides what a number on screen is — *on disk* against
/// *apparent* — or what a click will cost. Those get a name, a sentence, and
/// where it helps a small key: a swatch per term in the colour the screen
/// itself uses for it.
///
/// The last line is the one that matters for confidence. A control that
/// changes or discards something says so in the warning colour; a control that
/// only looks says that nothing is changed. Neither is decoration — the point
/// is that nobody has to press a button to find out whether it was safe.
struct Tip: Equatable {
    /// One term of a key: a swatch or a symbol, the term, and what it means.
    struct Row: Equatable {
        var color: Color?
        var symbol: String?
        var label: String
        var text: String

        init(color: Color? = nil, symbol: String? = nil, _ label: String, _ text: String) {
            self.color = color
            self.symbol = symbol
            self.label = label
            self.text = text
        }
    }

    /// What pressing it does to the user's things.
    enum Effect: Equatable {
        /// Changes nothing on disk and throws nothing away.
        case safe(String)
        /// Discards work, or leads toward the Trash. Says what, exactly.
        case caution(String)
    }

    var title: String = ""
    var text: String = ""
    var rows: [Row] = []
    var effect: Effect?

    var isEmpty: Bool { title.isEmpty && text.isEmpty && rows.isEmpty && effect == nil }

    /// Everything it says as one string, for VoiceOver and for the tests.
    var spoken: String {
        ([title, text] + rows.map { "\($0.label): \($0.text)" } + [effectText])
            .filter { !$0.isEmpty }.joined(separator: ". ")
    }

    private var effectText: String {
        switch effect {
        case .safe(let s), .caution(let s): s
        case nil: ""
        }
    }
}

extension View {
    /// A one-line tip. An empty string shows nothing, so a call site can pass
    /// a reason that only sometimes exists.
    func tip(_ text: String) -> some View {
        modifier(TipModifier(tip: Tip(text: text)))
    }

    /// A tip with a name, a sentence, an optional key and an optional line
    /// saying what the control does to the user's things.
    func tip(_ title: String, _ text: String, rows: [Tip.Row] = [],
             effect: Tip.Effect? = nil) -> some View {
        modifier(TipModifier(tip: Tip(title: title, text: text, rows: rows, effect: effect)))
    }
}

private struct TipModifier: ViewModifier {
    let tip: Tip

    func body(content: Content) -> some View {
        content
            .background(TipAnchor(tip: tip))
            .accessibilityHint(Text(tip.spoken))
    }
}

/// The card itself. A view of its own so the offscreen renderer can draw one.
struct TipCard: View {
    let tip: Tip
    @Environment(\.colorScheme) private var scheme

    static let width: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !tip.title.isEmpty {
                Text(tip.title).font(.system(size: 12, weight: .semibold))
            }
            if !tip.text.isEmpty {
                Text(tip.text).font(.system(size: 11))
                    .foregroundStyle(tip.title.isEmpty ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !tip.rows.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(tip.rows.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            mark(row).frame(width: 12)
                            (Text(row.label).fontWeight(.semibold)
                             + Text("  " + row.text).foregroundColor(.secondary))
                                .font(.system(size: 11))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.top, tip.text.isEmpty && tip.title.isEmpty ? 0 : 2)
            }
            if let effect = tip.effect { effectLine(effect) }
        }
        .padding(.horizontal, 11).padding(.vertical, 9)
        .frame(maxWidth: Self.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(Color(nsColor: .separatorColor)))
    }

    @ViewBuilder private func mark(_ row: Tip.Row) -> some View {
        if let symbol = row.symbol {
            Image(systemName: symbol).font(.system(size: 10))
                .foregroundStyle(row.color ?? .secondary)
        } else if let color = row.color {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 9, height: 9)
        } else {
            Circle().fill(.tertiary).frame(width: 4, height: 4)
        }
    }

    private func effectLine(_ effect: Tip.Effect) -> some View {
        let (symbol, tint, text): (String, Color, String) = switch effect {
        // Darker than the system green on a light card, where that one is
        // too pale to read as text.
        case .safe(let s): ("checkmark.shield",
                            scheme == .dark ? Color(red: 0.42, green: 0.80, blue: 0.50)
                                            : Color(red: 0.11, green: 0.48, blue: 0.24), s)
        case .caution(let s): ("exclamationmark.triangle.fill", Palette.warning(scheme), s)
        }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(tint)
            Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 3)
    }
}

// MARK: - Showing it

/// An invisible view behind the control, there to know where the control is on
/// screen and when the pointer is over it.
///
/// AppKit rather than `onHover` and a popover. A popover takes the first click
/// to dismiss itself, so a tip over a button would eat the press it was
/// explaining; and it becomes the key window's business, which a tooltip never
/// should. A tracking area reports the pointer whatever is drawn on top, and
/// the card goes in a panel that ignores the mouse entirely.
private struct TipAnchor: NSViewRepresentable {
    let tip: Tip

    func makeNSView(context: Context) -> TipAnchorView { TipAnchorView() }
    func updateNSView(_ view: TipAnchorView, context: Context) { view.tip = tip }
    static func dismantleNSView(_ view: TipAnchorView, coordinator: ()) { view.cancel() }
}

private final class TipAnchorView: NSView {
    var tip = Tip() {
        didSet { if tip != oldValue, TipPanel.shared.owner === self { cancel() } }
    }
    private var pending: DispatchWorkItem?

    /// Long enough that sweeping the pointer across a toolbar shows nothing,
    /// short enough that stopping to wonder gets an answer.
    private static let delay = 0.55

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeInActiveApp,
                                                 .inVisibleRect],
                                       owner: self))
    }

    /// Never in the way of a click: this view only watches.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func mouseEntered(with event: NSEvent) {
        guard !tip.isEmpty else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.show() }
        pending = work
        // A tip already on screen means the reader is reading tips: the next
        // one comes at once, as the system's do.
        let wait = TipPanel.shared.recentlyVisible ? 0.05 : Self.delay
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    override func mouseExited(with event: NSEvent) { cancel() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancel() }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
        TipPanel.shared.hide(owner: self)
    }

    private func show() {
        guard let window, !tip.isEmpty else { return }
        let onScreen = window.convertToScreen(convert(bounds, to: nil))
        TipPanel.shared.show(tip, near: onScreen, owner: self,
                             appearance: window.effectiveAppearance)
    }
}

/// The one floating panel every tip is shown in.
@MainActor
private final class TipPanel {
    static let shared = TipPanel()

    private(set) weak var owner: AnyObject?
    private var panel: NSPanel?
    private var monitor: Any?
    private var hiddenAt = Date.distantPast

    var recentlyVisible: Bool {
        panel?.isVisible == true || Date().timeIntervalSince(hiddenAt) < 0.4
    }

    func show(_ tip: Tip, near anchor: NSRect, owner: AnyObject, appearance: NSAppearance) {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        self.owner = owner
        panel.appearance = appearance

        let host = NSHostingView(rootView: TipCard(tip: tip))
        let size = host.fittingSize
        panel.contentView = host

        // Below the control and lined up with its left edge; above it when
        // there is no room below, and pulled in from the screen's edges.
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? anchor
        var origin = NSPoint(x: anchor.minX, y: anchor.minY - size.height - 6)
        if origin.y < bounds.minY { origin.y = anchor.maxY + 6 }
        origin.x = min(max(bounds.minX + 4, origin.x), bounds.maxX - size.width - 4)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFront(nil)

        // Anything the user does with the mouse or the keyboard means they
        // have stopped reading.
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]
            ) { [weak self] event in
                self?.hide(owner: nil)
                return event
            }
        }
    }

    /// Hides the tip if `owner` is the one showing it; nil hides whatever is up.
    func hide(owner: AnyObject?) {
        guard owner == nil || owner === self.owner else { return }
        if panel?.isVisible == true { hiddenAt = Date() }
        panel?.orderOut(nil)
        self.owner = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        return panel
    }
}
