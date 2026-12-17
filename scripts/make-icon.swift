// Draws the app icon (a viewfinder on an indigo squircle) into an .iconset.
// Run: swift scripts/make-icon.swift Apps/macOS/Resources/AppIcon.iconset && iconutil -c icns Apps/macOS/Resources/AppIcon.iconset
import AppKit

let ios = CommandLine.arguments.contains("--ios")
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    // Apple's icon grid: the shape fills about 80% of the canvas.
    let inset = ios ? 0 : s * 0.1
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
    if ios { rep.hasAlpha = false }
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
