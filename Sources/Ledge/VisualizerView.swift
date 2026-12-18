import AppKit

/// Four "playing" bars for the collapsed music ear.
///
/// Not a real audio visualizer (no audio capture or FFT, which is what makes
/// other notch apps expensive). It is a Core Animation loop that runs entirely
/// in the render server, only while music is playing and the ear is visible.
/// Bars are full height and animate `transform.scale.y` (a GPU-only change, no
/// layer resizing), smooth but capped at `frameRate`.
final class VisualizerView: NSView {
    private var bars: [CALayer] = []
    private(set) var isAnimating = false

    /// Frames per second for the bar motion. Adjust with
    ///   defaults write local.ledge BarsFrameRate -float 30
    static var frameRate: Float {
        let v = UserDefaults.standard.float(forKey: "BarsFrameRate")
        return v > 0 ? min(v, 120) : 30
    }

    var color: CGColor = NSColor.white.cgColor {
        didSet { bars.forEach { $0.backgroundColor = color } }
    }

    private let barWidth: CGFloat = 3
    private let spacing: CGFloat = 2.5
    // Distinct loop lengths so the bars never sync up.
    private let durations: [CFTimeInterval] = [1.1, 1.45, 0.95, 1.3]
    private let patterns: [[CGFloat]] = [
        [0.35, 0.9, 0.5, 1.0, 0.4, 0.75, 0.35],
        [0.6, 0.3, 1.0, 0.55, 0.85, 0.4, 0.6],
        [0.45, 1.0, 0.65, 0.3, 0.9, 0.5, 0.45],
        [0.8, 0.45, 0.7, 1.0, 0.35, 0.6, 0.8],
    ]
    private let restScales: [CGFloat] = [0.3, 0.45, 0.35, 0.4]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for _ in 0..<4 {
            let bar = CALayer()
            bar.backgroundColor = color
            bar.cornerRadius = barWidth / 2
            layer?.addSublayer(bar)
            bars.append(bar)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let total = CGFloat(bars.count) * barWidth + CGFloat(bars.count - 1) * spacing
        var x = (bounds.width - total) / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() {
            bar.bounds = CGRect(x: 0, y: 0, width: barWidth, height: bounds.height)
            bar.position = CGPoint(x: x + barWidth / 2, y: bounds.midY)
            bar.transform = CATransform3DMakeScale(1, restScales[i], 1)
            x += barWidth + spacing
        }
        CATransaction.commit()
    }

    /// Animate only when playing and visible; otherwise show still, short bars.
    func setActive(_ active: Bool) {
        guard active != isAnimating else { return }
        isAnimating = active
        guard active else {
            bars.forEach { $0.removeAnimation(forKey: "bounce") }
            return
        }
        let fps = Self.frameRate
        for (i, bar) in bars.enumerated() {
            let a = CAKeyframeAnimation(keyPath: "transform.scale.y")
            a.values = patterns[i]
            a.duration = durations[i]
            a.repeatCount = .infinity
            a.calculationMode = .cubic
            a.preferredFrameRateRange = CAFrameRateRange(minimum: min(15, fps), maximum: fps, preferred: fps)
            bar.add(a, forKey: "bounce")
        }
    }
}
