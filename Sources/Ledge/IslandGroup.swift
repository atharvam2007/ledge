import AppKit
import LedgeCore

/// Every island on screen (the notch one, plus one per extra display). Shared
/// state is set here once and applied to all of them, including islands created
/// later when a display is plugged in.
final class IslandGroup {
    private(set) var members: [IslandView] = []

    func add(_ island: IslandView) {
        members.append(island)
        apply(to: island)
    }

    func remove(_ island: IslandView) { members.removeAll { $0 === island } }

    private func each(_ f: (IslandView) -> Void) { members.forEach(f) }

    var topKind: Activity.Kind? { didSet { each { $0.topKind = topKind } } }
    var glanceableKinds: Set<Activity.Kind> = [] { didSet { each { $0.glanceableKinds = glanceableKinds } } }
    var nowPlaying: NowPlaying? { didSet { each { $0.nowPlaying = nowPlaying } } }
    var nextUp: NextUpEvent? { didSet { each { $0.nextUp = nextUp } } }
    var upcoming: NextUpEvent? { didSet { each { $0.upcoming = upcoming } } }
    var focus: FocusState? { didSet { each { $0.focus = focus } } }
    var power: PowerState? { didSet { each { $0.power = power } } }
    var devices: [ConnectedDevice] = [] { didSet { each { $0.devices = devices } } }
    var privacy = PrivacyMonitor.State() { didSet { each { $0.privacy = privacy } } }
    var clipboardEnabled = true { didSet { each { $0.clipboardEnabled = clipboardEnabled } } }
    private var clipItems: [ClipItem] = []
    private var trayItems: [URL] = []

    func calendarDataChanged() { each { $0.calendarDataChanged() } }
    func showTray(_ items: [URL]) { trayItems = items; each { $0.showTray(items) } }
    func showClipboard(_ items: [ClipItem]) { clipItems = items; each { $0.clipboardView.show(items) } }
    var isMirrorActive: Bool { members.contains { $0.isMirrorActive } }

    func flash(symbol: String, text: String, tint: NSColor = .white, seconds: TimeInterval = 4,
               level: Float? = nil, action: (() -> Void)? = nil) {
        each { $0.flash(symbol: symbol, text: text, tint: tint, seconds: seconds, level: level, action: action) }
    }

    private func apply(to i: IslandView) {
        i.topKind = topKind
        i.glanceableKinds = glanceableKinds
        i.nowPlaying = nowPlaying
        i.nextUp = nextUp
        i.upcoming = upcoming
        i.focus = focus
        i.power = power
        i.devices = devices
        i.privacy = privacy
        i.clipboardEnabled = clipboardEnabled
        i.clipboardView.show(clipItems)
        i.showTray(trayItems)
    }
}
