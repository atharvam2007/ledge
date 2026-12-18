import AppKit

/// Borderless, non-activating panel that sits above the menu bar over the notch.
final class NotchPanel: NSPanel {
    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// A view whose backing layer is the island's CAShapeLayer.
final class ShapeView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer {
        let layer = CAShapeLayer()
        layer.fillColor = NSColor.black.cgColor
        return layer
    }

    var shapeLayer: CAShapeLayer { layer as! CAShapeLayer }

    // Purely decorative: let clicks fall through to siblings.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
