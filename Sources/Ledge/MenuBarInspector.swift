import AppKit
import ApplicationServices

/// Free menu bar space (points) immediately left and right of an island, so the
/// collapsed ears never cover app menus or status items.
struct SideSpace: Equatable {
    var left: CGFloat
    var right: CGFloat
    static let unlimited = SideSpace(left: .greatestFiniteMagnitude, right: .greatestFiniteMagnitude)
}

/// Reads what is in the menu bar and works out, for every island, how much room
/// is beside it. One general rule for every app and every display:
///
/// - App menus are read from the front app; status items from every app that has
///   any. Both through Accessibility, which only reports the menu bar on the
///   display that is active right now.
/// - Positions are stored relative to the edge they are anchored to (menus from
///   the left edge, status items from the right edge), so a reading from one
///   display applies to every other display's copy of the menu bar.
/// - Behind a real notch, items that don't fit are hidden by macOS, so they're
///   ignored; on a display without a notch anything reaching the island counts.
/// - An item cut by an island edge means no room on that side.
/// - No reading yet means no room (never assumes free space it can't see).
final class MenuBarInspector {
    private let queue = DispatchQueue(label: "ledge.menubar", qos: .utility)
    private(set) var hasAccessibility = AXIsProcessTrusted()
    private(set) var lastReport = ""
    /// The last measurement had no answer for that side (with Accessibility on).
    private(set) var leftUnknown = false
    private(set) var rightUnknown = false

    /// Apps that own status items. Found by asking every app; refreshed when apps
    /// launch or quit, and now and then in case an app adds an item later.
    private var extrasPIDs: [pid_t]?
    /// Front app's menus as (minX, maxX) from the left edge of the menu bar they
    /// were on. App menus only appear on the active menu bar; other displays'
    /// menu bars show just the status items.
    private var menus: [pid_t: Menus] = [:]
    private struct Menus { var bar: CGRect; var items: [(CGFloat, CGFloat)] }
    /// Status items as (minX, maxX) measured leftwards from the right edge.
    private var status: [(CGFloat, CGFloat)]?
    /// The menu bar the status items were last reported on (the active one).
    private var activeBar: CGRect?

    func appsChanged() {
        queue.async { self.extrasPIDs = nil }
    }

    func forgetStatusOwners() {
        queue.async { self.extrasPIDs = nil }
    }

    /// Shows the system prompt once if Accessibility is not granted yet.
    func requestAccessibilityIfNeeded() {
        guard !AXIsProcessTrusted() else { hasAccessibility = true; return }
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        hasAccessibility = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// The menu bar of every display, in CG coordinates (top-left origin), read
    /// from WindowServer's menu bar windows. Needs no permission.
    static func menuBars() -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let level = Int(CGWindowLevelForKey(.mainMenuWindow))
        return list.compactMap { w in
            guard (w[kCGWindowLayer as String] as? Int) == level,
                  (w[kCGWindowName as String] as? String) == "Menubar",
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let wd = b["Width"], let h = b["Height"], h > 0 else { return nil }
            return CGRect(x: x, y: y, width: wd, height: h)
        }
    }

    /// The menu bar height on a display, if it has one showing.
    static func menuBarHeight(on screen: NSScreen) -> CGFloat? {
        let mainHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let top = mainHeight - screen.frame.maxY
        return menuBars().first { abs($0.minY - top) < 2 && abs($0.minX - screen.frame.minX) < 2 }?.height
    }

    /// Measures off the main thread (AX calls can block on a busy app) and calls
    /// back on main with one SideSpace per geometry.
    /// - readLeft: ask the front app for its menus (app switch).
    /// - readRight: re-read every status item (launch, apps changed, periodic check).
    func measure(_ geometries: [NotchGeometry], readLeft: Bool, readRight: Bool,
                 completion: @escaping ([SideSpace]) -> Void) {
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let ownPID = ProcessInfo.processInfo.processIdentifier
        hasAccessibility = AXIsProcessTrusted()
        let useAX = hasAccessibility

        queue.async {
            let bars = Self.menuBars()
            if useAX, readRight || self.status == nil {
                if let items = self.readStatus(bars: bars, ownPID: ownPID) {
                    self.status = items
                } else {
                    self.extrasPIDs = nil   // nobody answered: look for owners again next time
                }
            }
            // The active menu bar moved to another display: the menus moved with it.
            let moved = frontPID.flatMap { self.menus[$0] }.map { m in self.activeBar.map { $0 != m.bar } ?? false } ?? false
            if useAX, let pid = frontPID, readLeft || moved || self.menus[pid] == nil {
                if let m = Self.readMenus(pid: pid, bars: bars) { self.menus[pid] = m }
                if self.menus.count > 60 { self.menus.removeAll() }
            }
            let menus = frontPID.flatMap { self.menus[$0] }
            self.leftUnknown = useAX && menus == nil
            self.rightUnknown = useAX && self.status == nil
            let spaces = geometries.map { self.space(for: $0, menus: menus, status: self.status, useAX: useAX) }

            let appName = frontPID.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "?"
            self.lastReport = "app=\(appName) ax=\(useAX) menus=\(menus?.items.count ?? -1)@\(Int(menus?.bar.minX ?? -1)) status=\(self.status?.count ?? -1) bars=\(bars.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" })\n"
                + zip(geometries, spaces).map { g, s in
                    "screen=\(g.screen.localizedName) notch=\(g.hasHardwareNotch) gap=\(Int(g.topCenter.x - g.notchSize.width / 2))..\(Int(g.topCenter.x + g.notchSize.width / 2)) space=\(Int(min(s.left, 9999))),\(Int(min(s.right, 9999)))"
                }.joined(separator: "\n")
            DispatchQueue.main.async { completion(spaces) }
        }
    }

    private func space(for g: NotchGeometry, menus: Menus?, status: [(CGFloat, CGFloat)]?,
                       useAX: Bool) -> SideSpace {
        let screen = g.screen.frame
        let gapMin = g.topCenter.x - g.notchSize.width / 2
        let gapMax = g.topCenter.x + g.notchSize.width / 2
        let unknown: CGFloat = useAX ? 0 : .greatestFiniteMagnitude

        var left = unknown
        if let menus {
            var end = screen.minX
            // Menus are only drawn on the display whose menu bar is active.
            let here = abs(menus.bar.minX - screen.minX) < 2 && abs(menus.bar.width - screen.width) < 2
            for (a, b) in here ? menus.items : [] {
                let minX = screen.minX + a, maxX = screen.minX + b
                if g.hasHardwareNotch {
                    // Menus that don't fit before the notch are hidden by macOS.
                    if maxX <= gapMin + 1 { end = max(end, maxX) }
                } else if minX < gapMin {
                    end = max(end, maxX)
                }
            }
            left = max(gapMin - end, 0)
        }

        var right = unknown
        if let status {
            var start = screen.maxX
            for (a, b) in status {
                let minX = screen.maxX - b, maxX = screen.maxX - a
                // Items right of the gap; one cut by the gap edge leaves no room.
                guard maxX > gapMax + 1 else { continue }
                start = min(start, max(minX, gapMax))
            }
            right = max(start - gapMax, 0)
        }
        return SideSpace(left: left, right: right)
    }

    /// The menu bar (CG rect) an element sits in.
    private static func bar(containing f: CGRect, in bars: [CGRect]) -> CGRect? {
        bars.first { abs(f.minY - $0.minY) < 2 && f.midX >= $0.minX && f.midX <= $0.maxX }
    }

    /// Front app's menus, relative to the left edge of the menu bar they're in.
    private static func readMenus(pid: pid_t, bars: [CGRect]) -> Menus? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        var barRef: CFTypeRef?, kids: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &barRef) == .success,
              let b = barRef, CFGetTypeID(b) == AXUIElementGetTypeID(),
              AXUIElementCopyAttributeValue(b as! AXUIElement, kAXChildrenAttribute as CFString, &kids) == .success,
              let items = kids as? [AXUIElement] else { return nil }
        var out: [(CGFloat, CGFloat)] = []
        var where_: CGRect?
        for item in items {
            guard let f = frame(of: item), f.width > 0, let bar = bar(containing: f, in: bars) else { continue }
            where_ = bar
            out.append((f.minX - bar.minX, f.maxX - bar.minX))
        }
        // Nothing drawn yet (macOS sometimes lags after a switch): unknown, not empty.
        guard let bar = where_, !out.isEmpty else { return nil }
        return Menus(bar: bar, items: out)
    }

    /// Every status item, relative to the right edge of the menu bar it's in.
    private func readStatus(bars: [CGRect], ownPID: pid_t) -> [(CGFloat, CGFloat)]? {
        if extrasPIDs == nil {
            extrasPIDs = NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
                let pid = app.processIdentifier
                guard pid != ownPID else { return nil }
                let el = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(el, 0.25)
                var bar: CFTypeRef?
                return AXUIElementCopyAttributeValue(el, "AXExtrasMenuBar" as CFString, &bar) == .success ? pid : nil
            }
        }
        var out: [(CGFloat, CGFloat)] = []
        var answered = false
        for pid in extrasPIDs ?? [] {
            let el = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(el, 0.2)
            var barRef: CFTypeRef?, kids: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, "AXExtrasMenuBar" as CFString, &barRef) == .success, let b = barRef,
                  AXUIElementCopyAttributeValue(b as! AXUIElement, kAXChildrenAttribute as CFString, &kids) == .success,
                  let items = kids as? [AXUIElement] else { continue }
            answered = true
            for item in items {
                guard let f = Self.frame(of: item), f.width > 0, let bar = Self.bar(containing: f, in: bars) else { continue }
                activeBar = bar
                out.append((bar.maxX - f.maxX, bar.maxX - f.minX))
            }
        }
        return answered && !out.isEmpty ? out : nil
    }

    /// Debug: every status item near the notch, with its owner.
    func dumpExtras(completion: @escaping (String) -> Void) {
        queue.async {
            var lines: [String] = []
            for app in NSWorkspace.shared.runningApplications {
                let el = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetMessagingTimeout(el, 0.25)
                var bar: CFTypeRef?, kids: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, "AXExtrasMenuBar" as CFString, &bar) == .success, let b = bar,
                      AXUIElementCopyAttributeValue(b as! AXUIElement, kAXChildrenAttribute as CFString, &kids) == .success,
                      let items = kids as? [AXUIElement] else { continue }
                for item in items {
                    let f = Self.frame(of: item)
                    var d: CFTypeRef?
                    AXUIElementCopyAttributeValue(item, kAXDescriptionAttribute as CFString, &d)
                    var t: CFTypeRef?
                    AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &t)
                    lines.append("\(Int(f?.minX ?? -1))..\(Int(f?.maxX ?? -1)) y=\(Int(f?.minY ?? -1)) \(app.localizedName ?? "?") [\(app.bundleIdentifier ?? "")] desc=\(d as? String ?? "") title=\(t as? String ?? "")")
                }
            }
            lines.sort { (Int($0.split(separator: ".").first ?? "") ?? 0) < (Int($1.split(separator: ".").first ?? "") ?? 0) }
            DispatchQueue.main.async { completion(lines.joined(separator: "\n")) }
        }
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posValue = posRef, let sizeValue = sizeRef else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(posValue as! AXValue, .cgPoint, &pos)
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        return CGRect(origin: pos, size: size)
    }
}
