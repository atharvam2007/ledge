import CoreGraphics

/// The island outline: flat top edge, concave flares at the top corners (so it
/// melts into the menu bar like the hardware notch), rounded bottom corners.
/// Every path has the same element structure, so Core Animation can morph
/// between any two of them.
enum NotchShape {
    struct Radii {
        var top: CGFloat
        var bottom: CGFloat
    }

    /// `rect` is in a y-up coordinate space; the top edge is `rect.maxY`.
    static func path(in rect: CGRect, radii: Radii) -> CGPath {
        let h = max(rect.height, 0)
        let w = max(rect.width, 0)
        // Clamp so the curves never cross, including for zero-height shapes.
        let tr = min(radii.top, h / 2, w / 4)
        let br = min(radii.bottom, max(h - tr, 0), max(w / 2 - tr, 0))

        let minX = rect.minX, maxX = rect.minX + w
        let minY = rect.maxY - h, maxY = rect.maxY

        let p = CGMutablePath()
        p.move(to: CGPoint(x: minX, y: maxY))
        p.addQuadCurve(to: CGPoint(x: minX + tr, y: maxY - tr), control: CGPoint(x: minX + tr, y: maxY))
        p.addLine(to: CGPoint(x: minX + tr, y: minY + br))
        p.addQuadCurve(to: CGPoint(x: minX + tr + br, y: minY), control: CGPoint(x: minX + tr, y: minY))
        p.addLine(to: CGPoint(x: maxX - tr - br, y: minY))
        p.addQuadCurve(to: CGPoint(x: maxX - tr, y: minY + br), control: CGPoint(x: maxX - tr, y: minY))
        p.addLine(to: CGPoint(x: maxX - tr, y: maxY - tr))
        p.addQuadCurve(to: CGPoint(x: maxX, y: maxY), control: CGPoint(x: maxX - tr, y: maxY))
        p.closeSubpath()
        return p
    }
}
