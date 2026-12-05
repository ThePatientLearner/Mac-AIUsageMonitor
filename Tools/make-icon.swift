// Draws the app icon (two usage gauges on a dark rounded square) and writes an
// .iconset folder. build.sh turns it into AppIcon.icns with iconutil.
// Usage: swift Tools/make-icon.swift <output.iconset>
import AppKit

func draw(size: Int) -> Data {
    let s = CGFloat(size)
    let image = NSImage(size: NSSize(width: s, height: s))
    image.lockFocus()
    let rect = NSRect(x: s * 0.06, y: s * 0.06, width: s * 0.88, height: s * 0.88)
    let bg = NSBezierPath(roundedRect: rect, xRadius: s * 0.2, yRadius: s * 0.2)
    NSGradient(colors: [NSColor(calibratedRed: 0.13, green: 0.15, blue: 0.22, alpha: 1),
                        NSColor(calibratedRed: 0.05, green: 0.06, blue: 0.10, alpha: 1)])!
        .draw(in: bg, angle: -90)

    func ring(radius: CGFloat, width: CGFloat, fraction: CGFloat, color: NSColor) {
        let center = NSPoint(x: s / 2, y: s / 2)
        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = width
        NSColor(white: 1, alpha: 0.12).setStroke()
        track.stroke()
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * fraction, clockwise: true)
        arc.lineWidth = width
        arc.lineCapStyle = .round
        color.setStroke()
        arc.stroke()
    }
    ring(radius: s * 0.31, width: s * 0.085, fraction: 0.72, color: NSColor(calibratedRed: 0.85, green: 0.47, blue: 0.34, alpha: 1))
    ring(radius: s * 0.19, width: s * 0.085, fraction: 0.45, color: NSColor(calibratedRed: 0.30, green: 0.80, blue: 0.62, alpha: 1))
    image.unlockFocus()
    let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
    return rep.representation(using: .png, properties: [:])!
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! draw(size: base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
    try! draw(size: base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
}
