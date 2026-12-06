// Renders the Crosswire app icon (1024px PNG) to the path given as the first argument.
// With "ios" as the second argument the background fills the whole square (iOS rounds the corners itself).
import Cocoa
let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let inset: CGFloat = 100, r = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
NSColor(calibratedRed: 0.97, green: 0.95, blue: 0.92, alpha: 1).setFill()
if CommandLine.arguments.dropFirst(2).first == "ios" { NSRect(x: 0, y: 0, width: size, height: size).fill() }
else { NSBezierPath(roundedRect: r, xRadius: 185, yRadius: 185).fill() }
// three crossing "wires", one per paper
let colors = [NSColor(calibratedWhite: 0.17, alpha: 1),
              NSColor(calibratedRed: 0.75, green: 0.34, blue: 0.48, alpha: 1),
              NSColor(calibratedRed: 0.23, green: 0.35, blue: 0.55, alpha: 1)]
for (i, c) in colors.enumerated() {
    let p = NSBezierPath(); p.lineWidth = 58; p.lineCapStyle = .round
    let y0 = r.minY + 190 + CGFloat(i) * 160
    p.move(to: NSPoint(x: r.minX + 150, y: y0))
    p.curve(to: NSPoint(x: r.maxX - 150, y: r.maxY - 190 - CGFloat(2 - i) * 160 + 160 * CGFloat(1 - i) * 0),
            controlPoint1: NSPoint(x: r.midX, y: y0), controlPoint2: NSPoint(x: r.midX, y: r.midY))
    c.setStroke(); p.stroke()
}
NSColor(calibratedRed: 0.54, green: 0.23, blue: 0.07, alpha: 1).setFill()
NSBezierPath(ovalIn: NSRect(x: r.midX - 70, y: r.midY - 70, width: 140, height: 140)).fill()
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
