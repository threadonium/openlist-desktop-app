import AppKit

let size = 1024
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                             bytesPerRow: 0, bitsPerPixel: 0)!
let context = NSGraphicsContext(bitmapImageRep: bitmap)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context

let tile = NSBezierPath(roundedRect: NSRect(x: 84, y: 92, width: 856, height: 856), xRadius: 193, yRadius: 193)
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
shadow.shadowBlurRadius = 34
shadow.shadowOffset = NSSize(width: 0, height: -20)
NSGraphicsContext.saveGraphicsState()
shadow.set()
NSColor(srgbRed: 0.09, green: 0.19, blue: 0.40, alpha: 1).setFill()
tile.fill()
NSGraphicsContext.restoreGraphicsState()
NSGradient(starting: NSColor(srgbRed: 0.16, green: 0.37, blue: 0.85, alpha: 1),
           ending: NSColor(srgbRed: 0.08, green: 0.16, blue: 0.36, alpha: 1))?.draw(in: tile, angle: -70)

let folder = NSBezierPath()
folder.move(to: NSPoint(x: 275, y: 650))
folder.line(to: NSPoint(x: 422, y: 650))
folder.line(to: NSPoint(x: 470, y: 602))
folder.line(to: NSPoint(x: 727, y: 602))
folder.curve(to: NSPoint(x: 757, y: 572), controlPoint1: NSPoint(x: 746, y: 602), controlPoint2: NSPoint(x: 757, y: 591))
folder.line(to: NSPoint(x: 757, y: 374))
folder.curve(to: NSPoint(x: 727, y: 344), controlPoint1: NSPoint(x: 757, y: 355), controlPoint2: NSPoint(x: 746, y: 344))
folder.line(to: NSPoint(x: 275, y: 344))
folder.curve(to: NSPoint(x: 245, y: 374), controlPoint1: NSPoint(x: 255, y: 344), controlPoint2: NSPoint(x: 245, y: 355))
folder.line(to: NSPoint(x: 245, y: 620))
folder.curve(to: NSPoint(x: 275, y: 650), controlPoint1: NSPoint(x: 245, y: 639), controlPoint2: NSPoint(x: 257, y: 650))
folder.close()
folder.lineWidth = 30
folder.lineJoinStyle = .round
NSColor.white.withAlphaComponent(0.14).setFill()
folder.fill()
NSColor.white.setStroke()
folder.stroke()
NSColor(srgbRed: 0.51, green: 0.92, blue: 1, alpha: 1).setFill()
for index in 0..<3 {
    NSBezierPath(ovalIn: NSRect(x: 494 + index * 67, y: 444, width: 31, height: 31)).fill()
}

NSGraphicsContext.restoreGraphicsState()
let png = bitmap.representation(using: .png, properties: [:])!
var headerLength = UInt32(png.count + 16).bigEndian
var imageLength = UInt32(png.count + 8).bigEndian
var icon = Data("icns".utf8)
withUnsafeBytes(of: &headerLength) { icon.append(contentsOf: $0) }
icon.append(contentsOf: "ic10".utf8)
withUnsafeBytes(of: &imageLength) { icon.append(contentsOf: $0) }
icon.append(png)
try icon.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
