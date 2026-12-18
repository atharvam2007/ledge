import AppKit
import LedgeCore
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: NotchPanel?
    /// The notch island (menu bar measurement, full screen hiding apply to it).
    private var island: IslandView?
    /// All islands; shared state goes here.
    private let islands = IslandGroup()
    /// Islands on displays without a notch, keyed by display ID.
    private var extraIslands: [CGDirectDisplayID: (panel: NotchPanel, island: IslandView)] = [:]
    private var geometry: NotchGeometry?
    private let coordinator = ActivityCoordinator()
    private let inspector = MenuBarInspector()
    private var media: MediaProvider?
    private let calendar = CalendarProvider()
    private let google = GoogleCalendarSource()
    private var eventKit: EventKitSource?
    private var settings: SettingsWindowController?
    private let focus = FocusTimerProvider()
    private let system = SystemMonitor()
    private let levels = LevelMonitor()
    private let privacyMonitor = PrivacyMonitor()
    private let clipboard = ClipboardHistory()
    private let claudeAlerts = ClaudeCodeAlerts()
    private var measureRetries = 0

    /// Debug overrides (testing without real events or a tight menu bar).
    private var spaceOverride: SideSpace?
    private var debugNextUp: NextUpEvent?

    private static let lockdownBundleID = "com.Respondus.LockDownBrowser"
    private static let notionCalendarBundleID = "com.cron.electron"

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let geometry = NotchGeometry.current() else {
            NSLog("Ledge: no screen found")
            return
        }
        self.geometry = geometry

        let panel = NotchPanel()
        let island = IslandView(geometry: geometry)
        panel.contentView = island
        self.panel = panel
        self.island = island

        wireIsland(island)
        islands.add(island)
        wireProviders()

        island.settle()
        syncExtraDisplays()
        updateLockdownVisibility()

        inspector.requestAccessibilityIfNeeded()
        remeasure(readRight: true)
        startEdgeTimer()
        observeSystem()
    }

    func applicationWillTerminate(_ notification: Notification) {
        media?.stop()
        calendar.stop()
        focus.stop()
    }

    // MARK: Wiring

    private func wireIsland(_ island: IslandView) {
        island.isLoginItemEnabled = { SMAppService.mainApp.status == .enabled }
        island.onToggleLoginItem = { Self.toggleLoginItem() }
        island.onOpenSettings = { [weak self] in MainActor.assumeIsolated { self?.openSettings() } }
        island.onFocusCommand = { [weak self] cmd in self?.focus.handle(cmd) }
        island.onJoin = { url in NSWorkspace.shared.open(url) }
        island.onTrayAdd = { urls in TrayStore.shared.add(urls) }
        island.onOpenNextUp = { [weak self] event in self?.openInNotionCalendar(event) }
        island.onMediaCommand = { [weak self] cmd in self?.media?.send(cmd) }
        island.eventsForDay = { [weak self] day in self?.calendar.events(on: day) ?? [] }
        island.onExpand = { [weak self] in self?.system.refreshDevices() }
        island.clipboardView.onCopy = { [weak self] item in self?.clipboard.copy(item) }
        island.clipboardView.onRemove = { [weak self] item in self?.clipboard.remove(item) }
        island.clipboardView.onClear = { [weak self] in self?.clipboard.clear() }
    }

    // MARK: Extra displays

    /// One island per display without a notch, at the top centre. Called at launch
    /// and whenever displays change.
    private func syncExtraDisplays() {
        let notchScreen = geometry?.screen
        var wanted: [CGDirectDisplayID: NSScreen] = [:]
        for s in NSScreen.screens where s != notchScreen {
            if let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                wanted[id] = s
            }
        }
        for (id, entry) in extraIslands where wanted[id] == nil {
            islands.remove(entry.island)
            entry.panel.orderOut(nil)
            extraIslands[id] = nil
        }
        for (id, screen) in wanted {
            let g = NotchGeometry.virtual(on: screen)
            if let entry = extraIslands[id] {
                let old = entry.island.geometry
                if old.notchSize != g.notchSize || old.screen.frame != g.screen.frame { entry.island.geometry = g }
                continue
            }
            let panel = NotchPanel()
            let island = IslandView(geometry: g)
            panel.contentView = island
            wireIsland(island)
            islands.add(island)
            island.settle()
            extraIslands[id] = (panel, island)
            updateLockdownVisibility()
        }
    }

    private func updateGlanceable() {
        var kinds = Set(coordinator.all.filter { $0.glanceable }.map { $0.kind })
        if debugNextUp != nil { kinds.insert(.nextUp) }
        islands.glanceableKinds = kinds
    }

    // MARK: Settings

    private static func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("Ledge: login item change failed: \(error)")
        }
    }

    private func setUseMacCalendar(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "UseMacCalendar")
        if on, eventKit == nil {
            let source = EventKitSource()
            eventKit = source
            calendar.add(source)
        } else if !on, let source = eventKit {
            calendar.remove(source)
            eventKit = nil
        }
    }

    @MainActor private func openSettings() {
        if settings == nil {
            let controller = SettingsWindowController(
                google: google,
                useMacCalendar: { UserDefaults.standard.bool(forKey: "UseMacCalendar") },
                setUseMacCalendar: { [weak self] on in self?.setUseMacCalendar(on) },
                isLoginItemEnabled: { SMAppService.mainApp.status == .enabled },
                toggleLoginItem: { Self.toggleLoginItem() })
            controller.onSystemToggle = { [weak self] key, on in
                UserDefaults.standard.set(on, forKey: key)
                if key == "SysDownloads" { self?.system.setWatchDownloads(on) }
                if key == "SysClipboard" {
                    self?.clipboard.enabled = on
                    self?.islands.clipboardEnabled = on
                }
                if key == "SysReplaceHUD" { self?.levels.interceptKeys = on }
                if key == "ClaudeAlerts" { ClaudeCodeAlerts.setInstalled(on) }
            }
            controller.onLeadChange = { [weak self] minutes in
                self?.calendar.leadTime = TimeInterval(minutes * 60)
            }
            controller.onClose = { [weak self] in
                // Release the window entirely; it is rebuilt on the next open.
                DispatchQueue.main.async { self?.settings = nil }
            }
            settings = controller
        }
        settings?.show()
    }

    private func wireProviders() {
        TrayStore.shared.onChange = { [weak self] items in self?.islands.showTray(items) }
        coordinator.onTopChange = { [weak self] top in
            guard let self else { return }
            if self.debugNextUp == nil { self.islands.topKind = top?.kind }
        }
        coordinator.onChange = { [weak self] _ in self?.updateGlanceable() }

        if let res = Bundle.main.resourcePath {
            let media = MediaProvider(scriptPath: res + "/ledge-media.pl",
                                      libraryPath: res + "/libledgemedia.dylib")
            media.onNowPlaying = { [weak self] np in
                guard let self else { return }
                self.islands.nowPlaying = np
            }
            self.media = media
            coordinator.add(media)
        }

        calendar.onNextUp = { [weak self] event in
            guard let self, self.debugNextUp == nil else { return }
            self.islands.nextUp = event
        }
        calendar.onUpcoming = { [weak self] event in self?.islands.upcoming = event }
        calendar.onEventsChanged = { [weak self] in self?.islands.calendarDataChanged() }
        calendar.add(google)
        if UserDefaults.standard.bool(forKey: "UseMacCalendar") { setUseMacCalendar(true) }
        coordinator.add(calendar)

        focus.onState = { [weak self] state in self?.islands.focus = state }
        focus.onFinished = { [weak self] in
            NSSound(named: "Glass")?.play()
            self?.islands.flash(symbol: "checkmark.circle.fill", text: "Focus done", tint: .systemGreen)
        }
        coordinator.add(focus)
        wireSystem()
        wireExtras()
    }

    // MARK: Levels, privacy, clipboard, Claude Code

    private func wireExtras() {
        levels.interceptKeys = Self.pref("SysReplaceHUD", default: true)
        levels.onChange = { [weak self] level in
            guard let island = self?.islands, Self.pref("SysLevels", default: true) else { return }
            switch level {
            case .volume(let v, let muted):
                let sym = muted || v == 0 ? "speaker.slash.fill" : v < 0.34 ? "speaker.wave.1.fill" : v < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
                island.flash(symbol: sym, text: "", tint: muted ? NSColor(white: 1, alpha: 0.35) : .white, seconds: 1.5, level: muted ? 0 : v)
            case .brightness(let b):
                island.flash(symbol: b < 0.5 ? "sun.min.fill" : "sun.max.fill", text: "", tint: .white, seconds: 1.5, level: b)
            }
        }
        levels.start()

        privacyMonitor.ignoreOwnCamera = { [weak self] in self?.islands.isMirrorActive ?? false }
        privacyMonitor.onChange = { [weak self] old, new in
            guard let island = self?.islands else { return }
            island.privacy = new
            guard Self.pref("SysPrivacy", default: true) else { return }
            if new.cameraOn && !old.cameraOn {
                island.flash(symbol: "video.fill", text: "Camera on", tint: .systemGreen, seconds: 2.5)
            } else if new.micOn && (!old.micOn || new.micApps != old.micApps), !new.micApps.isEmpty || !old.micOn {
                let who = new.micApps.first.map { "\($0) · mic on" } ?? "Mic on"
                island.flash(symbol: "mic.fill", text: who, tint: .systemOrange, seconds: 2.5)
            }
        }
        privacyMonitor.start()

        clipboard.enabled = Self.pref("SysClipboard", default: true)
        islands.clipboardEnabled = clipboard.enabled
        islands.showClipboard(clipboard.items)
        clipboard.onChange = { [weak self] items in self?.islands.showClipboard(items) }
        clipboard.start()

        claudeAlerts.onAlert = { [weak self] a in self?.showClaudeAlert(a) }
        claudeAlerts.start()

        // Accessibility may be granted while Ledge runs: pick up the key tap then.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.accessibility.api"),
                                                            object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.levels.retryTap() }
        }
    }

    private func showClaudeAlert(_ a: ClaudeCodeAlerts.Alert) {
        let island = islands
        guard Self.pref("ClaudeAlerts", default: false) else { return }
        // You're already looking at it.
        if let b = a.sourceBundleID, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == b { return }
        let open: (() -> Void)? = a.sourceBundleID.flatMap { id in
            { if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            } }
        }
        let project = a.project.count > 16 ? String(a.project.prefix(15)) + "…" : a.project
        switch a.kind {
        case .finished:
            island.flash(symbol: "checkmark.circle.fill", text: "Done · \(project)", tint: .systemGreen, seconds: 5, action: open)
        case .needsYou:
            let text = a.message.localizedCaseInsensitiveContains("permission") ? "Approve · \(project)" : "Waiting · \(project)"
            island.flash(symbol: "exclamationmark.bubble.fill", text: text, tint: .systemOrange, seconds: 8, action: open)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Opening Ledge again (Spotlight, Launchpad, Finder) shows Settings.
        MainActor.assumeIsolated { openSettings() }
        return false
    }

    // MARK: System activities

    private static func pref(_ key: String, default value: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) == nil ? value : UserDefaults.standard.bool(forKey: key)
    }

    private func wireSystem() {
        system.onPowerChange = { [weak self] p in self?.islands.power = p }
        system.onDevicesChange = { [weak self] d in self?.islands.devices = d }
        system.onEvent = { [weak self] e in self?.handleSystemEvent(e) }
        system.start()
        system.setWatchDownloads(Self.pref("SysDownloads", default: false))
    }

    private func handleSystemEvent(_ e: SystemEvent) {
        let island = islands
        let showPower = Self.pref("SysPower", default: true)
        let showDevices = Self.pref("SysDevices", default: true)
        switch e {
        case .pluggedIn(let p) where showPower:
            island.flash(symbol: "bolt.fill", text: "Charging · \(p.percent)%", tint: .systemGreen, seconds: 3)
        case .unplugged(let p) where showPower:
            island.flash(symbol: "battery.75percent", text: "On battery · \(p.percent)%", tint: .white, seconds: 2.5)
        case .lowBattery(let pct) where showPower:
            island.flash(symbol: "battery.25percent", text: "Low battery · \(pct)%", tint: .systemRed, seconds: 5)
        case .fullyCharged where showPower:
            island.flash(symbol: "battery.100percent.bolt", text: "Fully charged", tint: .systemGreen, seconds: 3)
        case .lowPowerMode(let on) where showPower:
            island.flash(symbol: "leaf.fill", text: on ? "Low Power Mode on" : "Low Power Mode off",
                         tint: on ? .systemYellow : .white, seconds: 2.5)
        case .deviceConnected(let d) where showDevices:
            let name = IslandView.shortName(d.name)
            let text = d.batteryText.map { "\(name) · \($0)" } ?? name
            island.flash(symbol: IslandView.deviceSymbol(d.kind), text: text,
                         tint: (d.lowestLevel ?? 100) <= 20 ? .systemRed : .white, seconds: 4)
        case .deviceDisconnected(let d) where showDevices:
            island.flash(symbol: IslandView.deviceSymbol(d.kind), text: "Disconnected",
                         tint: NSColor(white: 1, alpha: 0.5), seconds: 2)
        case .downloadFinished:
            island.flash(symbol: "arrow.down.circle.fill", text: "Download done", tint: .systemBlue, seconds: 3)
        default:
            break
        }
    }

    private func observeSystem() {
        let ws = NSWorkspace.shared.notificationCenter

        // Frontmost app changed: its menus and full-screen state may differ.
        ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.remeasure()
                self?.updateFullScreen()
            }
        }
        ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateFullScreen()
            }
        }
        // LockDown Browser: hide Ledge completely while it runs.
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated { self?.appsChanged() }
                guard app?.bundleIdentifier == Self.lockdownBundleID else { return }
                MainActor.assumeIsolated { self?.updateLockdownVisibility() }
            }
        }
        // After sleep, calendar deadlines and the countdown need a fresh look.
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.calendar.refresh() }
        }

        // Displays added/removed, resolution changes: re-find the notch.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let g = NotchGeometry.current() else { return }
                self.geometry = g
                self.island?.geometry = g
                self.syncExtraDisplays()
                self.remeasure(readRight: true)
            }
        }

        // Debug hook for testing without a mouse; off unless enabled with
        //   defaults write local.ledge DebugHooks -bool YES
        // (any app could post to it, so it must not be on for everyone).
        guard UserDefaults.standard.bool(forKey: "DebugHooks") else { return }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("local.ledge.debug"), object: nil, queue: .main
        ) { [weak self] note in
            let command = note.object as? String
            MainActor.assumeIsolated { self?.handleDebug(command) }
        }
    }

    // MARK: Menu bar, full screen, LockDown

    /// Status items change when apps launch or quit; wait for a burst to settle
    /// (a launching app adds its item a moment later), then re-read them once.
    private var appsChangedWork: DispatchWorkItem?
    private func appsChanged() {
        inspector.appsChanged()
        appsChangedWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.remeasure(readRight: true) }
        }
        appsChangedWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// Status items change on their own (a countdown's text, an app adding an
    /// icon), so while any island has something to show they're re-read every few
    /// seconds; when nothing wants ears, nothing runs.
    private var edgeTimer: Timer?
    private var edgeTicks = 0
    private func startEdgeTimer() {
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.spaceOverride == nil,
                      self.islandTargets.contains(where: { $0.wantsEars }) else { return }
                self.edgeTicks += 1
                // Once a minute, also look for apps that added a status item.
                if self.edgeTicks % 20 == 0 { self.inspector.forgetStatusOwners() }
                self.syncExtraDisplays()   // picks up a menu bar height change there
                self.remeasure(readLeft: false, readRight: true)
            }
        }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        edgeTimer = t
    }

    /// The notch island first, then one per extra display.
    private var islandTargets: [IslandView] {
        [island].compactMap { $0 } + extraIslands.values.map(\.island)
    }

    private func remeasure(readLeft: Bool = true, readRight: Bool = false) {
        let targets = islandTargets
        if let spaceOverride {
            targets.forEach { $0.sideSpace = spaceOverride }
            return
        }
        inspector.measure(targets.map(\.geometry), readLeft: readLeft, readRight: readRight) { [weak self] spaces in
            guard let self, self.spaceOverride == nil else { return }
            for (island, space) in zip(targets, spaces) where island.sideSpace != space {
                island.sideSpace = space
            }
            // A busy app (or Accessibility right after launch) may not have answered:
            // try again a few times, a little later each time.
            if self.inspector.leftUnknown || self.inspector.rightUnknown, self.measureRetries < 4 {
                self.measureRetries += 1
                let right = self.inspector.rightUnknown
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8 * Double(self.measureRetries)) { [weak self] in
                    MainActor.assumeIsolated { self?.remeasure(readRight: right) }
                }
            } else {
                self.measureRetries = 0
            }
        }
    }

    /// Full screen = the frontmost app has a normal-level window covering the notch screen.
    private func updateFullScreen() {
        guard let geometry, let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        let screen = geometry.screen.frame
        let mainHeight = NSScreen.screens.first?.frame.height ?? screen.height
        let cgTop = mainHeight - screen.maxY
        var full = false
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == front && (w[kCGWindowLayer as String] as? Int) == 0 {
                guard let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
                if abs((b["X"] ?? -1) - screen.minX) < 1, abs((b["Y"] ?? -1) - cgTop) < 1,
                   abs((b["Width"] ?? 0) - screen.width) < 1, abs((b["Height"] ?? 0) - screen.height) < 1 {
                    full = true
                    break
                }
            }
        }
        island?.suppressCollapsed = full
    }

    private func updateLockdownVisibility() {
        let running = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == Self.lockdownBundleID }
        let panels = [panel].compactMap { $0 } + extraIslands.values.map(\.panel)
        for p in panels {
            if running { p.orderOut(nil) } else { p.orderFrontRegardless() }
        }
    }

    // MARK: Notion Calendar

    private func openInNotionCalendar(_ event: NextUpEvent) {
        if let url = event.notionCalendarURL, NSWorkspace.shared.open(url) { return }
        // Unknown account: just bring Notion Calendar forward.
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.notionCalendarBundleID) {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    // MARK: Debug

    /// Commands: expand, rest, space:<left>:<right>, space:auto, nextup:demo, nextup:clear,
    /// focus:<minutes>, focus:stop, flash
    private func handleDebug(_ command: String?) {
        guard let island, let command else { return }
        switch command {
        case "expand":
            island.transition(to: .expanded)
        case "rest":
            island.rest()
        case "space:auto":
            spaceOverride = nil
            remeasure()
        case "nextup:demo":
            let start = Date().addingTimeInterval(8 * 60 + 30)
            let demo = NextUpEvent(title: "EECS 280 Lecture", start: start, end: start.addingTimeInterval(80 * 60),
                                   location: "1670 BBB", joinURL: URL(string: "https://zoom.us/j/123456789"),
                                   notionCalendarURL: nil, color: [0.35, 0.55, 1.0])
            debugNextUp = demo; updateGlanceable()
            islands.nextUp = demo
            islands.topKind = .nextUp
        case "nextup:clear":
            debugNextUp = nil; updateGlanceable()
            islands.nextUp = calendar.nextUp
            islands.topKind = coordinator.top?.kind
        case "focus:stop":
            focus.handle(.stop)
        case "sys:charge":
            if let p = system.power { handleSystemEvent(.pluggedIn(p)) }
        case "sys:low":
            handleSystemEvent(.lowBattery(10))
        case "sys:airpods":
            handleSystemEvent(.deviceConnected(ConnectedDevice(id: "demo", name: "Atharva’s AirPods Pro", kind: .airpods,
                                                               battery: nil, left: 82, right: 80, caseLevel: 41)))
        case "sys:devices":
            islands.devices = [ConnectedDevice(id: "demo", name: "Atharva’s AirPods Pro", kind: .airpods,
                                              battery: nil, left: 82, right: 80, caseLevel: 41),
                              ConnectedDevice(id: "demo2", name: "Magic Keyboard", kind: .keyboard,
                                              battery: 15, left: nil, right: nil, caseLevel: nil)]
        case "sys:clear":
            islands.devices = system.devices
        case "sys:volume":
            levels.onChange?(.volume(0.62, muted: false))
        case "sys:bright":
            levels.onChange?(.brightness(0.4))
        case "sys:mic":
            var s = PrivacyMonitor.State(); s.micOn = true; s.micApps = ["zoom.us"]
            privacyMonitor.onChange?(PrivacyMonitor.State(), s)
        case "sys:privacy-off":
            islands.privacy = privacyMonitor.state
        case "claude:demo":
            showClaudeAlert(.init(kind: .finished, project: "Ledge", message: "", sourceBundleID: "com.apple.Terminal"))
        case "claude:install":
            UserDefaults.standard.set(true, forKey: "ClaudeAlerts")
            ClaudeCodeAlerts.setInstalled(true)
        case "mode:clipboard":
            island.setPanelMode(.clipboard)
        case "sys:download":
            handleSystemEvent(.downloadFinished("demo.pdf"))
        case "lead:60":
            calendar.leadTime = 3600
        case "lead:10":
            calendar.leadTime = 600
        case "day:next":
            island.debugChangeDay(1)
        case "mode:calendar":
            island.setPanelMode(.calendar)
        case "mode:now":
            island.setPanelMode(.now)
        case "mode:notes":
            island.setPanelMode(.notes)
        case "mode:tray":
            island.setPanelMode(.tray)
        case "mode:mirror":
            island.setPanelMode(.mirror)
        case "tray:demo":
            TrayStore.shared.add([URL(fileURLWithPath: "/System/Library/Desktop Pictures"),
                                  URL(fileURLWithPath: Bundle.main.bundlePath + "/Contents/Info.plist")])
        case "settings":
            MainActor.assumeIsolated { openSettings() }
        case "calendar":
            let next = calendar.nextUp.map { "\($0.title) at \($0.start)" } ?? "none"
            try? (google.debugSummary + "\nnotch next-up: " + next).write(toFile: NSTemporaryDirectory() + "ledge-calendar.txt", atomically: true, encoding: .utf8)
        case "extras":
            inspector.dumpExtras { text in
                try? text.write(toFile: NSTemporaryDirectory() + "ledge-extras.txt", atomically: true, encoding: .utf8)
            }
        case "report":
            try? inspector.lastReport.write(toFile: NSTemporaryDirectory() + "ledge-report.txt", atomically: true, encoding: .utf8)
        case "flash":
            island.flash(symbol: "checkmark.circle.fill", text: "Focus done", tint: .systemGreen)
        default:
            if command.hasPrefix("space:") {
                let parts = command.split(separator: ":").compactMap { Double($0) }
                if parts.count == 2 {
                    spaceOverride = SideSpace(left: parts[0], right: parts[1])
                    remeasure()
                }
            } else if command.hasPrefix("focus:"), let m = Int(command.dropFirst(6)) {
                focus.handle(.start(minutes: m))
            } else {
                NSLog("Ledge: unknown debug command \(command)")
            }
        }
    }
}
