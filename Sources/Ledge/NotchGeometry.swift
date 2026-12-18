import AppKit

/// Where the notch is. Falls back to a virtual notch at the top center of the
/// main screen when no built-in notched display is present.
struct NotchGeometry {
    let screen: NSScreen
    let notchSize: CGSize
    let hasHardwareNotch: Bool

    /// Top-center point of the notch, in global screen coordinates.
    var topCenter: CGPoint { CGPoint(x: screen.frame.midX, y: screen.frame.maxY) }

    static func current() -> NotchGeometry? {
        let screens = NSScreen.screens
        if let s = screens.first(where: { $0.safeAreaInsets.top > 0 }),
           let left = s.auxiliaryTopLeftArea,
           let right = s.auxiliaryTopRightArea {
            let width = s.frame.width - left.width - right.width
            return NotchGeometry(
                screen: s,
                notchSize: CGSize(width: width, height: notchHeight(for: s)),
                hasHardwareNotch: true
            )
        }
        guard let main = NSScreen.main ?? screens.first else { return nil }
        let menuBarHeight = main.frame.maxY - main.visibleFrame.maxY
        return NotchGeometry(
            screen: main,
            notchSize: CGSize(width: 185, height: max(menuBarHeight, 24)),
            hasHardwareNotch: false
        )
    }

    /// A virtual notch at the top centre of a display without one (an external
    /// monitor), the same size as the built-in notch so both islands match.
    static func virtual(on screen: NSScreen) -> NotchGeometry {
        let builtIn = NSScreen.screens.first { $0.safeAreaInsets.top > 0 }
        // Width matches the real notch (185 pt only if there's no notched display).
        var size = CGSize(width: 185, height: 24)
        if let b = builtIn, let l = b.auxiliaryTopLeftArea, let r = b.auxiliaryTopRightArea {
            size.width = b.frame.width - l.width - r.width
        }
        // Its own menu bar's height, read from WindowServer; if it has none showing
        // right now, the height of any menu bar that is.
        if let h = MenuBarInspector.menuBarHeight(on: screen) ?? MenuBarInspector.menuBars().first?.height {
            size.height = h
        }
        return NotchGeometry(screen: screen, notchSize: size, hasHardwareNotch: false)
    }

    /// The physical notch matches the menu bar height (33 pt on a 13" Air at 1470x956),
    /// which can be ~1 pt taller than `safeAreaInsets.top` (32 pt). Use the menu bar
    /// height when it is close, plus an optional user tweak:
    ///   defaults write local.ledge NotchHeightAdjust -float 0.5
    static func notchHeight(for s: NSScreen) -> CGFloat {
        let safe = s.safeAreaInsets.top
        let menuBar = s.frame.maxY - s.visibleFrame.maxY
        var h = (menuBar >= safe && menuBar <= safe + 4) ? menuBar : safe
        h += CGFloat(UserDefaults.standard.double(forKey: "NotchHeightAdjust"))
        return h
    }
}
