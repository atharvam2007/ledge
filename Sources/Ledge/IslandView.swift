import AppKit
import LedgeCore

/// The island: draws the morphing black shape, tracks hover, and shows either
/// the collapsed ears or the expanded panel.
///
/// Geometry is described as extents measured from the notch's center. The
/// collapsed ears are always symmetric: both are as wide as the tighter side of
/// the menu bar allows (see MenuBarInspector), or they are not shown at all.
///
/// Resource rules (see spec): nothing runs while idle. Work happens only on
/// hover, state changes and provider updates. Morphs and the music bars are
/// Core Animation running in the render server. A 1 Hz tick runs only while
/// expanded with music playing or a focus timer running.
final class IslandView: NSView {
    enum State { case hidden, collapsed, expanded }

    struct Extents: Equatable {
        var left: CGFloat
        var right: CGFloat
        var height: CGFloat
    }

    /// What the collapsed ears show.
    enum EarKind: Equatable {
        case media, nextUp, focus, alert
        /// Album art on the left, a countdown (next up or focus) on the right.
        case mediaPlus(Countdown)
    }
    enum Countdown: Equatable { case nextUp, focus }

    private enum Section { case nextUp, focus, devices, media }

    struct Alert {
        var symbol: String
        var text: String
        var tint: NSColor
        /// 0...1: show a bar instead of text (volume, brightness).
        var level: Float?
        /// Clicking the ears while the alert shows runs this (e.g. open Terminal).
        var action: (() -> Void)?
    }

    // MARK: Inputs

    var geometry: NotchGeometry {
        didSet { settle() }
    }

    /// Kind of the coordinator's top glanceable activity.
    var topKind: Activity.Kind? {
        didSet { if topKind != oldValue { applyEarText(); reflow() } }
    }

    /// Kinds of all glanceable activities (music + a countdown can share the ears).
    var glanceableKinds: Set<Activity.Kind> = [] {
        didSet { if glanceableKinds != oldValue { applyEarText(); reflow() } }
    }

    /// Free menu bar space beside the notch (from MenuBarInspector).
    var sideSpace: SideSpace = .unlimited {
        didSet { if sideSpace != oldValue { reflow() } }
    }

    /// True while a full-screen app is in front: no collapsed ears.
    var suppressCollapsed = false {
        didSet { if suppressCollapsed != oldValue { reflow() } }
    }

    var nowPlaying: NowPlaying? {
        didSet { applyNowPlaying(old: oldValue); reflow() }
    }

    var nextUp: NextUpEvent? {
        didSet { applyNextUp(); reflow() }
    }

    var focus: FocusState? {
        didSet { applyFocus(); reflow() }
    }

    /// Next timed event however far ahead (the expanded panel's "next" row).
    var upcoming: NextUpEvent? {
        didSet { if upcoming != oldValue { applyNextUp(); reflow() } }
    }

    /// Mac battery (strip indicator) and connected Bluetooth devices (Now tab row).
    var power: PowerState? {
        didSet { if power != oldValue { applyPower() } }
    }
    var devices: [ConnectedDevice] = [] {
        didSet { if devices != oldValue { applyDevices(); reflow() } }
    }
    /// Called when the expanded panel opens (refresh device battery levels).
    var onExpand: (() -> Void)?

    /// Events for a local day (from CalendarProvider).
    var eventsForDay: (Date) -> [NextUpEvent] = { _ in [] }

    /// Calendar data changed: refresh the day list if it is showing.
    func calendarDataChanged() {
        guard panelMode == .calendar else { return }
        refreshAgenda()
        reflow()
    }

    enum PanelMode: CaseIterable { case now, calendar, notes, tray, clipboard, mirror }
    private(set) var panelMode: PanelMode = .now
    private var dayOffset = 0
    private static let maxDayOffset = 6
    private var agendaEvents: [NextUpEvent] = []

    func setPanelMode(_ mode: PanelMode) {
        guard mode != panelMode else { return }
        panelMode = mode
        dayOffset = 0
        if mode == .calendar { refreshAgenda() }
        if mode == .notes { notesView.willShow() } else { notesView.didHide() }
        if mode == .tray { TrayStore.shared.prune() }
        if mode == .clipboard { clipboardView.refreshTimes() }
        updateTabs()
        reflow()
        if mode == .notes { notesView.focus() }
    }

    /// Files dropped on the island, and tray actions.
    var onTrayAdd: (([URL]) -> Void)?
    func showTray(_ items: [URL]) { trayView.show(items); if panelMode == .tray { reflow() } }

    var onMediaCommand: ((MediaCommand) -> Void)?
    var onFocusCommand: ((FocusCommand) -> Void)?
    var onOpenNextUp: ((NextUpEvent) -> Void)?
    var onJoin: ((URL) -> Void)?
    var isLoginItemEnabled: () -> Bool = { false }
    var onToggleLoginItem: (() -> Void)?
    var onOpenSettings: (() -> Void)?

    private(set) var state: State = .hidden
    var isShowingEars: Bool { state == .collapsed }
    /// Has something for the ears (whether or not there's room for them right now).
    var wantsEars: Bool { earKind != nil }
    private var alert: Alert?
    private var alertWork: DispatchWorkItem?

    // MARK: Metrics

    private var notch: CGSize { geometry.notchSize }
    private var earArt: CGFloat { (notch.height * 0.72).rounded() }
    private var earPad: CGFloat { ((notch.height - earArt) / 2).rounded() }
    private var minEarInner: CGFloat { (notch.height * 0.8).rounded() }
    private let maxEarInner: CGFloat = 130
    private let menuGap: CGFloat = 10
    private let collapsedRadii = NotchShape.Radii(top: 6, bottom: 10)
    private let expandedRadii = NotchShape.Radii(top: 10, bottom: 24)
    private var expandedWidth: CGFloat { max(520, notch.width + 340) }
    private let artSize: CGFloat = 64
    private let rowHeight: CGFloat = 40
    private let sectionGap: CGFloat = 12
    private let bottomPad: CGFloat = 18
    private let stripGap: CGFloat = 10
    private var sideInset: CGFloat { expandedRadii.top + 16 }

    private let earFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private let earDigitsFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)

    private let hoverDelay: TimeInterval = 0.08
    private let leaveDelay: TimeInterval = 0.3

    // MARK: Views

    private let shapeView = ShapeView()

    // Collapsed ears
    private let earArtView = NSImageView()
    private let bars = VisualizerView()
    private let earIcon = NSImageView()
    private let earDot = NSView()
    private let earLeftText = NSTextField(labelWithString: "")
    private let earRightText = NSTextField(labelWithString: "")
    private let earRightIcon = NSImageView()
    private let earRightDot = NSView()
    private let levelTrack = NSView()
    private let levelFill = CALayer()
    private var earViews: [NSView] { [earArtView, bars, earIcon, earDot, earLeftText, earRightText, earRightIcon, earRightDot, levelTrack] }

    // Expanded
    private let expandedContent = NSView()
    private let sourceIcon = NSImageView()
    private let sourceLabel = NSTextField(labelWithString: "")
    private let timerButton = NSButton()
    private let gearButton = NSButton()
    private var tabButtons: [PanelMode: NSButton] = [:]
    private let agendaView = AgendaView()
    private let notesView = NotesView()
    private let trayView = TrayView()
    private let mirrorView = MirrorView()
    let clipboardView = ClipboardView()
    private let micIcon = NSImageView()
    private let camIcon = NSImageView()

    /// Mic / camera in use (strip icons in the open island).
    var privacy = PrivacyMonitor.State() {
        didSet { if privacy != oldValue { needsLayout = true; layoutExpanded() } }
    }
    /// Clipboard history off: no Clipboard tab.
    var clipboardEnabled = true {
        didSet {
            guard clipboardEnabled != oldValue else { return }
            tabButtons[.clipboard]?.isHidden = !clipboardEnabled
            if !clipboardEnabled && panelMode == .clipboard { setPanelMode(.now) }
            needsLayout = true
            layoutExpanded()
        }
    }
    var isMirrorActive: Bool { state == .expanded && panelMode == .mirror }
    private let batteryIcon = NSImageView()
    private let batteryLabel = NSTextField(labelWithString: "")
    private let devicesRow = NSView()

    private let nextUpRow = NSView()
    private let nextUpBar = NSView()
    private let nextUpTitle = NSTextField(labelWithString: "")
    private let nextUpDetail = NSTextField(labelWithString: "")
    private let joinButton = NSButton()

    private let focusRow = NSView()
    private let focusIcon = NSImageView()
    private let focusTitle = NSTextField(labelWithString: "Focus")
    private let focusTime = NSTextField(labelWithString: "")
    private let focusPauseButton = NSButton()
    private let focusStopButton = NSButton()

    private let musicRow = NSView()
    private let artView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let artistLabel = NSTextField(labelWithString: "")
    private let progressView = NSView()
    private let progressTrack = CALayer()
    private let progressFill = CALayer()
    private let prevButton = NSButton()
    private let playButton = NSButton()
    private let nextButton = NSButton()

    // MARK: State

    private var frameExtents = Extents(left: 0, right: 0, height: 0)
    private var appliedExtents: Extents?
    private var generation = 0
    private var hoverWork: DispatchWorkItem?
    private var leaveWork: DispatchWorkItem?
    private var tracking: NSTrackingArea?
    private var tickTimer: Timer?
    private var menuOpen = false
    private var artImage: NSImage?
    private var accent = NSColor.white
    private var sourceCache: (pid: Int32, name: String, icon: NSImage?)?

    init(geometry: NotchGeometry) {
        self.geometry = geometry
        super.init(frame: .zero)
        wantsLayer = true
        setUpSubviews()
        applyNowPlaying(old: nil)
        applyNextUp()
        applyFocus()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Ears

    private var earKind: EarKind? {
        if alert != nil { return .alert }
        let musicOn = glanceableKinds.contains(.nowPlaying) && nowPlaying != nil
        if musicOn {
            if glanceableKinds.contains(.nextUp) && nextUp != nil { return .mediaPlus(.nextUp) }
            if glanceableKinds.contains(.timer) && focus != nil { return .mediaPlus(.focus) }
        }
        switch topKind {
        case .nowPlaying where nowPlaying != nil: return .media
        case .nextUp where nextUp != nil: return .nextUp
        case .timer where focus != nil: return .focus
        default: return nil
        }
    }

    private func textWidth(_ s: String, _ font: NSFont) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: font]).width)
    }

    /// Width each ear would like (excluding the flare).
    private func desiredEarInner(_ kind: EarKind) -> CGFloat {
        let base = notch.height
        switch kind {
        case .media:
            return base
        case .nextUp:
            let left = earPad + 7 + 5 + textWidth(earLeftText.stringValue, earFont) + 4 + 6
            let right = earPad + textWidth(earRightText.stringValue, earDigitsFont) + 4 + 6
            return max(base, left, right)
        case .alert where alert?.level != nil:
            return max(base, 100)
        case .focus, .alert:
            let right = earPad + textWidth(earRightText.stringValue, earDigitsFont) + 4 + 6
            return max(base, right)
        case .mediaPlus:
            return max(base, rightTokenWidth)
        }
    }

    /// Right ear "icon + text" token (e.g. orange timer + "24m"), outer pad included.
    private var rightTokenWidth: CGFloat {
        earPad + textWidth(earRightText.stringValue, earDigitsFont) + 4 + 4 + 11 + 6
    }

    /// Symmetric ear width, or nil when the tighter side cannot fit an ear.
    private var earInner: CGFloat? {
        guard let kind = earKind, !suppressCollapsed else { return nil }
        let available = min(sideSpace.left, sideSpace.right) - menuGap - collapsedRadii.top
        let want = min(desiredEarInner(kind), kind == .alert ? 180 : maxEarInner)
        // Text on the right (countdowns, alerts) must fit whole.
        var needed = minEarInner
        switch kind {
        case .media: break
        case .mediaPlus: needed = max(needed, rightTokenWidth)
        default: needed = max(needed, earPad + textWidth(earRightText.stringValue, earDigitsFont) + 4 + 6)
        }
        guard available >= needed else { return nil }
        return min(want, available).rounded(.down)
    }

    /// Collapsed ear widths. Symmetric when both sides have room; otherwise
    /// everything moves into the ear that does (e.g. Chrome's long menu bar
    /// reaches the notch on the left), so the music never disappears.
    private struct EarLayout { var left: CGFloat; var right: CGFloat; var oneSided: Bool; var compact = false }

    private var earLayout: EarLayout? {
        if let w = earInner { return EarLayout(left: w, right: w, oneSided: false) }
        guard let kind = earKind, !suppressCollapsed else { return nil }
        // Not enough room for both ears: put everything in one ear, on whichever
        // side has room (the roomier side first).
        let pad = menuGap + collapsedRadii.top
        let slot = leftSlotWidth(kind)
        let want = slot + min(rightPartWidth(kind), kind == .alert ? 180 : maxEarInner)
        let needed = slot + max(rightPartWidth(kind, minimum: true), notch.height * 0.8)
        let sides: [(onLeft: Bool, available: CGFloat)] = [
            (false, sideSpace.right - pad), (true, sideSpace.left - pad),
        ].sorted { $0.available > $1.available }
        for side in sides where side.available >= needed {
            let w = min(want, side.available).rounded(.down)
            return EarLayout(left: side.onLeft ? w : 0, right: side.onLeft ? 0 : w, oneSided: true)
        }
        // Last resort for music: album art alone (no bars) when that is all that fits.
        if kind == .media, let side = sides.first, side.available >= slot {
            return EarLayout(left: side.onLeft ? slot : 0, right: side.onLeft ? 0 : slot, oneSided: true, compact: true)
        }
        return nil
    }

    /// Width of the "left ear" content when it sits inside the right ear.
    private func leftSlotWidth(_ kind: EarKind) -> CGFloat {
        switch kind {
        case .media, .mediaPlus: return earArt + 2 * earPad
        case .nextUp: return earPad + 7 + 5 + min(textWidth(earLeftText.stringValue, earFont) + 4, 110) + 6
        case .focus, .alert: return earPad + 16 + 2
        }
    }

    private func rightPartWidth(_ kind: EarKind, minimum: Bool = false) -> CGFloat {
        switch kind {
        case .media: return earArt + earPad
        case .mediaPlus: return rightTokenWidth
        case .alert where alert?.level != nil: return minimum ? 60 : 90
        default: return earPad + textWidth(earRightText.stringValue, earDigitsFont) + 4 + 6
        }
    }

    private var restingState: State {
        earLayout != nil ? .collapsed : .hidden
    }

    // MARK: Geometry

    /// The event the "next" row shows: the imminent one (lead window), else the
    /// next one however far ahead.
    private var shownNext: NextUpEvent? { nextUp ?? upcoming }

    private var sections: [Section] {
        var s: [Section] = []
        if shownNext != nil { s.append(.nextUp) }
        if focus != nil { s.append(.focus) }
        if !devices.isEmpty { s.append(.devices) }
        s.append(.media)
        return s
    }

    private func height(of section: Section) -> CGFloat {
        switch section {
        case .media: return artSize
        case .devices: return 24
        default: return rowHeight
        }
    }

    private var expandedHeight: CGFloat {
        switch panelMode {
        case .calendar:
            return notch.height + stripGap + AgendaView.preferredHeight(events: agendaEvents, width: expandedWidth - 2 * sideInset) + bottomPad
        case .notes: return notch.height + stripGap + NotesView.preferredHeight + bottomPad
        case .tray: return notch.height + stripGap + TrayView.preferredHeight + bottomPad
        case .mirror: return notch.height + stripGap + MirrorView.preferredHeight + bottomPad
        case .clipboard: return notch.height + stripGap + ClipboardView.preferredHeight + bottomPad
        case .now: break
        }
        let s = sections
        let body = s.map(height(of:)).reduce(0, +) + CGFloat(max(s.count - 1, 0)) * sectionGap
        return notch.height + stripGap + body + bottomPad
    }

    private func extents(for s: State) -> Extents {
        let half = notch.width / 2
        switch s {
        case .hidden:
            // With a hardware notch the shape sits exactly behind it (no pixels
            // there, so nothing is visible). Without one it collapses to nothing.
            return Extents(left: half, right: half, height: geometry.hasHardwareNotch ? notch.height : 0)
        case .collapsed:
            let l = earLayout ?? EarLayout(left: 0, right: 0, oneSided: false)
            return Extents(left: half + l.left + collapsedRadii.top, right: half + l.right + collapsedRadii.top,
                           height: notch.height)
        case .expanded:
            return Extents(left: expandedWidth / 2, right: expandedWidth / 2, height: expandedHeight)
        }
    }

    /// Window extents for a state: never smaller than the notch, which is the hover zone.
    private func windowExtents(for s: State) -> Extents {
        let e = extents(for: s)
        let half = notch.width / 2
        return Extents(left: max(e.left, half), right: max(e.right, half), height: max(e.height, notch.height))
    }

    private func radii(for s: State) -> NotchShape.Radii {
        switch s {
        case .hidden: return .init(top: 4, bottom: 8)
        case .collapsed: return collapsedRadii
        case .expanded: return expandedRadii
        }
    }

    /// The shape's rectangle for a state, in the current window's coordinates.
    private func shapeRect(for s: State) -> CGRect {
        let e = extents(for: s)
        let f = frameExtents
        return CGRect(x: f.left - e.left, y: f.height - e.height, width: e.left + e.right, height: e.height)
    }

    private var notchRect: CGRect {
        CGRect(x: frameExtents.left - notch.width / 2, y: frameExtents.height - notch.height,
               width: notch.width, height: notch.height)
    }

    private func path(for s: State) -> CGPath {
        NotchShape.path(in: shapeRect(for: s), radii: radii(for: s))
    }

    private func setWindowExtents(_ e: Extents) {
        guard let window else { return }
        let c = geometry.topCenter
        let l = e.left.rounded(.up), r = e.right.rounded(.up)
        // Without a notch the hidden island has no height; keep a thin invisible
        // strip at the top edge so pushing the pointer up there still opens it.
        let h = max(e.height.rounded(.up), geometry.hasHardwareNotch ? 0 : 3)
        window.setFrame(CGRect(x: c.x - l, y: c.y - h, width: l + r, height: h), display: false)
        frameExtents = Extents(left: l, right: r, height: h)
        shapeView.frame = bounds
        layoutContent()
        resetTracking()
    }

    // MARK: Transitions

    /// Snap to the current state with no animation (startup, screen changes, end of a morph).
    func settle() {
        setWindowExtents(windowExtents(for: state))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeView.shapeLayer.removeAnimation(forKey: "morph")
        shapeView.shapeLayer.path = path(for: state)
        expandedContent.layer?.mask = nil
        CATransaction.commit()
        appliedExtents = extents(for: state)
        updateContent(animated: false)
    }

    /// Re-evaluate after any input change: morph if the shape must change,
    /// otherwise just refresh the content in place.
    private func reflow() {
        guard window != nil else { return }
        let target: State = state == .expanded ? .expanded : restingState
        if target != state || extents(for: target) != appliedExtents {
            transition(to: target, force: true)
        } else {
            layoutContent()
            updateContent(animated: true)
        }
    }

    func transition(to target: State, force: Bool = false) {
        guard force || target != state else { return }
        if target != .expanded, panelMode != .now {
            notesView.didHide()
            panelMode = .now
            dayOffset = 0
            updateTabs()
        }
        state = target
        generation += 1
        let gen = generation

        let layer = shapeView.shapeLayer
        let old = frameExtents
        let currentPath = layer.presentation()?.path ?? layer.path

        // Grow the window to cover both shapes (plus room for spring overshoot
        // when expanding), keeping the notch fixed, and shift the in-flight path.
        let t = windowExtents(for: target)
        let pad: CGFloat = target == .expanded ? 14 : 0
        setWindowExtents(Extents(
            left: max(old.left, t.left + pad),
            right: max(old.right, t.right + pad),
            height: max(old.height, t.height + pad)
        ))
        var shift = CGAffineTransform(translationX: frameExtents.left - old.left,
                                      y: frameExtents.height - old.height)
        let fromPath = currentPath?.copy(using: &shift)
        let toPath = path(for: target)
        appliedExtents = extents(for: target)
        let anim = Self.spring(expanding: target == .expanded)
        anim.fromValue = fromPath
        anim.toValue = toPath

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else { return }
                self.settle()
            }
        }
        layer.removeAnimation(forKey: "morph")
        layer.path = toPath
        layer.add(anim, forKey: "morph")
        clipContent(to: anim, from: fromPath, to: toPath, expanding: target == .expanded)
        CATransaction.commit()

        updateContent(animated: true)
    }

    /// While the shape opens, the panel's content is masked by the same animating
    /// path, so icons never show outside the black.
    private func clipContent(to anim: CAAnimation, from: CGPath?, to: CGPath, expanding: Bool) {
        guard let contentLayer = expandedContent.layer else { return }
        guard expanding else { contentLayer.mask = nil; return }
        let origin = shapeRect(for: .expanded).origin
        var t = CGAffineTransform(translationX: -origin.x, y: -origin.y)
        let mask = CAShapeLayer()
        mask.frame = CGRect(origin: .zero, size: CGSize(width: 4000, height: 4000))
        mask.path = to.copy(using: &t)
        if let a = anim.copy() as? CABasicAnimation {
            a.fromValue = from?.copy(using: &t)
            a.toValue = mask.path
            mask.add(a, forKey: "morph")
        }
        contentLayer.mask = mask
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + max(anim.duration, 0.3)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else { return }
                self.expandedContent.layer?.mask = nil
            }
        }
    }

    /// SwiftUI-style spring: perceptual duration plus bounce.
    private static func spring(expanding: Bool) -> CASpringAnimation {
        let duration: Double = expanding ? 0.42 : 0.32
        let bounce: Double = expanding ? 0.14 : 0
        let a = CASpringAnimation(keyPath: "path")
        a.mass = 1
        a.stiffness = pow(2 * .pi / duration, 2)
        a.damping = 4 * .pi * (1 - bounce) / duration
        a.duration = a.settlingDuration
        return a
    }

    /// Briefly show a message in the ears (e.g. "Focus done").
    func flash(symbol: String, text: String, tint: NSColor = .white, seconds: TimeInterval = 4,
               level: Float? = nil, action: (() -> Void)? = nil) {
        alertWork?.cancel()
        let sameShape = (alert?.level != nil) == (level != nil) && alert != nil
        alert = Alert(symbol: symbol, text: text, tint: tint, level: level, action: action)
        if sameShape && level != nil && state == .collapsed {
            // Repeated volume presses: just move the bar, no re-layout.
            applyEarText()
            layoutEars()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.alert = nil
                    self?.applyEarText()
                    self?.reflow()
                }
            }
            alertWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
            return
        }
        applyEarText()
        reflow()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.alert = nil
                self?.applyEarText()
                self?.reflow()
            }
        }
        alertWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // MARK: Hover

    /// Hover only counts over the visible shape (or the notch when hidden), never
    /// over the transparent room the window keeps during a morph. Otherwise a
    /// pointer resting near the notch could re-expand the island on its own.
    private var hoverRect: CGRect {
        let target = state == .hidden ? notchRect : shapeRect(for: state)
        return target.union(notchRect)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        resetTracking()
    }

    private func resetTracking() {
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: hoverRect,
                               options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
        // A rebuilt tracking area sends no "entered" if the pointer is already inside.
        if state != .expanded, pointerInHoverRect { beginHover() }
    }

    override func mouseMoved(with event: NSEvent) {
        if state != .expanded { beginHover() }
    }

    private var pointerInHoverRect: Bool {
        guard let window else { return false }
        let p = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        // Include the screen's top pixel row (CGRect.contains excludes maxY).
        return hoverRect.insetBy(dx: -1, dy: -2).contains(p)
    }

    override func mouseDown(with event: NSEvent) {
        guard state == .collapsed, let action = alert?.action else { return super.mouseDown(with: event) }
        hoverWork?.cancel()
        hoverWork = nil
        alertWork?.cancel()
        alert = nil
        applyEarText()
        reflow()
        action()
    }

    override func mouseEntered(with event: NSEvent) { beginHover() }

    private func beginHover() {
        leaveWork?.cancel()
        leaveWork = nil
        guard state != .expanded, hoverWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hoverWork = nil
                guard self.pointerInHoverRect else { return }
                self.transition(to: .expanded)
            }
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + hoverDelay, execute: work)
    }

    override func mouseExited(with event: NSEvent) {
        hoverWork?.cancel()
        hoverWork = nil
        scheduleCollapse()
    }

    private func scheduleCollapse() {
        guard state == .expanded, !menuOpen else { return }
        leaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.menuOpen, !self.holdsOpen else { return }
                self.leaveWork = nil
                guard !self.pointerInHoverRect else { return }
                self.transition(to: self.restingState)
            }
        }
        leaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + leaveDelay, execute: work)
    }

    /// Collapse from outside (debug hook).
    func rest() {
        hoverWork?.cancel()
        hoverWork = nil
        transition(to: restingState)
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        shapeView.frame = bounds
        layoutContent()
    }

    private func labelHeight(_ font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    private func layoutContent() {
        layoutEars()
        layoutExpanded()
    }

    private func layoutEars() {
        let n = notchRect
        let layout = earLayout ?? EarLayout(left: minEarInner, right: minEarInner, oneSided: false)
        // Ear areas run from the notch edge outward to where the flare starts.
        // One-sided: the left ear's content takes the inner part of the right ear.
        let left: CGRect, right: CGRect
        if layout.oneSided, let kind = earKind {
            // Same order as two ears (art/icon first, then the rest), packed into one.
            let slot = leftSlotWidth(kind)
            let total = max(layout.left, layout.right)
            let start = layout.left > 0 ? n.minX - total : n.maxX
            left = CGRect(x: start, y: n.minY, width: slot, height: n.height)
            right = CGRect(x: start + slot, y: n.minY, width: max(total - slot, 0), height: n.height)
        } else {
            left = CGRect(x: n.minX - layout.left, y: n.minY, width: layout.left, height: n.height)
            right = CGRect(x: n.maxX, y: n.minY, width: layout.right, height: n.height)
        }
        let midY = n.midY
        let pad = earPad
        let art = earArt

        // Mirror-symmetric: content hugs the outer edge of each ear by the same pad.
        earArtView.frame = CGRect(x: left.minX + pad, y: (midY - art / 2).rounded(), width: art, height: art)
        let barsH = (art * 0.62).rounded()
        bars.frame = CGRect(x: right.maxX - pad - art, y: (midY - barsH / 2).rounded(), width: art, height: barsH)

        let icon: CGFloat = 16
        earIcon.frame = CGRect(x: left.minX + pad, y: (midY - icon / 2).rounded(), width: icon, height: icon)
        let dot: CGFloat = 7
        earDot.frame = CGRect(x: left.minX + pad, y: (midY - dot / 2).rounded(), width: dot, height: dot)

        let th = labelHeight(earFont)
        let textY = (midY - th / 2).rounded()
        let leftTextX = earDot.frame.maxX + 5
        earLeftText.frame = CGRect(x: leftTextX, y: textY, width: max(left.maxX - 6 - leftTextX, 0), height: th)
        let rightTextX = right.minX + 6
        earRightText.frame = CGRect(x: rightTextX, y: textY, width: max(right.maxX - pad - rightTextX, 0), height: th)
        // Token marker sits just left of the right-aligned text.
        let textStart = right.maxX - pad - (textWidth(earRightText.stringValue, earDigitsFont) + 4)
        let mark: CGFloat = 11
        earRightIcon.frame = CGRect(x: textStart - 2 - mark, y: (midY - mark / 2).rounded(), width: mark, height: mark)
        let trackH: CGFloat = 6
        levelTrack.frame = CGRect(x: right.minX + 8, y: (midY - trackH / 2).rounded(),
                                  width: max(right.maxX - pad - 2 - (right.minX + 8), 0), height: trackH)
        CATransaction.begin()
        CATransaction.setDisableActions(alert?.level == nil)
        levelFill.frame = CGRect(x: 0, y: 0, width: levelTrack.bounds.width * CGFloat(alert?.level ?? 0), height: trackH)
        CATransaction.commit()
        let rdot: CGFloat = 7
        earRightDot.frame = CGRect(x: textStart - 4 - rdot, y: (midY - rdot / 2).rounded(), width: rdot, height: rdot)
    }

    private func layoutExpanded() {
        let r = shapeRect(for: .expanded)
        expandedContent.frame = r
        let w = r.width, h = r.height
        let inset = sideInset
        let stripMidY = h - notch.height / 2
        let notchMinX = w / 2 - notch.width / 2

        // Strip beside the notch: source app on the left, timer + menu on the right.
        let btn: CGFloat = 20
        gearButton.frame = CGRect(x: w - inset - btn, y: stripMidY - btn / 2, width: btn, height: btn)
        timerButton.frame = CGRect(x: gearButton.frame.minX - 10 - btn, y: stripMidY - btn / 2, width: btn, height: btn)
        let blW = textWidth(batteryLabel.stringValue, batteryLabel.font ?? earFont) + 4
        let blH = labelHeight(batteryLabel.font ?? earFont)
        batteryLabel.frame = CGRect(x: timerButton.frame.minX - 12 - blW, y: (stripMidY - blH / 2).rounded(), width: blW, height: blH)
        batteryIcon.frame = CGRect(x: batteryLabel.frame.minX - 2 - 22, y: (stripMidY - 7).rounded(), width: 22, height: 14)
        var px = batteryIcon.isHidden ? timerButton.frame.minX - 12 : batteryIcon.frame.minX - 10
        for (icon, on) in [(camIcon, privacy.cameraOn), (micIcon, privacy.micOn)] {
            icon.isHidden = !on
            guard on else { continue }
            icon.frame = CGRect(x: px - 16, y: (stripMidY - 8).rounded(), width: 16, height: 16)
            px -= 22
        }
        micIcon.toolTip = privacy.micApps.isEmpty ? "Microphone in use" : "Microphone: " + privacy.micApps.joined(separator: ", ")
        // Tabs on the left of the notch.
        let tabH: CGFloat = 22, tabW: CGFloat = 24
        var tx = inset - 10
        for mode in PanelMode.allCases where mode != .clipboard || clipboardEnabled {
            tabButtons[mode]?.frame = CGRect(x: tx, y: (stripMidY - tabH / 2).rounded(), width: tabW, height: tabH)
            tx += tabW + 2
        }
        _ = notchMinX
        sourceIcon.isHidden = true
        sourceLabel.isHidden = true

        let pages: [PanelMode: NSView] = [.calendar: agendaView, .notes: notesView, .tray: trayView,
                                          .clipboard: clipboardView, .mirror: mirrorView]
        for (mode, page) in pages { page.isHidden = mode != panelMode }
        if let page = pages[panelMode] {
            for row in [nextUpRow, focusRow, musicRow, devicesRow] { row.isHidden = true }
            let top = h - notch.height - stripGap
            page.frame = CGRect(x: inset, y: bottomPad, width: w - 2 * inset, height: top - bottomPad)
            return
        }

        // Sections stacked from the top.
        var y = h - notch.height - stripGap
        let rowWidth = w - 2 * inset
        devicesRow.isHidden = true
        for s in [Section.nextUp, .focus, .devices, .media] {
            let row: NSView
            switch s {
            case .nextUp: row = nextUpRow
            case .focus: row = focusRow
            case .devices: row = devicesRow
            case .media: row = musicRow
            }
            guard sections.contains(s) else { row.isHidden = true; continue }
            row.isHidden = false
            let rh = height(of: s)
            row.frame = CGRect(x: inset, y: y - rh, width: rowWidth, height: rh)
            y -= rh + sectionGap
        }
        layoutNextUpRow()
        layoutFocusRow()
        layoutDevicesRow()
        layoutMusicRow()
    }

    private func layoutNextUpRow() {
        let b = nextUpRow.bounds
        nextUpBar.frame = CGRect(x: 0, y: 4, width: 4, height: b.height - 8)
        let joinW: CGFloat = 56
        joinButton.frame = CGRect(x: b.width - joinW, y: (b.midY - 13).rounded(), width: joinW, height: 26)
        let textX: CGFloat = 16
        let textW = (joinButton.isHidden ? b.width : joinButton.frame.minX - 12) - textX
        nextUpTitle.frame = CGRect(x: textX, y: b.midY, width: textW, height: 18)
        nextUpDetail.frame = CGRect(x: textX, y: b.midY - 17, width: textW, height: 16)
    }

    private func layoutFocusRow() {
        let b = focusRow.bounds
        focusIcon.frame = CGRect(x: 0, y: (b.midY - 10).rounded(), width: 20, height: 20)
        let small: CGFloat = 26
        focusStopButton.frame = CGRect(x: b.width - small, y: (b.midY - small / 2).rounded(), width: small, height: small)
        focusPauseButton.frame = CGRect(x: focusStopButton.frame.minX - 6 - small, y: focusStopButton.frame.minY, width: small, height: small)
        focusTitle.frame = CGRect(x: 30, y: (b.midY - 9).rounded(), width: 60, height: 18)
        focusTime.frame = CGRect(x: 90, y: (b.midY - 10).rounded(), width: focusPauseButton.frame.minX - 100, height: 20)
    }

    private func layoutMusicRow() {
        let b = musicRow.bounds
        artView.frame = CGRect(x: 0, y: 0, width: artSize, height: artSize)
        let midY = artView.frame.midY
        let small: CGFloat = 26, big: CGFloat = 34, spacing: CGFloat = 6
        nextButton.frame = CGRect(x: b.width - small, y: midY - small / 2, width: small, height: small)
        playButton.frame = CGRect(x: nextButton.frame.minX - spacing - big, y: midY - big / 2, width: big, height: big)
        prevButton.frame = CGRect(x: playButton.frame.minX - spacing - small, y: midY - small / 2, width: small, height: small)

        let textX = artView.frame.maxX + 14
        let textW = max(prevButton.frame.minX - 14 - textX, 40)
        titleLabel.frame = CGRect(x: textX, y: artView.frame.maxY - 20, width: textW, height: 18)
        artistLabel.frame = CGRect(x: textX, y: titleLabel.frame.minY - 18, width: textW, height: 16)
        progressView.frame = CGRect(x: textX, y: 6, width: textW, height: 4)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressTrack.frame = progressView.bounds
        CATransaction.commit()
        updateProgress(animated: false)
    }

    // MARK: Content visibility

    private func visibleEarViews(_ kind: EarKind?) -> Set<ObjectIdentifier> {
        let views: [NSView]
        switch kind {
        case .media: views = [earArtView, bars]
        case .nextUp: views = [earDot, earLeftText, earRightText]
        case .alert where alert?.level != nil: views = [earIcon, levelTrack]
        case .focus, .alert: views = [earIcon, earRightText]
        case .mediaPlus(.focus): views = [earArtView, earRightIcon, earRightText]
        case .mediaPlus(.nextUp): views = [earArtView, earRightDot, earRightText]
        case nil: views = []
        }
        return Set(views.map(ObjectIdentifier.init))
    }

    private func updateContent(animated: Bool) {
        let showEars = state == .collapsed
        let showExpanded = state == .expanded
        let kind = earKind
        var visible = showEars ? visibleEarViews(kind) : []
        if earLayout?.compact == true { visible.remove(ObjectIdentifier(bars)) }

        for v in earViews {
            let on = visible.contains(ObjectIdentifier(v))
            fade(v, to: on ? 1 : 0, duration: animated ? (on ? 0.22 : 0.1) : 0, delay: on && animated ? 0.1 : 0)
        }
        bars.setActive(showEars && kind == .media && nowPlaying?.isPlaying == true)
        agendaView.setOnScreen(showExpanded && panelMode == .calendar)
        mirrorView.setOnScreen(showExpanded && panelMode == .mirror)

        if showExpanded {
            if expandedContent.isHidden || expandedContent.alphaValue < 1 {
                // Relative times ("In 2 hr", dimmed past events) are refreshed on open.
                applyNextUp()
                onExpand?()
                if panelMode == .calendar { refreshAgenda() }
                expandedContent.isHidden = false
                fade(expandedContent, to: 1, duration: animated ? 0.26 : 0, delay: animated ? 0.06 : 0)
                // No slide: the masked reveal follows the shape instead.
            }
            updateTick()
        } else {
            fade(expandedContent, to: 0, duration: animated ? 0.1 : 0)
            updateTick()
            let gen = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + (animated ? 0.12 : 0)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen, self.state != .expanded else { return }
                    self.expandedContent.isHidden = true
                }
            }
        }
    }

    private func fade(_ view: NSView, to alpha: CGFloat, duration: Double, delay: Double = 0) {
        guard let layer = view.layer else { view.alphaValue = alpha; return }
        let from = layer.presentation()?.opacity ?? layer.opacity
        guard abs(CGFloat(from) - alpha) > 0.01 || abs(view.alphaValue - alpha) > 0.01 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.alphaValue = alpha
        layer.removeAnimation(forKey: "fade")
        CATransaction.commit()
        guard duration > 0, abs(CGFloat(from) - alpha) > 0.01 else { return }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = from
        a.toValue = Float(alpha)
        a.duration = duration
        a.beginTime = CACurrentMediaTime() + delay
        a.fillMode = .backwards
        a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(a, forKey: "fade")
    }

    // MARK: Ear content

    private func applyEarText() {
        switch earKind {
        case .nextUp:
            if let e = nextUp {
                earLeftText.stringValue = e.title
                earRightText.stringValue = Self.countdown(e)
                earDot.layer?.backgroundColor = NSColor(srgbRed: e.color[0], green: e.color[1], blue: e.color[2], alpha: 1).cgColor
            }
        case .focus:
            if let f = focus {
                earIcon.image = symbol(f.isPaused ? "pause.circle.fill" : "timer", size: 13)
                earIcon.contentTintColor = .systemOrange
                earRightText.stringValue = "\(f.minutesLeft())m"
                earRightText.textColor = f.isPaused ? NSColor(white: 1, alpha: 0.55) : .white
            }
        case .alert:
            if let a = alert {
                earIcon.image = symbol(a.symbol, size: 13)
                earIcon.contentTintColor = a.level != nil ? .white : a.tint
                levelFill.backgroundColor = a.tint.cgColor
                earRightText.stringValue = a.text
                earRightText.textColor = .white
            }
        case .mediaPlus(.focus):
            if let f = focus {
                earRightIcon.image = symbol(f.isPaused ? "pause.fill" : "timer", size: 10)
                earRightIcon.contentTintColor = .systemOrange
                earRightText.stringValue = "\(f.minutesLeft())m"
            }
        case .mediaPlus(.nextUp):
            if let e = nextUp {
                earRightText.stringValue = Self.countdown(e)
                earRightDot.layer?.backgroundColor = NSColor(srgbRed: e.color[0], green: e.color[1], blue: e.color[2], alpha: 1).cgColor
            }
        default:
            break
        }
        if earKind != .focus { earRightText.textColor = .white }
    }

    // MARK: Now playing

    private func applyNowPlaying(old: NowPlaying?) {
        let np = nowPlaying
        if np?.artworkVersion != old?.artworkVersion || (np == nil) != (old == nil) {
            artImage = np?.artwork.flatMap { NSImage(data: $0) }
            accent = artImage.map(Self.accentColor(of:)) ?? .white
            bars.color = accent.cgColor
            setArtwork(earArtView, cornerRadius: 6, symbolSize: 11)
            setArtwork(artView, cornerRadius: 12, symbolSize: 24)
        }

        titleLabel.stringValue = np?.title ?? "Nothing playing"
        artistLabel.stringValue = np?.artist ?? ""
        let playing = np?.isPlaying ?? false
        playButton.image = symbol(playing ? "pause.fill" : "play.fill", size: 20)
        for b in [prevButton, playButton, nextButton] {
            b.isEnabled = np != nil
            b.alphaValue = np != nil ? 1 : 0.35
        }

        let source = sourceInfo(pid: np?.pid)
        if let name = source?.name, !name.isEmpty, np != nil {
            artistLabel.stringValue = [np?.artist, name].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
        }
        sourceLabel.stringValue = source?.name ?? ""
        sourceIcon.image = source?.icon
        sourceIcon.isHidden = source?.icon == nil

        bars.setActive(state == .collapsed && earKind == .media && playing)
        updateProgress(animated: false)
        updateTick()
    }

    private func setArtwork(_ view: NSImageView, cornerRadius: CGFloat, symbolSize: CGFloat) {
        view.layer?.cornerRadius = cornerRadius
        if let artImage {
            view.image = artImage
            view.imageScaling = .scaleAxesIndependently
            view.contentTintColor = nil
            view.layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            view.image = symbol("music.note", size: symbolSize, weight: .medium)
            view.imageScaling = .scaleNone
            view.contentTintColor = NSColor(white: 1, alpha: 0.5)
            view.layer?.backgroundColor = NSColor(white: 1, alpha: 0.12).cgColor
        }
    }

    /// Average artwork color, lifted so it reads on black. Computed once per track.
    private static func accentColor(of image: NSImage) -> NSColor {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 4, bitsPerPixel: 32) else { return .white }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .medium
        image.draw(in: NSRect(x: 0, y: 0, width: 1, height: 1))
        NSGraphicsContext.restoreGraphicsState()
        guard let c = rep.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB) else { return .white }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return NSColor(hue: h, saturation: min(s * 1.2, 0.85), brightness: max(b, 0.85), alpha: 1)
    }

    private func sourceInfo(pid: Int32?) -> (name: String, icon: NSImage?)? {
        guard let pid else { return nil }
        if let cache = sourceCache, cache.pid == pid { return (cache.name, cache.icon) }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        let name = app.localizedName ?? ""
        let icon = app.icon
        icon?.size = NSSize(width: 14, height: 14)
        sourceCache = (pid, name, icon)
        return (name, icon)
    }

    // MARK: Next up and focus

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    private func applyNextUp() {
        applyEarText()
        guard let e = shownNext else { return }
        nextUpTitle.stringValue = e.title
        nextUpDetail.stringValue = Self.whenText(e)
        nextUpBar.layer?.backgroundColor = NSColor(srgbRed: e.color[0], green: e.color[1], blue: e.color[2], alpha: 1).cgColor
        // Join only around meeting time.
        joinButton.isHidden = e.joinURL == nil || e.start.timeIntervalSinceNow > 15 * 60
        layoutNextUpRow()
    }

    /// "In 8 min · 7:41 – 9:01 PM", "Now · …", "In 2 hr · …", "Tomorrow · …", "Fri, Dec 19 · …".
    static func whenText(_ e: NextUpEvent, now: Date = Date()) -> String {
        let tf = timeFormatter
        let range = "\(tf.string(from: e.start)) – \(tf.string(from: e.end))"
        if e.hasStarted(at: now) { return "Now · \(range)" }
        let mins = e.minutesUntilStart(at: now)
        let cal = Calendar.current
        if cal.isDate(e.start, inSameDayAs: now) {
            if mins < 60 { return "In \(mins) min · \(range)" }
            let hours = Int((Double(mins) / 60).rounded())
            return "In \(hours) hr · \(range)"
        }
        if cal.isDateInTomorrow(e.start) { return "Tomorrow · \(range)" }
        let df = DateFormatter()
        df.setLocalizedDateFormatFromTemplate("EEEMMMd")
        return "\(df.string(from: e.start)) · \(range)"
    }

    /// Collapsed countdown: "now", "8m", "1h20m", "3h".
    static func countdown(_ e: NextUpEvent, now: Date = Date()) -> String {
        if e.hasStarted(at: now) { return "now" }
        let m = e.minutesUntilStart(at: now)
        if m < 60 { return "\(m)m" }
        let h = m / 60, r = m % 60
        return r == 0 || h >= 3 ? "\(h)h" : "\(h)h\(r)m"
    }

    // MARK: Battery and devices

    private func applyPower() {
        guard let p = power else { batteryIcon.isHidden = true; batteryLabel.isHidden = true; return }
        batteryIcon.isHidden = false
        batteryLabel.isHidden = false
        let level = p.percent >= 88 ? "100" : p.percent >= 63 ? "75" : p.percent >= 38 ? "50" : p.percent >= 13 ? "25" : "0"
        let name = p.isCharging || (p.onAC && p.percent >= 100) ? "battery.100percent.bolt" : "battery.\(level)percent"
        batteryIcon.image = symbol(name, size: 13, weight: .regular)
        batteryIcon.contentTintColor = p.isCharging ? .systemGreen
            : (!p.onAC && p.percent <= 20) ? .systemRed
            : p.lowPowerMode ? .systemYellow : NSColor(white: 1, alpha: 0.55)
        batteryLabel.stringValue = "\(p.percent)%"
        needsLayout = true
    }

    private func applyDevices() {
        devicesRow.subviews.forEach { $0.removeFromSuperview() }
        for d in devices {
            let chip = NSView()
            chip.wantsLayer = true
            chip.layer?.cornerRadius = 12
            chip.layer?.backgroundColor = NSColor(white: 1, alpha: 0.1).cgColor
            let icon = NSImageView(image: symbol(Self.deviceSymbol(d.kind), size: 12, weight: .medium) ?? NSImage())
            icon.contentTintColor = .white
            let label = NSTextField(labelWithString: Self.shortName(d.name))
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            label.textColor = .white
            label.lineBreakMode = .byTruncatingTail
            let level = NSTextField(labelWithString: d.batteryText ?? "")
            level.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            level.textColor = (d.lowestLevel ?? 100) <= 20 ? .systemRed : NSColor(white: 1, alpha: 0.6)
            for v in [icon, label, level] { chip.addSubview(v) }
            chip.toolTip = [d.name, d.caseLevel.map { "Case \($0)%" }].compactMap { $0 }.joined(separator: " · ")
            devicesRow.addSubview(chip)
        }
        layoutDevicesRow()
    }

    private func layoutDevicesRow() {
        var x: CGFloat = 0
        let h = devicesRow.bounds.height
        for chip in devicesRow.subviews {
            let views = chip.subviews
            guard views.count == 3, let label = views[1] as? NSTextField, let level = views[2] as? NSTextField else { continue }
            let nameW = min(textWidth(label.stringValue, label.font!) + 4, 130)
            let levelW = level.stringValue.isEmpty ? 0 : textWidth(level.stringValue, level.font!) + 4
            let w = 10 + 16 + 4 + nameW + (levelW > 0 ? 4 + levelW : 0) + 10
            guard x + w <= devicesRow.bounds.width else { chip.isHidden = true; continue }
            chip.isHidden = false
            chip.frame = CGRect(x: x, y: 0, width: w, height: h)
            views[0].frame = CGRect(x: 10, y: (h - 14) / 2, width: 16, height: 14)
            label.frame = CGRect(x: 30, y: (h - 15) / 2, width: nameW, height: 15)
            level.frame = CGRect(x: label.frame.maxX + 4, y: (h - 15) / 2, width: levelW, height: 15)
            x += w + 6
        }
    }

    static func deviceSymbol(_ kind: ConnectedDevice.Kind) -> String {
        switch kind {
        case .airpods: return "airpodspro"
        case .headphones: return "headphones"
        case .speaker: return "hifispeaker.fill"
        case .keyboard: return "keyboard"
        case .mouse: return "magicmouse.fill"
        case .trackpad: return "rectangle.and.hand.point.up.left.fill"
        case .controller: return "gamecontroller.fill"
        case .other: return "dot.radiowaves.left.and.right"
        }
    }

    /// "Atharva’s AirPods Pro" -> "AirPods Pro".
    static func shortName(_ name: String) -> String {
        for sep in ["’s ", "'s "] {
            if let r = name.range(of: sep), name.distance(from: name.startIndex, to: r.lowerBound) < 20 {
                return String(name[r.upperBound...])
            }
        }
        return name
    }

    // MARK: Calendar tab

    private func refreshAgenda() {
        let cal = Calendar.current
        let day = cal.date(byAdding: .day, value: dayOffset, to: cal.startOfDay(for: Date()))!
        agendaEvents = eventsForDay(day)
        agendaView.show(day: day, events: agendaEvents, canGoBack: dayOffset > 0,
                        canGoForward: dayOffset < Self.maxDayOffset)
    }

    func debugChangeDay(_ delta: Int) { changeDay(delta) }

    private func changeDay(_ delta: Int) {
        let next = delta == 0 ? 0 : min(max(dayOffset + delta, 0), Self.maxDayOffset)
        guard next != dayOffset else { return }
        dayOffset = next
        refreshAgenda()
        reflow()
    }

    private static let tabInfo: [PanelMode: (String, String)] = [
        .now: ("play.circle", "Now"), .calendar: ("calendar", "Calendar"), .notes: ("note.text", "Notes"),
        .tray: ("tray", "Tray"), .clipboard: ("doc.on.clipboard", "Clipboard"), .mirror: ("camera", "Mirror"),
    ]

    private func updateTabs() {
        for (mode, b) in tabButtons {
            let selected = panelMode == mode
            b.contentTintColor = NSColor(white: 1, alpha: selected ? 1 : 0.5)
            b.layer?.backgroundColor = NSColor(white: 1, alpha: selected ? 0.16 : 0).cgColor
        }
    }

    @objc private func tabTapped(_ sender: NSButton) {
        guard let mode = tabButtons.first(where: { $0.value === sender })?.key else { return }
        setPanelMode(mode)
    }

    // MARK: Drop files on the island -> tray

    private func setupDropTarget() {
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSource as? TrayTile == nil,
              sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        else { return [] }
        leaveWork?.cancel()
        if state != .expanded { transition(to: .expanded) }
        setPanelMode(.tray)
        trayView.setDropTarget(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingSource as? TrayTile == nil ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        trayView.setDropTarget(false)
        scheduleCollapse()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        trayView.setDropTarget(false)
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                          options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        onTrayAdd?(urls)
        return true
    }

    /// Notes stays open while you type, until you click elsewhere.
    private var holdsOpen: Bool {
        panelMode == .notes && notesView.isEditing && window?.isKeyWindow == true
    }

    @objc private func panelResignedKey() {
        guard state == .expanded, !pointerInHoverRect, !menuOpen else { return }
        transition(to: restingState)
    }

    private func applyFocus() {
        applyEarText()
        updateFocusTime()
        guard let f = focus else { return }
        focusPauseButton.image = symbol(f.isPaused ? "play.fill" : "pause.fill", size: 14)
        focusIcon.image = symbol("timer", size: 16)
        updateTick()
    }

    private func updateFocusTime() {
        guard let f = focus else { return }
        let r = Int(f.remaining().rounded(.up))
        focusTime.stringValue = String(format: "%d:%02d", r / 60, r % 60) + (f.isPaused ? "  paused" : "")
    }

    // MARK: 1 Hz tick (only while expanded and something is counting)

    private func updateTick() {
        let needed = state == .expanded && (nowPlaying?.isPlaying == true || (focus != nil && focus?.isPaused == false))
        if needed, tickTimer == nil {
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateProgress(animated: true)
                    self?.updateFocusTime()
                }
            }
            t.tolerance = 0.25
            RunLoop.main.add(t, forMode: .common)
            tickTimer = t
            updateProgress(animated: false)
            updateFocusTime()
        } else if !needed, let t = tickTimer {
            t.invalidate()
            tickTimer = nil
        }
    }

    private func updateProgress(animated: Bool) {
        let width = progressView.bounds.width
        var fraction: CGFloat = 0
        if let np = nowPlaying, let duration = np.duration, duration > 0, let pos = np.position() {
            fraction = CGFloat(pos / duration)
        }
        progressView.isHidden = nowPlaying?.duration == nil
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(1)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
        } else {
            CATransaction.setDisableActions(true)
        }
        progressFill.frame = CGRect(x: 0, y: 0, width: width * min(max(fraction, 0), 1), height: progressView.bounds.height)
        CATransaction.commit()
    }

    // MARK: Setup

    private func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .semibold) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: name)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
    }

    private func setUpSubviews() {
        shapeView.autoresizingMask = [.width, .height]
        addSubview(shapeView)

        for v in earViews {
            v.wantsLayer = true
            v.alphaValue = 0
            addSubview(v)
        }
        earArtView.layer?.masksToBounds = true
        earIcon.imageScaling = .scaleProportionallyDown
        earDot.layer?.cornerRadius = 3.5
        earRightDot.layer?.cornerRadius = 3.5
        earRightIcon.imageScaling = .scaleProportionallyDown
        earLeftText.font = earFont
        earLeftText.textColor = .white
        earLeftText.lineBreakMode = .byTruncatingTail
        earRightText.font = earDigitsFont
        earRightText.textColor = .white
        earRightText.alignment = .right
        earRightText.lineBreakMode = .byClipping

        expandedContent.wantsLayer = true
        expandedContent.alphaValue = 0
        expandedContent.isHidden = true
        addSubview(expandedContent)

        sourceLabel.font = .systemFont(ofSize: 11, weight: .medium)
        sourceLabel.textColor = NSColor(white: 1, alpha: 0.55)
        sourceLabel.lineBreakMode = .byTruncatingTail
        configure(timerButton, "timer", size: 13, action: #selector(timerTapped(_:)))
        configure(gearButton, "ellipsis.circle", size: 14, action: #selector(gearTapped(_:)))
        timerButton.contentTintColor = NSColor(white: 1, alpha: 0.55)
        gearButton.contentTintColor = NSColor(white: 1, alpha: 0.55)

        // Next up row
        nextUpBar.wantsLayer = true
        nextUpBar.layer?.cornerRadius = 2
        nextUpTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        nextUpTitle.textColor = .white
        nextUpTitle.lineBreakMode = .byTruncatingTail
        nextUpDetail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        nextUpDetail.textColor = NSColor(white: 1, alpha: 0.6)
        nextUpDetail.lineBreakMode = .byTruncatingTail
        joinButton.isBordered = false
        joinButton.wantsLayer = true
        joinButton.layer?.cornerRadius = 13
        joinButton.layer?.backgroundColor = NSColor.systemBlue.cgColor
        joinButton.attributedTitle = NSAttributedString(string: "Join", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white,
        ])
        joinButton.target = self
        joinButton.action = #selector(joinTapped)
        nextUpRow.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(nextUpTapped)))
        for v in [nextUpBar, nextUpTitle, nextUpDetail, joinButton] as [NSView] { nextUpRow.addSubview(v) }

        // Focus row
        focusIcon.contentTintColor = .systemOrange
        focusTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        focusTitle.textColor = .white
        focusTime.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        focusTime.textColor = .white
        configure(focusPauseButton, "pause.fill", size: 14, action: #selector(focusPauseTapped))
        configure(focusStopButton, "xmark", size: 13, action: #selector(focusStopTapped))
        for v in [focusIcon, focusTitle, focusTime, focusPauseButton, focusStopButton] as [NSView] { focusRow.addSubview(v) }

        // Music row
        artView.wantsLayer = true
        artView.layer?.masksToBounds = true
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        artistLabel.font = .systemFont(ofSize: 12)
        artistLabel.textColor = NSColor(white: 1, alpha: 0.6)
        artistLabel.lineBreakMode = .byTruncatingTail
        progressView.wantsLayer = true
        progressTrack.backgroundColor = NSColor(white: 1, alpha: 0.18).cgColor
        progressTrack.cornerRadius = 2
        progressFill.backgroundColor = NSColor(white: 1, alpha: 0.85).cgColor
        progressFill.cornerRadius = 2
        progressView.layer?.addSublayer(progressTrack)
        progressView.layer?.addSublayer(progressFill)
        configure(prevButton, "backward.fill", size: 15, action: #selector(previousTapped))
        configure(playButton, "play.fill", size: 20, action: #selector(playTapped))
        configure(nextButton, "forward.fill", size: 15, action: #selector(nextTapped))
        for v in [artView, titleLabel, artistLabel, progressView, prevButton, playButton, nextButton] as [NSView] {
            musicRow.addSubview(v)
        }

        for mode in PanelMode.allCases {
            let b = NSButton()
            let (sym, name) = Self.tabInfo[mode]!
            b.isBordered = false
            b.bezelStyle = .regularSquare
            b.imagePosition = .imageOnly
            b.image = NSImage(systemSymbolName: sym, accessibilityDescription: name)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
            b.toolTip = name
            b.wantsLayer = true
            b.layer?.cornerRadius = 11
            b.target = self
            b.action = #selector(tabTapped(_:))
            tabButtons[mode] = b
            expandedContent.addSubview(b)
        }
        updateTabs()
        setupDropTarget()
        trayView.onOpen = { url in NSWorkspace.shared.open(url) }
        trayView.onRemove = { url in TrayStore.shared.remove(url) }
        trayView.onClear = { TrayStore.shared.clear() }
        trayView.onDragEnded = { [weak self] in self?.scheduleCollapse() }
        trayView.show(TrayStore.shared.items)
        NotificationCenter.default.addObserver(self, selector: #selector(panelResignedKey),
                                               name: NSWindow.didResignKeyNotification, object: nil)
        agendaView.isHidden = true
        agendaView.onOpen = { [weak self] e in self?.onOpenNextUp?(e) }
        agendaView.onJoin = { [weak self] url in self?.onJoin?(url) }
        agendaView.onChangeDay = { [weak self] d in self?.changeDay(d) }

        micIcon.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Microphone in use")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        micIcon.contentTintColor = .systemOrange
        camIcon.image = NSImage(systemSymbolName: "video.fill", accessibilityDescription: "Camera in use")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        camIcon.contentTintColor = .systemGreen
        camIcon.toolTip = "Camera in use"
        micIcon.isHidden = true
        camIcon.isHidden = true
        levelTrack.wantsLayer = true
        levelTrack.layer?.cornerRadius = 3
        levelTrack.layer?.backgroundColor = NSColor(white: 1, alpha: 0.2).cgColor
        levelFill.cornerRadius = 3
        levelTrack.layer?.addSublayer(levelFill)
        batteryIcon.imageScaling = .scaleProportionallyDown
        batteryLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        batteryLabel.textColor = NSColor(white: 1, alpha: 0.55)
        batteryIcon.isHidden = true
        batteryLabel.isHidden = true

        for v in [sourceIcon, sourceLabel, batteryIcon, batteryLabel, timerButton, gearButton,
                  nextUpRow, focusRow, devicesRow, musicRow, agendaView, notesView, trayView, mirrorView,
                  clipboardView, micIcon, camIcon] as [NSView] {
            expandedContent.addSubview(v)
        }
    }

    private func configure(_ b: NSButton, _ name: String, size: CGFloat, action: Selector) {
        b.isBordered = false
        b.bezelStyle = .regularSquare
        b.imagePosition = .imageOnly
        b.target = self
        b.action = action
        b.contentTintColor = .white
        b.image = symbol(name, size: size)
    }

    // MARK: Actions

    @objc private func previousTapped() { onMediaCommand?(.previous) }
    @objc private func nextTapped() { onMediaCommand?(.next) }

    @objc private func playTapped() {
        guard var np = nowPlaying else { return }
        onMediaCommand?(.toggle)
        np.elapsed = np.position()
        np.timestamp = Date()
        np.isPlaying.toggle()     // optimistic; the helper confirms shortly after
        nowPlaying = np
    }

    @objc private func nextUpTapped() {
        if let e = shownNext { onOpenNextUp?(e) }
    }

    @objc private func joinTapped() {
        if let url = shownNext?.joinURL { onJoin?(url) }
    }

    @objc private func focusPauseTapped() {
        guard let f = focus else { return }
        onFocusCommand?(f.isPaused ? .resume : .pause)
    }

    @objc private func focusStopTapped() { onFocusCommand?(.stop) }

    private func popUp(_ menu: NSMenu, from sender: NSButton) {
        menuOpen = true
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: sender)
        menuOpen = false
        // Collapse if the pointer left while the menu was open.
        if let window, !window.frame.contains(NSEvent.mouseLocation) { scheduleCollapse() }
    }

    @objc private func timerTapped(_ sender: NSButton) {
        let menu = NSMenu()
        if let f = focus {
            let toggle = NSMenuItem(title: f.isPaused ? "Resume Focus" : "Pause Focus", action: #selector(focusPauseTapped), keyEquivalent: "")
            toggle.target = self
            menu.addItem(toggle)
            let stop = NSMenuItem(title: "Stop Focus", action: #selector(focusStopTapped), keyEquivalent: "")
            stop.target = self
            menu.addItem(stop)
        } else {
            for minutes in [15, 25, 45, 60] {
                let item = NSMenuItem(title: "Focus for \(minutes) min", action: #selector(focusPresetTapped(_:)), keyEquivalent: "")
                item.target = self
                item.tag = minutes
                menu.addItem(item)
            }
        }
        popUp(menu, from: sender)
    }

    @objc private func focusPresetTapped(_ sender: NSMenuItem) {
        onFocusCommand?(.start(minutes: sender.tag))
    }

    @objc private func gearTapped(_ sender: NSButton) {
        let menu = NSMenu()
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(settingsTapped), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        let login = NSMenuItem(title: "Open at Login", action: #selector(loginTapped), keyEquivalent: "")
        login.target = self
        login.state = isLoginItemEnabled() ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Ledge", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApp
        menu.addItem(quit)
        popUp(menu, from: sender)
    }

    @objc private func loginTapped() { onToggleLoginItem?() }
    @objc private func settingsTapped() { onOpenSettings?() }
}
