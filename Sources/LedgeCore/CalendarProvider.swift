import EventKit
import Foundation

/// The next calendar event worth showing.
public struct NextUpEvent: Equatable, Sendable {
    public var title: String
    public var start: Date
    public var end: Date
    public var location: String?
    /// Zoom / Meet / Teams link (Zoom converted to zoommtg:// so it opens the app).
    public var joinURL: URL?
    /// Opens this event in Notion Calendar (cron://showEvent…), or nil if the account is unknown.
    public var notionCalendarURL: URL?
    /// Calendar color as sRGB components.
    public var color: [Double]
    public var isAllDay: Bool
    public var calendarName: String

    public init(title: String, start: Date, end: Date, location: String?, joinURL: URL?,
                notionCalendarURL: URL?, color: [Double], isAllDay: Bool = false, calendarName: String = "") {
        self.isAllDay = isAllDay
        self.calendarName = calendarName
        self.title = title
        self.start = start
        self.end = end
        self.location = location
        self.joinURL = joinURL
        self.notionCalendarURL = notionCalendarURL
        self.color = color
    }

    public func minutesUntilStart(at now: Date = Date()) -> Int {
        Int((start.timeIntervalSince(now) / 60).rounded(.up))
    }

    public func hasStarted(at now: Date = Date()) -> Bool { now >= start }
    public func hasEnded(at now: Date = Date()) -> Bool { now >= end }
}

/// A place calendar events come from (Google, macOS Calendar, ...).
/// Sources keep their own cache; `events(from:to:)` must be cheap.
public protocol CalendarSource: AnyObject {
    /// Called on the main queue whenever cached events changed.
    var onChange: (() -> Void)? { get set }
    func start()
    func stop()
    /// Ask for fresh data (after wake from sleep, settings changes...).
    func refresh()
    /// Events overlapping [from, to], including all-day ones; already filtered
    /// (no cancelled or declined events).
    func events(from: Date, to: Date) -> [NextUpEvent]
}

/// Picks the next event worth showing from all sources and decides when to
/// look again. Event-driven: wakes when a source changes, on one wall-clock
/// deadline (the next lead-time start, or each minute while an event is
/// imminent), and on `refresh()`.
public final class CalendarProvider: ActivityProvider {
    public var onUpdate: (([Activity]) -> Void)?
    /// The event inside the lead window (drives the collapsed countdown).
    public var onNextUp: ((NextUpEvent?) -> Void)?
    public private(set) var nextUp: NextUpEvent?
    /// The next timed event that has not ended, however far ahead (up to a week).
    public var onUpcoming: ((NextUpEvent?) -> Void)?
    public private(set) var upcoming: NextUpEvent?
    /// Any source's events changed (refresh day lists).
    public var onEventsChanged: (() -> Void)?
    public private(set) var sources: [CalendarSource] = []

    /// Show this long before an event starts (Settings: "Show next event in the notch").
    /// Stored as minutes in UserDefaults "NextUpLeadMinutes"; default 10.
    public var leadTime: TimeInterval {
        get {
            let m = UserDefaults.standard.integer(forKey: "NextUpLeadMinutes")
            return TimeInterval(m > 0 ? m : 10) * 60
        }
        set {
            UserDefaults.standard.set(Int(newValue / 60), forKey: "NextUpLeadMinutes")
            reschedule()
        }
    }
    /// Keep showing this long after it starts ("now", with Join).
    public var graceAfterStart: TimeInterval = 5 * 60

    private var wake: DispatchWorkItem?
    private var started = false

    public init() {}

    public func add(_ source: CalendarSource) {
        guard !sources.contains(where: { $0 === source }) else { return }
        source.onChange = { [weak self] in
            self?.reschedule()
            self?.onEventsChanged?()
        }
        sources.append(source)
        if started { source.start() }
        reschedule()
    }

    public func remove(_ source: CalendarSource) {
        source.stop()
        source.onChange = nil
        sources.removeAll { $0 === source }
        reschedule()
    }

    public func start() {
        started = true
        sources.forEach { $0.start() }
        reschedule()
    }

    public func stop() {
        started = false
        wake?.cancel()
        sources.forEach { $0.stop() }
    }

    public func refresh() {
        sources.forEach { $0.refresh() }
        reschedule()
    }

    /// Every event on the given local day: all-day first, then by start time.
    public func events(on day: Date) -> [NextUpEvent] {
        let cal = Calendar.current
        let start = cal.startOfDay(for: day)
        let end = cal.date(byAdding: .day, value: 1, to: start)!
        return Self.dedupe(sources.flatMap { $0.events(from: start, to: end) })
            .filter { $0.end > start && $0.start < end }
            .sorted { a, b in
                if a.isAllDay != b.isAllDay { return a.isAllDay }
                return a.start != b.start ? a.start < b.start : a.title < b.title
            }
    }

    private static func dedupe(_ events: [NextUpEvent]) -> [NextUpEvent] {
        var seen = Set<String>()   // same event in two calendars
        return events.filter { seen.insert("\($0.title)|\($0.start.timeIntervalSince1970)").inserted }
    }

    public func reschedule() {
        let now = Date()
        let timed = Self.dedupe(sources.flatMap { $0.events(from: now.addingTimeInterval(-6 * 3600), to: now.addingTimeInterval(7 * 86400)) })
            .filter { !$0.isAllDay }
            .sorted { $0.start < $1.start }

        let up = timed.first { !$0.hasEnded(at: now) }
        if up != upcoming {
            upcoming = up
            onUpcoming?(up)
        }

        let candidates = timed.filter { $0.start.addingTimeInterval(graceAfterStart) > now && $0.start < now.addingTimeInterval(max(leadTime, 24 * 3600)) }

        guard let event = candidates.first else {
            publish(nil)
            schedule(at: now.addingTimeInterval(6 * 3600))
            return
        }
        let showFrom = event.start.addingTimeInterval(-leadTime)
        let showUntil = event.start.addingTimeInterval(graceAfterStart)
        if now >= showFrom {
            publish(event)
            let untilStart = event.start.timeIntervalSince(now)
            if untilStart > 0 {
                // The countdown shows whole hours beyond 3 h, so wake hourly there.
                let step: TimeInterval = untilStart > 3 * 3600 ? 3600 : 60
                let toBoundary = untilStart - floor((untilStart - 0.001) / step) * step
                schedule(at: now.addingTimeInterval(max(toBoundary, 1)))
            } else {
                schedule(at: showUntil)
            }
        } else {
            publish(nil)
            schedule(at: showFrom)
        }
    }

    private func schedule(at proposed: Date) {
        var date = proposed
        if let up = upcoming {
            // Re-check when the upcoming event starts or ends (the expanded "Next" row changes).
            for t in [up.start, up.end] where t > Date() { date = min(date, t) }
        }
        wake?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reschedule() }
        wake = work
        // Wall-clock deadline so it fires correctly after the Mac sleeps.
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(date.timeIntervalSinceNow, 0.5), execute: work)
    }

    private func publish(_ event: NextUpEvent?) {
        // Re-sent each scheduled refresh (once a minute while imminent) so the countdown updates.
        let changed = event != nextUp
        nextUp = event
        if changed || event != nil { onNextUp?(event) }
        if let event {
            onUpdate?([Activity(id: "next-up", kind: .nextUp, priority: 2, title: event.title)])
        } else {
            onUpdate?([])
        }
    }
}

// MARK: - Shared event helpers

public enum MeetingLinks {
    private static let patterns: [NSRegularExpression] = [
        #"https?://[\w.-]*zoom\.us/(?:j|my|w|s)/[^\s<>"')]+"#,
        #"https?://meet\.google\.com/[a-z0-9\-]+"#,
        #"https?://teams\.microsoft\.com/l/meetup-join/[^\s<>"')]+"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// First Zoom / Meet / Teams link in the given texts (Zoom converted to open the app).
    public static func find(in texts: [String?]) -> URL? {
        for text in texts.compactMap({ $0 }) {
            let range = NSRange(text.startIndex..., in: text)
            for re in patterns {
                if let m = re.firstMatch(in: text, range: range), let r = Range(m.range, in: text),
                   let url = URL(string: String(text[r])) {
                    return appURL(for: url)
                }
            }
        }
        return nil
    }

    /// https://x.zoom.us/j/123?pwd=abc  ->  zoommtg://zoom.us/join?action=join&confno=123&pwd=abc
    public static func appURL(for url: URL) -> URL {
        guard url.host?.hasSuffix("zoom.us") == true,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.path.hasPrefix("/j/") else { return url }
        let id = comps.path.dropFirst(3).prefix { $0.isNumber }
        guard !id.isEmpty else { return url }
        var out = URLComponents()
        out.scheme = "zoommtg"
        out.host = "zoom.us"
        out.path = "/join"
        var items = [URLQueryItem(name: "action", value: "join"), URLQueryItem(name: "confno", value: String(id))]
        if let pwd = comps.queryItems?.first(where: { $0.name == "pwd" })?.value {
            items.append(URLQueryItem(name: "pwd", value: pwd))
        }
        out.queryItems = items
        return out.url ?? url
    }
}

public enum NotionCalendarLink {
    /// Notion Calendar local API: cron://showEvent?accountEmail=&iCalUID=&startDate=&endDate=&title=&ref=
    public static func url(account: String, iCalUID: String, start: Date, end: Date, title: String?) -> URL? {
        guard account.contains("@"), !iCalUID.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        iso.timeZone = TimeZone(identifier: "UTC")
        var c = URLComponents()
        c.scheme = "cron"
        c.host = "showEvent"
        c.queryItems = [
            URLQueryItem(name: "accountEmail", value: account),
            URLQueryItem(name: "iCalUID", value: iCalUID),
            URLQueryItem(name: "startDate", value: iso.string(from: start)),
            URLQueryItem(name: "endDate", value: iso.string(from: end)),
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "ref", value: "local.ledge"),
        ]
        return c.url
    }
}

// MARK: - macOS Calendar (EventKit)

/// Events from the accounts added to macOS (System Settings > Internet Accounts).
/// Optional; off by default.
public final class EventKitSource: CalendarSource {
    public var onChange: (() -> Void)?
    public private(set) var accessGranted = false
    private let store = EKEventStore()
    private var observer: NSObjectProtocol?

    public init() {}

    public func start() {
        store.requestFullAccessToEvents { [weak self] granted, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.accessGranted = granted
                if let error { NSLog("Ledge: calendar access error: \(error)") }
                guard granted else { return }
                self.observer = NotificationCenter.default.addObserver(
                    forName: .EKEventStoreChanged, object: self.store, queue: .main
                ) { [weak self] _ in self?.onChange?() }
                self.onChange?()
            }
        }
    }

    public func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    public func refresh() { onChange?() }

    public func events(from: Date, to: Date) -> [NextUpEvent] {
        guard accessGranted else { return [] }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: nil)
        return store.events(matching: predicate)
            .filter { e in
                e.status != .canceled
                    && !(e.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false)
            }
            .map(Self.makeNextUp)
    }

    private static func makeNextUp(_ e: EKEvent) -> NextUpEvent {
        var color: [Double] = [0.4, 0.6, 1.0]
        if let cg = e.calendar?.cgColor,
           let srgb = cg.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
           let c = srgb.components, c.count >= 3 {
            color = [Double(c[0]), Double(c[1]), Double(c[2])]
        }
        var notion: URL?
        if let account = e.calendar?.source?.title, let uid = e.calendarItemExternalIdentifier {
            notion = NotionCalendarLink.url(account: account, iCalUID: uid, start: e.startDate, end: e.endDate, title: e.title)
        }
        return NextUpEvent(
            title: e.title?.isEmpty == false ? e.title! : "Untitled event",
            start: e.startDate, end: e.endDate, location: e.location,
            joinURL: MeetingLinks.find(in: [e.url?.absoluteString, e.location, e.notes]),
            notionCalendarURL: notion, color: color, isAllDay: e.isAllDay,
            calendarName: e.calendar?.title ?? "")
    }
}
