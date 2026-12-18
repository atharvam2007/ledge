import AppKit
import LedgeCore

/// The expanded island's Calendar tab: a day header with arrows, an all-day
/// strip, and a scrollable hour grid (like Google Calendar's day view) with
/// events as colored blocks and a red line at the current time.
///
/// Cost: the grid is drawn once per resize/scroll by AppKit; event blocks are
/// plain views rebuilt only when the day or data changes. The only timer moves
/// the now-line once a minute, and runs only while this view is on screen.
@MainActor
final class AgendaView: NSView {
    static let headerHeight: CGFloat = 24
    static let allDayHeight: CGFloat = 22
    static let gridViewport: CGFloat = 264
    static let hourHeight: CGFloat = 44

    var onOpen: ((NextUpEvent) -> Void)?
    var onJoin: ((URL) -> Void)?
    var onChangeDay: ((Int) -> Void)?   // -1, +1, or 0 = back to today

    private let dayLabel = NSTextField(labelWithString: "")
    private let prevButton = NSButton()
    private let nextButton = NSButton()
    private let todayButton = NSButton()
    private let allDayStrip = NSScrollView()
    private let allDayContent = FlippedChips()
    private var chips: [EventChip] = []
    private let scroll = NSScrollView()
    private let grid = DayGrid()
    private var events: [NextUpEvent] = []
    private var day = Date()
    private var nowTimer: Timer?

    /// Total height for a day's events (the island grows to fit).
    static let chipGap: CGFloat = 4
    static let maxAllDayRows = 3
    private static let chipFont = NSFont.systemFont(ofSize: 11, weight: .semibold)

    /// Total height for a day's events at a given view width (the island grows to fit).
    static func preferredHeight(events: [NextUpEvent], width: CGFloat) -> CGFloat {
        let titles = events.filter { $0.isAllDay }.map(\.title)
        let strip = titles.isEmpty ? 0 : allDayStripHeight(rows: min(flow(titles, width: width - DayGrid.gutter).count, maxAllDayRows)) + 4
        return headerHeight + 6 + strip + gridViewport
    }

    private static func allDayStripHeight(rows: Int) -> CGFloat {
        CGFloat(rows) * allDayHeight + CGFloat(max(rows - 1, 0)) * chipGap
    }

    /// Chips sized to their titles, wrapped onto rows: [[(index, width)]].
    static func flow(_ titles: [String], width: CGFloat) -> [[(Int, CGFloat)]] {
        var rows: [[(Int, CGFloat)]] = [[]]
        var x: CGFloat = 0
        for (i, t) in titles.enumerated() {
            let w = min((t as NSString).size(withAttributes: [.font: chipFont]).width.rounded(.up) + 16, width)
            if x > 0 && x + w > width {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append((i, w))
            x += w + chipGap
        }
        return rows
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        dayLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        dayLabel.textColor = .white
        dayLabel.lineBreakMode = .byTruncatingTail
        for (b, name, action) in [(prevButton, "chevron.left", #selector(prevDay)), (nextButton, "chevron.right", #selector(nextDay))] {
            b.isBordered = false
            b.imagePosition = .imageOnly
            b.image = NSImage(systemSymbolName: name, accessibilityDescription: name)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
            b.contentTintColor = NSColor(white: 1, alpha: 0.7)
            b.target = self
            b.action = action
        }
        todayButton.isBordered = false
        todayButton.attributedTitle = NSAttributedString(string: "Today", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.systemBlue,
        ])
        todayButton.target = self
        todayButton.action = #selector(goToday)

        allDayStrip.drawsBackground = false
        allDayStrip.hasVerticalScroller = true
        allDayStrip.scrollerStyle = .overlay
        allDayStrip.autohidesScrollers = true
        allDayStrip.documentView = allDayContent

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.documentView = grid
        grid.onOpen = { [weak self] e in self?.onOpen?(e) }
        grid.onJoin = { [weak self] url in self?.onJoin?(url) }

        for v in [dayLabel, prevButton, nextButton, todayButton, allDayStrip, scroll] as [NSView] { addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(day: Date, events: [NextUpEvent], canGoBack: Bool, canGoForward: Bool) {
        let cal = Calendar.current
        let dayChanged = !cal.isDate(day, inSameDayAs: self.day)
        self.day = day
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEEEMMMd")
        let prefix = cal.isDateInToday(day) ? "Today · " : (cal.isDateInTomorrow(day) ? "Tomorrow · " : "")
        dayLabel.stringValue = prefix + f.string(from: day)
        prevButton.isEnabled = canGoBack
        nextButton.isEnabled = canGoForward
        prevButton.alphaValue = canGoBack ? 1 : 0.3
        nextButton.alphaValue = canGoForward ? 1 : 0.3
        todayButton.isHidden = cal.isDateInToday(day)

        if events != self.events || dayChanged {
            self.events = events
            grid.set(day: day, events: events.filter { !$0.isAllDay })
            rebuildAllDay()
            needsLayout = true
            layoutSubtreeIfNeeded()
            scrollToInteresting()
        } else {
            grid.refreshTimeState()
        }
    }

    /// Starts/stops the once-a-minute now-line update.
    func setOnScreen(_ on: Bool) {
        if on, nowTimer == nil {
            grid.refreshTimeState()
            // Fire on minute boundaries so the line moves when the clock does.
            let next = (Date().timeIntervalSinceReferenceDate / 60).rounded(.up) * 60
            let t = Timer(fire: Date(timeIntervalSinceReferenceDate: next), interval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.grid.refreshTimeState() }
            }
            t.tolerance = 5
            RunLoop.main.add(t, forMode: .common)
            nowTimer = t
        } else if !on, let t = nowTimer {
            t.invalidate()
            nowTimer = nil
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let hh = Self.headerHeight
        let btn: CGFloat = 20
        nextButton.frame = CGRect(x: w - btn, y: h - hh + 2, width: btn, height: btn)
        prevButton.frame = CGRect(x: nextButton.frame.minX - 4 - btn, y: h - hh + 2, width: btn, height: btn)
        todayButton.frame = CGRect(x: prevButton.frame.minX - 50, y: h - hh + 2, width: 44, height: btn)
        dayLabel.frame = CGRect(x: 0, y: h - hh + 3, width: max(todayButton.frame.minX - 8, 0), height: 18)

        var top = h - hh - 6
        if !chips.isEmpty {
            allDayStrip.isHidden = false
            let stripW = w - DayGrid.gutter
            let rows = Self.flow(chips.map(\.title), width: stripW)
            let stripH = Self.allDayStripHeight(rows: min(rows.count, Self.maxAllDayRows))
            allDayStrip.frame = CGRect(x: DayGrid.gutter, y: top - stripH, width: stripW, height: stripH)
            layoutAllDay(rows: rows, width: stripW)
            top -= stripH + 4
        } else {
            allDayStrip.isHidden = true
        }
        scroll.frame = CGRect(x: 0, y: 0, width: w, height: top)
        grid.frame = CGRect(x: 0, y: 0, width: w, height: DayGrid.contentHeight)
    }

    // MARK: All-day strip

    private func rebuildAllDay() {
        chips.forEach { $0.removeFromSuperview() }
        chips = events.filter { $0.isAllDay }.map { e in
            let chip = EventChip(event: e)
            chip.onOpen = { [weak self] in self?.onOpen?(e) }
            allDayContent.addSubview(chip)
            return chip
        }
    }

    /// Every all-day event, wrapped onto rows; past three rows the strip scrolls.
    private func layoutAllDay(rows: [[(Int, CGFloat)]], width: CGFloat) {
        allDayContent.frame = CGRect(x: 0, y: 0, width: width, height: Self.allDayStripHeight(rows: rows.count))
        for (r, row) in rows.enumerated() {
            var x: CGFloat = 0
            for (i, w) in row {
                chips[i].frame = CGRect(x: x, y: CGFloat(r) * (Self.allDayHeight + Self.chipGap), width: w, height: Self.allDayHeight)
                x += w + Self.chipGap
            }
        }
    }

    /// Today: an hour before now. Other days: an hour before the first event, else 8 AM.
    private func scrollToInteresting() {
        let cal = Calendar.current
        var hour: Double = 8
        if cal.isDateInToday(day) {
            let comps = cal.dateComponents([.hour, .minute], from: Date())
            hour = Double(comps.hour ?? 8) + Double(comps.minute ?? 0) / 60 - 1
        } else if let first = events.first(where: { !$0.isAllDay }) {
            let comps = cal.dateComponents([.hour, .minute], from: max(first.start, cal.startOfDay(for: day)))
            hour = Double(comps.hour ?? 8) + Double(comps.minute ?? 0) / 60 - 0.5
        }
        let viewport = scroll.contentView.bounds.height
        let y = min(max(CGFloat(hour) * Self.hourHeight, 0), max(DayGrid.contentHeight - viewport, 0))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    @objc private func prevDay() { onChangeDay?(-1) }
    @objc private func nextDay() { onChangeDay?(1) }
    @objc private func goToday() { onChangeDay?(0) }
}

// MARK: - Hour grid

@MainActor
private final class DayGrid: NSView {
    static let gutter: CGFloat = 44
    static var contentHeight: CGFloat { 24 * AgendaView.hourHeight + 12 }
    private static let topInset: CGFloat = 6

    var onOpen: ((NextUpEvent) -> Void)?
    var onJoin: ((URL) -> Void)?
    private var day = Date()
    private var events: [NextUpEvent] = []
    private var blocks: [EventBlock] = []
    private let nowLine = CALayer()
    private let nowDot = CALayer()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for l in [nowLine, nowDot] {
            l.backgroundColor = NSColor.systemRed.cgColor
            l.zPosition = 10
            layer?.addSublayer(l)
        }
        nowDot.cornerRadius = 4
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(day: Date, events: [NextUpEvent]) {
        self.day = day
        self.events = events
        blocks.forEach { $0.removeFromSuperview() }
        blocks = events.map { e in
            let b = EventBlock(event: e)
            b.onOpen = { [weak self] in self?.onOpen?(e) }
            b.onJoin = { [weak self] url in self?.onJoin?(url) }
            addSubview(b)
            return b
        }
        needsLayout = true
        needsDisplay = true
        refreshTimeState()
    }

    func y(for date: Date) -> CGFloat {
        let start = Calendar.current.startOfDay(for: day)
        let hours = min(max(date.timeIntervalSince(start) / 3600, 0), 24)
        return Self.topInset + CGFloat(hours) * AgendaView.hourHeight
    }

    func refreshTimeState() {
        blocks.forEach { $0.refreshTimeState() }
        let now = Date()
        let today = Calendar.current.isDate(now, inSameDayAs: day)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        nowLine.isHidden = !today
        nowDot.isHidden = !today
        if today {
            let y = self.y(for: now)
            nowLine.frame = CGRect(x: Self.gutter - 2, y: y - 0.75, width: bounds.width - Self.gutter + 2, height: 1.5)
            nowDot.frame = CGRect(x: Self.gutter - 6, y: y - 4, width: 8, height: 8)
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let columns = Self.columns(for: events)
        let areaX = Self.gutter + 4
        let areaW = bounds.width - areaX
        for (i, b) in blocks.enumerated() {
            let (col, count) = columns[i]
            let colW = areaW / CGFloat(count)
            let top = y(for: events[i].start)
            let bottom = max(y(for: events[i].end), top + 18)   // short events stay clickable
            b.frame = CGRect(x: areaX + CGFloat(col) * colW, y: top + 1, width: colW - 2, height: bottom - top - 2)
        }
        refreshTimeState()
    }

    override func draw(_ dirtyRect: NSRect) {
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor(white: 1, alpha: 0.45),
        ]
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("j")   // "9 AM" or "09" per locale
        let start = Calendar.current.startOfDay(for: day)
        for h in 0...24 {
            let y = Self.topInset + CGFloat(h) * AgendaView.hourHeight
            guard y >= dirtyRect.minY - 20, y <= dirtyRect.maxY + 20 else { continue }
            NSColor(white: 1, alpha: 0.1).setFill()
            NSRect(x: Self.gutter, y: y, width: bounds.width - Self.gutter, height: 1).fill()
            if h < 24 {
                NSColor(white: 1, alpha: 0.04).setFill()   // half-hour line
                NSRect(x: Self.gutter, y: y + AgendaView.hourHeight / 2, width: bounds.width - Self.gutter, height: 1).fill()
            }
            if h > 0 && h < 24, let date = Calendar.current.date(byAdding: .hour, value: h, to: start) {
                let s = f.string(from: date) as NSString
                let size = s.size(withAttributes: labelAttrs)
                s.draw(at: NSPoint(x: Self.gutter - 8 - size.width, y: y - size.height / 2), withAttributes: labelAttrs)
            }
        }
    }

    /// Side-by-side columns for overlapping events (column, columns in its cluster).
    static func columns(for events: [NextUpEvent]) -> [(Int, Int)] {
        var result = Array(repeating: (0, 1), count: events.count)
        let order = events.indices.sorted { events[$0].start < events[$1].start }
        var cluster: [Int] = []
        var colEnds: [Date] = []
        var clusterEnd = Date.distantPast
        func flush() {
            for i in cluster { result[i].1 = colEnds.count }
            cluster.removeAll()
            colEnds.removeAll()
        }
        for i in order {
            let e = events[i]
            if e.start >= clusterEnd { flush() }
            if let col = colEnds.firstIndex(where: { $0 <= e.start }) {
                colEnds[col] = e.end
                result[i].0 = col
            } else {
                colEnds.append(e.end)
                result[i].0 = colEnds.count - 1
            }
            cluster.append(i)
            clusterEnd = max(clusterEnd, e.end)
        }
        flush()
        return result
    }
}

// MARK: - Event views

/// Calendar color, lifted so dark calendar colors still read on black.
private func eventColor(_ e: NextUpEvent) -> NSColor {
    let c = NSColor(srgbRed: e.color[0], green: e.color[1], blue: e.color[2], alpha: 1)
    var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
    return NSColor(hue: h, saturation: s, brightness: max(b, 0.78), alpha: 1)
}

/// A timed event: tinted fill, solid left edge, title, time if there is room.
@MainActor
private final class EventBlock: NSView {
    var onOpen: (() -> Void)?
    var onJoin: ((URL) -> Void)?
    private let event: NextUpEvent
    private let edge = NSView()
    private let title = NSTextField(labelWithString: "")
    private let time = NSTextField(labelWithString: "")
    private let join = NSButton()

    init(event: NextUpEvent) {
        self.event = event
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.backgroundColor = eventColor(event).withAlphaComponent(0.3).cgColor
        layer?.masksToBounds = true
        edge.wantsLayer = true
        edge.layer?.backgroundColor = eventColor(event).cgColor
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.textColor = .white
        title.lineBreakMode = .byTruncatingTail
        title.stringValue = event.title
        let tf = DateFormatter()
        tf.timeStyle = .short
        var t = "\(tf.string(from: event.start)) – \(tf.string(from: event.end))"
        if let loc = event.location, !loc.isEmpty, !loc.hasPrefix("http") { t += " · \(loc)" }
        time.stringValue = t
        time.font = .systemFont(ofSize: 10)
        time.textColor = NSColor(white: 1, alpha: 0.7)
        time.lineBreakMode = .byTruncatingTail
        join.isBordered = false
        join.wantsLayer = true
        join.layer?.cornerRadius = 8
        join.layer?.backgroundColor = NSColor.systemBlue.cgColor
        join.attributedTitle = NSAttributedString(string: "Join", attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.white,
        ])
        join.target = self
        join.action = #selector(joinTapped)
        for v in [edge, title, time, join] as [NSView] { addSubview(v) }
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(openTapped)))
        toolTip = "\(event.title)\n\(t)"
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func refreshTimeState() {
        let now = Date()
        alphaValue = event.hasEnded(at: now) ? 0.45 : 1
        join.isHidden = event.joinURL == nil || event.hasEnded(at: now) || event.start.timeIntervalSince(now) > 15 * 60
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        edge.frame = CGRect(x: 0, y: 0, width: 3, height: h)
        let joinW: CGFloat = 34
        let showJoin = !join.isHidden && w > 90 && h >= 18
        join.frame = CGRect(x: w - joinW - 4, y: 3, width: joinW, height: 16)
        join.alphaValue = showJoin ? 1 : 0
        let textW = (showJoin ? join.frame.minX - 4 : w - 4) - 8
        if h < 30 {
            // Short event: title and time on one line.
            title.frame = CGRect(x: 8, y: (h - 15) / 2, width: textW, height: 15)
            time.isHidden = true
        } else {
            title.frame = CGRect(x: 8, y: 3, width: textW, height: 15)
            time.isHidden = false
            time.frame = CGRect(x: 8, y: 18, width: w - 12, height: 14)
        }
    }

    @objc private func openTapped() { onOpen?() }
    @objc private func joinTapped() { if let url = event.joinURL { onJoin?(url) } }
}

/// An all-day event in the strip above the grid.
@MainActor
private final class EventChip: NSView {
    var onOpen: (() -> Void)?

    convenience init(event: NextUpEvent) {
        self.init(title: event.title, color: eventColor(event))
    }

    let title: String

    init(title: String, color: NSColor) {
        self.title = title
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.backgroundColor = color.withAlphaComponent(0.3).cgColor
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail
        label.autoresizingMask = [.width]
        label.frame = CGRect(x: 7, y: 3, width: 100, height: 15)
        addSubview(label)
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(openTapped)))
        toolTip = title
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        subviews.first?.frame = CGRect(x: 7, y: (bounds.height - 15) / 2, width: max(bounds.width - 12, 0), height: 15)
    }

    @objc private func openTapped() { onOpen?() }
}

private final class FlippedChips: NSView {
    override var isFlipped: Bool { true }
}
