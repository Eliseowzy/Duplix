import AppKit

extension Host {
    static func menuBarIcon(busy: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)

            let front = CGMutablePath()
            front.move(to: CGPoint(x: 2.8, y: 2.1))
            front.addLine(to: CGPoint(x: 12.1, y: 5.7))
            front.addQuadCurve(to: CGPoint(x: 12.1, y: 6.3), control: CGPoint(x: 12.9, y: 6.0))
            front.addLine(to: CGPoint(x: 8.5, y: 7.5))
            front.addQuadCurve(to: CGPoint(x: 7.5, y: 8.5), control: CGPoint(x: 7.8, y: 7.8))
            front.addLine(to: CGPoint(x: 6.3, y: 12.1))
            front.addQuadCurve(to: CGPoint(x: 5.7, y: 12.1), control: CGPoint(x: 6.0, y: 12.9))
            front.addLine(to: CGPoint(x: 2.1, y: 2.8))
            front.addQuadCurve(to: CGPoint(x: 2.8, y: 2.1), control: CGPoint(x: 1.8, y: 1.9))
            front.closeSubpath()

            let rear = CGMutablePath()
            rear.move(to: CGPoint(x: 11.4, y: 8.0))
            rear.addLine(to: CGPoint(x: 15.4, y: 9.5))
            rear.addQuadCurve(to: CGPoint(x: 15.4, y: 10.1), control: CGPoint(x: 16.1, y: 9.8))
            rear.addLine(to: CGPoint(x: 12.1, y: 11.2))
            rear.addQuadCurve(to: CGPoint(x: 11.2, y: 12.1), control: CGPoint(x: 11.5, y: 11.4))
            rear.addLine(to: CGPoint(x: 10.1, y: 15.4))
            rear.addQuadCurve(to: CGPoint(x: 9.5, y: 15.4), control: CGPoint(x: 9.8, y: 16.1))
            rear.addLine(to: CGPoint(x: 8.0, y: 11.4))

            if busy {
                let rearFill = rear.mutableCopy()!
                rearFill.closeSubpath()
                ctx.saveGState()
                ctx.addPath(rearFill)
                ctx.setFillColor(NSColor.black.withAlphaComponent(0.45).cgColor)
                ctx.fillPath()
                ctx.restoreGState()
            }

            ctx.saveGState()
            ctx.addPath(rear)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineWidth(1.45)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()
            ctx.restoreGState()

            ctx.saveGState()
            ctx.addPath(front)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillPath()
            ctx.restoreGState()

            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Duplix"
        return image
    }
}
