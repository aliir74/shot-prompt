// iPhone: swift scripts/make-icon.swift Apps/iOS/App/Assets.xcassets/AppIcon.appiconset --ios
// Mac: draw the indigo viewfinder into an .iconset.
// Run: swift scripts/make-icon.swift Apps/macOS/Resources/AppIcon.iconset && iconutil -c icns Apps/macOS/Resources/AppIcon.iconset
import AppKit

let ios = CommandLine.arguments.contains("--ios")
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

// The phone artwork uses a 100-point grid with the origin at top left.
// Leave the full bleed intact so iOS can apply its own icon mask.
func paperPlane(_ ctx: CGContext, size: CGFloat) {
    ctx.translateBy(x: 0, y: size)
    ctx.scaleBy(x: size / 100, y: -size / 100)
    func color(_ rgb: Int, alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }
    func gradient(_ top: Int, _ bottom: Int) {
        let ramp = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                              colors: [color(top), color(bottom)] as CFArray, locations: nil)!
        ctx.drawLinearGradient(ramp, start: .zero, end: CGPoint(x: 28, y: 100), options: [.drawsAfterEndLocation])
    }
    func fold(_ rgb: Int, _ points: [CGPoint]) {
        ctx.addLines(between: points)
        ctx.setFillColor(color(rgb))
        ctx.fillPath()
    }

    gradient(0xff9e39, 0xfa3917)
    let wing = CGMutablePath()
    wing.move(to: CGPoint(x: 16, y: 44))
    wing.addQuadCurve(to: CGPoint(x: 18, y: 38), control: CGPoint(x: 11, y: 41))
    wing.addLine(to: CGPoint(x: 81, y: 17))
    let plane = wing.mutableCopy()!
    plane.addQuadCurve(to: CGPoint(x: 85, y: 22), control: CGPoint(x: 87, y: 15))
    plane.addLine(to: CGPoint(x: 65, y: 84))
    plane.addQuadCurve(to: CGPoint(x: 59, y: 84), control: CGPoint(x: 63, y: 90))
    plane.addLine(to: CGPoint(x: 43, y: 60))
    ctx.saveGState()
    ctx.translateBy(x: 0, y: 3)
    ctx.addPath(plane)
    ctx.setFillColor(color(0xb31e0a, alpha: 0.36))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(plane)
    ctx.clip()
    gradient(0xffffff, 0xffdfb8)
    ctx.restoreGState()
    fold(0xff9b61, [.init(x: 36, y: 56), .init(x: 80, y: 22), .init(x: 46, y: 64), .init(x: 36, y: 77)])
    fold(0xffcf9e, [.init(x: 36, y: 77), .init(x: 46, y: 64), .init(x: 52, y: 73)])
    wing.addQuadCurve(to: CGPoint(x: 85, y: 18), control: CGPoint(x: 84, y: 16))
    wing.addLine(to: CGPoint(x: 36, y: 56))
    ctx.addPath(wing)
    ctx.setFillColor(color(0xffffff))
    ctx.fillPath()
}

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    if ios {
        paperPlane(NSGraphicsContext.current!.cgContext, size: s)
        NSGraphicsContext.restoreGraphicsState()
        rep.hasAlpha = false
        return rep.representation(using: .png, properties: [:])!
    }
    // Apple's icon grid: the shape fills about 80% of the canvas.
    let inset = s * 0.1
    let box = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let shape = NSBezierPath(roundedRect: box, xRadius: inset * 1.8, yRadius: inset * 1.8)
    NSGradient(colors: [NSColor(red: 0.42, green: 0.40, blue: 0.95, alpha: 1),
                        NSColor(red: 0.27, green: 0.25, blue: 0.75, alpha: 1)])!.draw(in: shape, angle: -90)
    let config = NSImage.SymbolConfiguration(pointSize: box.width * 0.5, weight: .medium)
        .applying(.init(paletteColors: [.white]))
    if let sym = NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: nil)?
        .withSymbolConfiguration(config) {
        let r = NSRect(x: box.midX - sym.size.width / 2, y: box.midY - sym.size.height / 2,
                       width: sym.size.width, height: sym.size.height)
        sym.draw(in: r)
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

if ios {
    try draw(1024).write(to: out.appendingPathComponent("AppIcon.png"))
    exit(0)
}

for base in [16, 32, 128, 256, 512] {
    try draw(base).write(to: out.appendingPathComponent("icon_\(base)x\(base).png"))
    try draw(base * 2).write(to: out.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
