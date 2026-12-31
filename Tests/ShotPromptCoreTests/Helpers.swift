import ImageIO
import UniformTypeIdentifiers
import XCTest

// A fresh folder under the system temp dir, removed when the test ends.
func makeTempDir(_ test: XCTestCase) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShotPromptTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    test.addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    // Resolve /var -> /private/var so paths compare equal to what the code sees.
    return dir.resolvingSymlinksInPath()
}

// Lets delayed work run where no result shows that it has. GitHub's shared Macs can stall
// for longer than the work's own delay, so they get four times as long.
func pause(_ seconds: TimeInterval) {
    let slow = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"
    spin(until: { false }, timeout: slow ? seconds * 4 : seconds)
}

// Runs the main run loop until the condition holds or the timeout passes.
func spin(until condition: () -> Bool, timeout: TimeInterval = 10) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}

// A tiny opaque image of the given type.
func writeImage(_ type: UTType, to url: URL, width: Int = 4) {
    let ctx = CGContext(
        data: nil, width: width, height: 3, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: 3))
    let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    XCTAssertTrue(CGImageDestinationFinalize(dest))
}
