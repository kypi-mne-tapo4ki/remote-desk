// Draws the app icon: swift tools/icon.swift <out.png> (1024×1024).
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [r / 255, g / 255, b / 255, a])!
}

// The macOS icon grid: an 824-point rounded square centred on the canvas, with room for the shadow.
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0, 0, 0, 0.35))
ctx.addPath(tilePath)
ctx.setFillColor(rgb(20, 40, 90))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(tilePath)
ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [rgb(18, 52, 140), rgb(24, 132, 196), rgb(40, 200, 190)] as CFArray,
                    locations: [0, 0.6, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: tile.minX, y: tile.minY), end: CGPoint(x: tile.maxX, y: tile.maxY), options: [])
// A soft light from the top.
let glow = CGGradient(colorsSpace: cs, colors: [rgb(255, 255, 255, 0.22), rgb(255, 255, 255, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 900), startRadius: 0,
                       endCenter: CGPoint(x: 512, y: 900), endRadius: 620, options: [])
ctx.restoreGState()

// The screen: a frame, its picture, a stand.
let screen = CGRect(x: 232, y: 372, width: 560, height: 380)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0, 20, 60, 0.45))
ctx.addPath(CGPath(roundedRect: screen, cornerWidth: 44, cornerHeight: 44, transform: nil))
ctx.setFillColor(rgb(245, 249, 255))
ctx.fillPath()
ctx.restoreGState()

let picture = screen.insetBy(dx: 26, dy: 26)
ctx.saveGState()
ctx.addPath(CGPath(roundedRect: picture, cornerWidth: 22, cornerHeight: 22, transform: nil))
ctx.clip()
let sky = CGGradient(colorsSpace: cs, colors: [rgb(14, 30, 70), rgb(30, 70, 140)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(sky, start: CGPoint(x: 0, y: picture.minY), end: CGPoint(x: 0, y: picture.maxY), options: [])
ctx.restoreGState()

ctx.setFillColor(rgb(232, 240, 252))
ctx.fill(CGRect(x: 472, y: 300, width: 80, height: 76))
ctx.addPath(CGPath(roundedRect: CGRect(x: 372, y: 270, width: 280, height: 40), cornerWidth: 20, cornerHeight: 20, transform: nil))
ctx.fillPath()

// Signal arcs at the top right of the picture: the screen comes from far away.
ctx.setLineCap(.round)
ctx.setStrokeColor(rgb(120, 230, 220))
let origin = CGPoint(x: picture.maxX - 56, y: picture.maxY - 128)
for (i, r) in [CGFloat(32), 64, 96].enumerated() {
    ctx.setLineWidth(20)
    ctx.setAlpha(1 - CGFloat(i) * 0.22)
    ctx.addArc(center: origin, radius: r, startAngle: .pi * 0.5, endAngle: .pi, clockwise: false)
    ctx.strokePath()
}
ctx.setAlpha(1)
ctx.setFillColor(rgb(120, 230, 220))
ctx.fillEllipse(in: CGRect(x: origin.x - 14, y: origin.y - 14, width: 28, height: 28))

// The pointer, over the picture: white with a dark edge, like the system one.
let tip = CGPoint(x: 430, y: 640)
let s: CGFloat = 1.55
let arrow: [CGPoint] = [(0, 0), (0, -170), (40, -132), (66, -192), (96, -178), (70, -120), (124, -118)]
    .map { CGPoint(x: tip.x + $0.0 * s, y: tip.y + $0.1 * s) }
let pointer = CGMutablePath()
pointer.addLines(between: arrow)
pointer.closeSubpath()
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 16, color: rgb(0, 0, 0, 0.5))
ctx.addPath(pointer)
ctx.setFillColor(rgb(255, 255, 255))
ctx.fillPath()
ctx.restoreGState()
ctx.addPath(pointer)
ctx.setLineJoin(.round)
ctx.setLineWidth(14)
ctx.setStrokeColor(rgb(16, 24, 40))
ctx.strokePath()
ctx.addPath(pointer)
ctx.setFillColor(rgb(255, 255, 255))
ctx.fillPath()

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
