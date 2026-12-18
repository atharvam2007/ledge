import Foundation

public struct GoogleCalendarInfo: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var colorHex: String
    public var primary: Bool
    /// Checked in Google Calendar's own sidebar; the default for Ledge too.
    public var selectedInGoogle: Bool
}

public struct GoogleAccount: Codable, Equatable, Sendable {
    public var email: String
    public var calendars: [GoogleCalendarInfo]
    public var needsSignIn: Bool = false
}

/// Next-up events straight from the Google Calendar API (the calendars Notion
/// Calendar syncs), for any number of Google accounts, with per-calendar on/off.
///
/// Polls a 24-hour window: every 10 minutes, every 3 while an event starts within
/// 30 minutes, after wake and after settings change. The countdown itself is
/// computed locally, so polling never drives the UI. Each poll is one small
/// request per selected calendar, trimmed with `fields=`.
public final class GoogleCalendarSource: CalendarSource {
    public var onChange: (() -> Void)?
    /// Accounts, calendar lists, selection or status changed (for Settings).
    public var onAccountsChange: (() -> Void)?

    public let auth: GoogleAuth
    public private(set) var accounts: [GoogleAccount] { didSet { saveAccounts() } }
    public private(set) var lastError: String?
    public private(set) var lastSync: Date?
    public private(set) var isSigningIn = false

    private var cache: [NextUpEvent] = []
    private var pollWork: DispatchWorkItem?
    private var started = false
    private var generation = 0

    public init(auth: GoogleAuth = GoogleAuth()) {
        self.auth = auth
        if let data = UserDefaults.standard.data(forKey: "GoogleAccounts"),
           let saved = try? JSONDecoder().decode([GoogleAccount].self, from: data) {
            accounts = saved
        } else {
            accounts = []
        }
    }

    // MARK: CalendarSource

    public func start() {
        // Re-check every account on launch; a real sign-out gets marked again quickly.
        for i in accounts.indices { accounts[i].needsSignIn = false }
        started = true
        poll()
    }

    public func stop() {
        started = false
        pollWork?.cancel()
    }

    public func refresh() { if started { poll() } }

    public func events(from: Date, to: Date) -> [NextUpEvent] {
        cache.filter { $0.end > from && $0.start < to }
    }

    /// Plain-text status for the debug hook.
    public var debugSummary: String {
        var lines: [String] = []
        let f = DateFormatter()
        f.dateFormat = "EEE HH:mm"
        for a in accounts {
            let on = a.calendars.filter { isSelected(a.email, $0) }.map(\.name)
            lines.append("\(a.email): \(a.calendars.count) calendars, selected: \(on.joined(separator: ", "))\(a.needsSignIn ? " [needs sign-in]" : "")")
        }
        lines.append("lastSync: \(lastSync.map { f.string(from: $0) } ?? "never")  lastError: \(lastError ?? "none")")
        lines.append("cached events (7 days): \(cache.count)")
        for e in cache.sorted(by: { $0.start < $1.start }).prefix(5) {
            lines.append("  \(f.string(from: e.start))  \(e.title)  join=\(e.joinURL != nil)  notion=\(e.notionCalendarURL != nil)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Accounts and selection

    public func isSelected(_ email: String, _ calendar: GoogleCalendarInfo) -> Bool {
        let sel = UserDefaults.standard.dictionary(forKey: "GoogleCalendarSelection") as? [String: Bool] ?? [:]
        return sel[Self.key(email, calendar.id)] ?? (calendar.primary || calendar.selectedInGoogle)
    }

    public func setSelected(_ on: Bool, _ email: String, _ calendar: GoogleCalendarInfo) {
        var sel = UserDefaults.standard.dictionary(forKey: "GoogleCalendarSelection") as? [String: Bool] ?? [:]
        sel[Self.key(email, calendar.id)] = on
        UserDefaults.standard.set(sel, forKey: "GoogleCalendarSelection")
        onAccountsChange?()
        poll()
    }

    public func addAccount() {
        lastError = nil
        isSigningIn = true
        onAccountsChange?()
        auth.signIn { [weak self] result in
            guard let self else { return }
            self.isSigningIn = false
            switch result {
            case .failure(let e):
                if case GoogleError.cancelled = e {} else { self.lastError = e.localizedDescription }
                self.onAccountsChange?()
            case .success(let email):
                if let i = self.accounts.firstIndex(where: { $0.email == email }) {
                    self.accounts[i].needsSignIn = false
                } else {
                    self.accounts.append(GoogleAccount(email: email, calendars: []))
                }
                self.onAccountsChange?()
                self.loadCalendarList(email) { self.poll() }
            }
        }
    }

    public func cancelSignIn() { auth.cancelSignIn() }

    public func removeAccount(_ email: String) {
        auth.forget(email)
        accounts.removeAll { $0.email == email }
        var sel = UserDefaults.standard.dictionary(forKey: "GoogleCalendarSelection") as? [String: Bool] ?? [:]
        sel = sel.filter { !$0.key.hasPrefix(email + "\u{1}") }
        UserDefaults.standard.set(sel, forKey: "GoogleCalendarSelection")
        cache.removeAll()
        onAccountsChange?()
        onChange?()
        poll()
    }

    /// Re-reads every account's calendar list (names, colors, new calendars).
    public func reloadCalendarLists() {
        for a in accounts where !a.needsSignIn { loadCalendarList(a.email) {} }
    }

    private func loadCalendarList(_ email: String, then: @escaping () -> Void) {
        get(email, "users/me/calendarList",
            query: ["minAccessRole": "reader", "fields": "items(id,summary,summaryOverride,backgroundColor,primary,selected,hidden)"]) { [weak self] json in
            guard let self, let json, let items = json["items"] as? [[String: Any]] else { return then() }
            let cals = items.compactMap { item -> GoogleCalendarInfo? in
                guard let id = item["id"] as? String, (item["hidden"] as? Bool) != true else { return nil }
                return GoogleCalendarInfo(
                    id: id,
                    name: (item["summaryOverride"] as? String) ?? (item["summary"] as? String) ?? id,
                    colorHex: item["backgroundColor"] as? String ?? "#4285F4",
                    primary: item["primary"] as? Bool ?? false,
                    selectedInGoogle: item["selected"] as? Bool ?? false)
            }.sorted { ($0.primary ? 0 : 1, $0.name.lowercased()) < ($1.primary ? 0 : 1, $1.name.lowercased()) }
            if let i = self.accounts.firstIndex(where: { $0.email == email }), self.accounts[i].calendars != cals {
                self.accounts[i].calendars = cals
                self.onAccountsChange?()
            }
            then()
        }
    }

    // MARK: Polling

    private func poll() {
        guard started else { return }
        pollWork?.cancel()
        generation += 1
        let gen = generation
        let now = Date()
        let iso = ISO8601DateFormatter()
        // Today plus the next 6 days: the Calendar view can browse a week offline.
        let dayStart = Calendar.current.startOfDay(for: now)
        let timeMin = iso.string(from: dayStart)
        let timeMax = iso.string(from: Calendar.current.date(byAdding: .day, value: 7, to: dayStart)!)

        var jobs: [(String, GoogleCalendarInfo)] = []
        for a in accounts where !a.needsSignIn {
            for c in a.calendars where isSelected(a.email, c) { jobs.append((a.email, c)) }
        }
        // Accounts whose calendar list never loaded (e.g. offline at sign-in).
        for a in accounts where !a.needsSignIn && a.calendars.isEmpty {
            loadCalendarList(a.email) { [weak self] in
                if self?.accounts.first(where: { $0.email == a.email })?.calendars.isEmpty == false { self?.poll() }
            }
        }
        guard !jobs.isEmpty else {
            cache = []
            onChange?()
            return
        }

        var collected: [NextUpEvent] = []
        var failures = 0
        let group = DispatchGroup()
        for (email, cal) in jobs {
            group.enter()
            get(email, "calendars/\(Self.pathEscape(cal.id))/events", query: [
                "timeMin": timeMin, "timeMax": timeMax, "singleEvents": "true", "orderBy": "startTime",
                "maxResults": "250",
                "fields": "items(summary,start,end,location,description,hangoutLink,conferenceData(entryPoints(entryPointType,uri)),status,attendees(self,responseStatus),iCalUID,eventType)",
            ]) { json in
                if let items = json?["items"] as? [[String: Any]] {
                    collected += items.compactMap { Self.parse($0, account: email, calendar: cal) }
                } else {
                    failures += 1
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self, gen == self.generation else { return }
            if failures < jobs.count {
                self.cache = collected
                self.lastSync = Date()
                if failures == 0, self.lastError != nil { self.lastError = nil }
                self.onChange?()
            }
            self.onAccountsChange?()
            // Retry soon after a failure (e.g. no network right after wake).
            let soon = collected.contains { !$0.isAllDay && $0.start > now && $0.start.timeIntervalSince(now) < 30 * 60 }
            let delay: TimeInterval = failures == jobs.count ? 60 : (soon ? 180 : 600)
            self.schedulePoll(after: delay)
        }
    }

    private func schedulePoll(after seconds: TimeInterval) {
        pollWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.poll() }
        pollWork = work
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + seconds, execute: work)
    }

    // MARK: API

    private func get(_ email: String, _ path: String, query: [String: String],
                     retried: Bool = false, completion: @escaping ([String: Any]?) -> Void) {
        auth.accessToken(for: email) { [weak self] result in
            guard let self else { return completion(nil) }
            switch result {
            case .failure(let e):
                if case GoogleError.needsSignIn = e, let i = self.accounts.firstIndex(where: { $0.email == email }) {
                    self.accounts[i].needsSignIn = true
                }
                self.lastError = e.localizedDescription
                completion(nil)
            case .success(let token):
                var c = URLComponents(string: "https://www.googleapis.com/calendar/v3/" + path)!
                c.percentEncodedPath = "/calendar/v3/" + path
                c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
                var req = URLRequest(url: c.url!)
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                req.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
                URLSession.shared.dataTask(with: req) { data, response, error in
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    DispatchQueue.main.async {
                        if status == 401 && !retried {
                            self.auth.invalidate(email)
                            return self.get(email, path, query: query, retried: true, completion: completion)
                        }
                        if status != 200 {
                            let msg = ((json?["error"] as? [String: Any])?["message"] as? String) ?? error?.localizedDescription ?? "HTTP \(status)"
                            self.lastError = "\(email): \(msg)"
                            return completion(nil)
                        }
                        completion(json)
                    }
                }.resume()
            }
        }
    }

    static func parse(_ item: [String: Any], account: String, calendar: GoogleCalendarInfo) -> NextUpEvent? {
        guard (item["status"] as? String) != "cancelled",
              !["workingLocation", "outOfOffice", "birthday"].contains(item["eventType"] as? String ?? ""),
              let startObj = item["start"] as? [String: Any], let endObj = item["end"] as? [String: Any]
        else { return nil }
        let start: Date, end: Date, allDay: Bool
        if let s = date(startObj["dateTime"]), let e = date(endObj["dateTime"]) {
            (start, end, allDay) = (s, e, false)
        } else if let s = day(startObj["date"]), let e = day(endObj["date"]) {   // all-day; end date is exclusive
            (start, end, allDay) = (s, e, true)
        } else {
            return nil
        }
        let attendees = item["attendees"] as? [[String: Any]] ?? []
        if attendees.contains(where: { ($0["self"] as? Bool) == true && ($0["responseStatus"] as? String) == "declined" }) {
            return nil
        }
        let title = (item["summary"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled event"
        let location = item["location"] as? String
        let video = ((item["conferenceData"] as? [String: Any])?["entryPoints"] as? [[String: Any]])?
            .first { ($0["entryPointType"] as? String) == "video" }?["uri"] as? String
        let join = MeetingLinks.find(in: [video, item["hangoutLink"] as? String, location, item["description"] as? String])
        let notion = (item["iCalUID"] as? String).flatMap {
            NotionCalendarLink.url(account: account, iCalUID: $0, start: start, end: end, title: title)
        }
        return NextUpEvent(title: title, start: start, end: end, location: location, joinURL: join,
                           notionCalendarURL: notion, color: rgb(calendar.colorHex),
                           isAllDay: allDay, calendarName: calendar.name)
    }

    private static func date(_ value: Any?) -> Date? {
        guard let s = value as? String else { return nil }
        let f = ISO8601DateFormatter()
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    /// "2026-12-17" as local midnight.
    private static func day(_ value: Any?) -> Date? {
        guard let s = value as? String else { return nil }
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: s)
    }

    public static func rgb(_ hex: String) -> [Double] {
        let h = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return [0.26, 0.52, 0.96] }
        return [Double((v >> 16) & 0xFF) / 255, Double((v >> 8) & 0xFF) / 255, Double(v & 0xFF) / 255]
    }

    private static func key(_ email: String, _ id: String) -> String { email + "\u{1}" + id }

    private static func pathEscape(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func saveAccounts() {
        if let data = try? JSONEncoder().encode(accounts) { UserDefaults.standard.set(data, forKey: "GoogleAccounts") }
    }
}
