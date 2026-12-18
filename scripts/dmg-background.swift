// Draws the installer window background (660x420 pt) at 1x and 2x.
// Run: swift scripts/dmg-background.swift Resources/dmg
import AppKit

let W: CGFloat = 660, H: CGFloat = 420
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."

func render(scale: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W * scale), pixelsHigh: Int(H * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: W, height: H)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // Background: deep charcoal with a warm glow behind the island.
    NSGradient(colors: [NSColor(red: 0.075, green: 0.075, blue: 0.085, alpha: 1),
                        NSColor(red: 0.03, green: 0.03, blue: 0.035, alpha: 1)])!
        .draw(in: NSRect(x: 0, y: 0, width: W, height: H), angle: -90)
    let glow = NSGradient(colors: [NSColor(red: 1, green: 0.48, blue: 0.16, alpha: 0.22),
                                   NSColor(red: 1, green: 0.48, blue: 0.16, alpha: 0)])!
    glow.draw(fromCenter: NSPoint(x: W / 2, y: H - 18), radius: 0,
              toCenter: NSPoint(x: W / 2, y: H - 18), radius: 260, options: [])

    // Faint grid, like a menu bar seen from above.
    ctx.setStrokeColor(NSColor(white: 1, alpha: 0.025).cgColor)
    ctx.setLineWidth(1)
    var x: CGFloat = 0
    while x <= W { ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: H)); x += 22 }
    var y: CGFloat = 0
    while y <= H { ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: W, y: y)); y += 22 }
    ctx.strokePath()

    // The island hanging from the top edge: notch + two ears.
    let islandW: CGFloat = 250, islandH: CGFloat = 34
    let ir = NSRect(x: (W - islandW) / 2, y: H - islandH, width: islandW, height: islandH + 20)
    NSColor.black.setFill()
    NSBezierPath(roundedRect: ir, xRadius: 14, yRadius: 14).fill()
    // Album art (left ear).
    let art = NSRect(x: ir.minX + 8, y: H - islandH + 6, width: 22, height: 22)
    NSGradient(colors: [NSColor(red: 1, green: 0.62, blue: 0.2, alpha: 1),
                        NSColor(red: 0.9, green: 0.24, blue: 0.32, alpha: 1)])!
        .draw(in: NSBezierPath(roundedRect: art, xRadius: 5, yRadius: 5), angle: -45)
    // Bars (right ear).
    let heights: [CGFloat] = [8, 14, 10, 16]
    for (i, h) in heights.enumerated() {
        let bx = ir.maxX - 34 + CGFloat(i) * 6
        NSColor(white: 1, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: NSRect(x: bx, y: H - islandH / 2 - h / 2, width: 3.5, height: h), xRadius: 1.75, yRadius: 1.75).fill()
    }

    func text(_ s: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, y: CGFloat, kern: CGFloat = 0) {
        let p = NSMutableParagraphStyle(); p.alignment = .center
        let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight),
                                                .foregroundColor: color, .paragraphStyle: p, .kern: kern]
        NSAttributedString(string: s, attributes: a).draw(in: NSRect(x: 0, y: y, width: W, height: size * 1.4))
    }
    text("Ledge", size: 30, weight: .bold, color: .white, y: H - 98, kern: -0.5)
    text("Your notch, but useful.", size: 13, weight: .medium, color: NSColor(white: 1, alpha: 0.55), y: H - 120)

    // The shelf the two icons sit on (a ledge). Light enough that Finder's dark
    // icon labels stay readable.
    let shelf = NSRect(x: 70, y: 106, width: W - 140, height: 176)
    NSGraphicsContext.saveGraphicsState()
    let sh = NSShadow(); sh.shadowColor = NSColor(white: 0, alpha: 0.6); sh.shadowBlurRadius = 24; sh.shadowOffset = NSSize(width: 0, height: -8)
    sh.set()
    NSGradient(colors: [NSColor(red: 0.96, green: 0.94, blue: 0.92, alpha: 1),
                        NSColor(red: 0.88, green: 0.86, blue: 0.84, alpha: 1)])!
        .draw(in: NSBezierPath(roundedRect: shelf, xRadius: 22, yRadius: 22), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Arrow between the two icons (icons sit at x 170 and 490, y = 210 from top).
    let ay = H - 205
    ctx.setStrokeColor(NSColor(red: 0.93, green: 0.42, blue: 0.1, alpha: 1).cgColor)
    ctx.setLineWidth(2.5); ctx.setLineCap(.round); ctx.setLineDash(phase: 0, lengths: [2, 7])
    ctx.move(to: CGPoint(x: 262, y: ay)); ctx.addLine(to: CGPoint(x: 392, y: ay)); ctx.strokePath()
    ctx.setLineDash(phase: 0, lengths: [])
    ctx.move(to: CGPoint(x: 384, y: ay + 8)); ctx.addLine(to: CGPoint(x: 396, y: ay)); ctx.addLine(to: CGPoint(x: 384, y: ay - 8))
    ctx.strokePath()
    text("drag to install", size: 11, weight: .semibold, color: NSColor(red: 0.85, green: 0.38, blue: 0.08, alpha: 1), y: ay + 10)

    // First-open help at the bottom.
    let card = NSRect(x: 70, y: 12, width: W - 140, height: 54)
    NSColor(white: 1, alpha: 0.05).setFill()
    NSBezierPath(roundedRect: card, xRadius: 12, yRadius: 12).fill()
    NSColor(white: 1, alpha: 0.08).setStroke()
    let border = NSBezierPath(roundedRect: card.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12); border.lineWidth = 1; border.stroke()
    text("Can't open Ledge the first time?",
         size: 11, weight: .medium, color: NSColor(white: 1, alpha: 0.75), y: 42)
    text("System Settings  →  Privacy & Security  →  scroll down  →  Open Anyway",
         size: 11, weight: .semibold, color: NSColor(red: 1, green: 0.62, blue: 0.3, alpha: 1), y: 21)

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

for (scale, name) in [(1.0, "background.png"), (2.0, "background@2x.png")] {
    let data = render(scale: CGFloat(scale)).representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: out).appendingPathComponent(name))
}
