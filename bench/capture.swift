// Draws the benchmark's screenshot: a made-up shop page at 2560x1440 with
// text, flat areas and a photo-like block, so its PNG costs about what a real
// capture does. Usage: swift bench/capture.swift out.png [width height]
import AppKit
import UniformTypeIdentifiers

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let width = CommandLine.arguments.count > 3 ? Int(CommandLine.arguments[2])! : 2560
let height = CommandLine.arguments.count > 3 ? Int(CommandLine.arguments[3])! : 1440
let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.displayP3)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
var seed: UInt64 = 20261223
func random(_ n: Int) -> Int {
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    return Int((seed >> 33) % UInt64(n))
}
func text(_ s: String, _ x: Int, _ y: Int, _ size: CGFloat, _ color: NSColor = .black) {
    (s as NSString).draw(at: NSPoint(x: x, y: height - y), withAttributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: color])
}
NSColor(white: 0.97, alpha: 1).setFill()
NSRect(x: 0, y: 0, width: width, height: height).fill()
NSColor(srgbRed: 0.13, green: 0.2, blue: 0.42, alpha: 1).setFill()
NSRect(x: 0, y: height - 96, width: width, height: 96).fill()
text("Demo Shop · Checkout", 40, 72, 40, .white)
let words = ["order", "total", "shipping", "coupon", "invoice", "refund", "parcel", "receipt", "basket", "demo", "review", "payment"]
for row in 0..<46 {
    let line = (0..<14).map { _ in words[random(words.count)] }.joined(separator: " ")
    text("\(row + 1). \(line)", 40, 150 + row * 28, 19, NSColor(white: CGFloat(random(50)) / 100, alpha: 1))
}
// A photo compresses badly; this block stands in for one.
let side = 760, bytes = context.data!.assumingMemoryBound(to: UInt8.self), stride = context.bytesPerRow
for y in 0..<min(side, height - 200) {
    for x in 0..<side {
        let p = (y + 160) * stride + (x + width - side - 60) * 4
        bytes[p] = UInt8(clamping: x * 255 / side + random(24))
        bytes[p + 1] = UInt8(clamping: y * 255 / side + random(24))
        bytes[p + 2] = UInt8(clamping: 90 + random(60))
        bytes[p + 3] = 255
    }
}
let file = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(file, context.makeImage()!, nil)
precondition(CGImageDestinationFinalize(file))
