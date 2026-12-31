import CoreGraphics
import Foundation

// macOS tags every screenshot file with this extended attribute: its own
// Cmd+Shift+3/4/5 captures, and tools that save like it (Shottr does).
public let screenCaptureAttribute = "com.apple.metadata:kMDItemIsScreenCapture"
// macOS's own captures also say where on screen they were: [x, y, width,
// height] in points, top-left origin across all screens.
public let screenCaptureRectAttribute = "com.apple.metadata:kMDItemScreenCaptureGlobalRect"
// A screenshot older than this when it shows up was moved or copied in, not just taken.
public let captureMaxAge: TimeInterval = 60

// An image file that is not hidden: macOS writes a capture under a hidden
// ".Screenshot…" name first, then renames it. HEIC is macOS's HDR capture format.
public func isImageName(_ name: String) -> Bool {
    let types = [".png", ".jpg", ".jpeg", ".heic"]
    return !name.hasPrefix(".") && types.contains { name.lowercased().hasSuffix($0) }
}

// The value of an extended attribute, or nil when the file has none.
public func extendedAttribute(_ name: String, of url: URL) -> Data? {
    readAttribute { buffer, count in getxattr(url.path, name, buffer, count, 0, 0) }
}

// An attribute may change between the size query and the read.
func readAttribute(_ readBytes: (UnsafeMutableRawPointer?, Int) -> Int) -> Data? {
    let size = readBytes(nil, 0)
    guard size >= 0 else { return nil }
    var data = Data(count: size)
    let read = data.withUnsafeMutableBytes { readBytes($0.baseAddress, size) }
    return read == size ? data : nil
}

// A screenshot: Shottr's SCR-* name (its "Auto" format saves photo-heavy
// ones as JPEG), or any image tagged as a screen capture.
public func isCapture(_ url: URL) -> Bool {
    let name = url.lastPathComponent
    guard isImageName(name) else { return false }
    return name.hasPrefix("SCR-") || extendedAttribute(screenCaptureAttribute, of: url) != nil
}

// Where a macOS capture was, from its rect attribute; nil for other tools.
public func captureRect(attribute data: Data?) -> CGRect? {
    guard let data,
        let v = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Double],
        v.count == 4, v[2] > 0, v[3] > 0
    else { return nil }
    return CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
}

public func creationDate(_ url: URL) -> Date? {
    try? FileManager.default.attributesOfItem(atPath: url.path)[.creationDate] as? Date
}

// Whether a file was made recently enough to be a capture just taken.
public func isFresh(created: Date?, now: Date) -> Bool {
    guard let created else { return false }
    return now.timeIntervalSince(created) < captureMaxAge
}

public func listImages(in dir: URL) -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return names.filter(isImageName)
}

// The images that were not there before.
public func newImages(current: Set<String>, known: Set<String>) -> [String] {
    current.subtracting(known).sorted()
}

// Where macOS saves screenshots: the screencapture "location" setting
// (`defaults read com.apple.screencapture location`), else the Desktop.
public func screenshotFolder(location: String?, home: URL) -> URL {
    guard let loc = location?.trimmingCharacters(in: .whitespaces), !loc.isEmpty else {
        return home.appendingPathComponent("Desktop")
    }
    let expanded = loc.hasPrefix("~") ? home.path + loc.dropFirst() : loc
    return URL(fileURLWithPath: expanded)
}

// Each folder once, in order, by its standardized path.
public func uniqueFolders(_ folders: [URL]) -> [URL] {
    var seen = Set<String>()
    return folders.filter { seen.insert($0.standardizedFileURL.path).inserted }
}

public enum WriteCheck: Equatable {
    case ready, giveUp, retry
}

// The tool can still be writing when the directory event fires: a file is
// ready once it ends in its format's end marker (`complete`), or once its
// size is non-zero and has held for `needed` checks in a row (`steady`
// counts them, this one included). After maxTries it is taken as it is,
// or dropped if still empty.
public func writeCheck(
    size: Int, lastSize: Int, tries: Int, maxTries: Int, complete: Bool = false,
    steady: Int = 1, needed: Int = 1
) -> WriteCheck {
    let settled = size == lastSize && steady >= needed
    guard size > 0 && (complete || settled) || tries > maxTries else { return .retry }
    return size > 0 ? .ready : .giveUp
}

// The last bytes of a whole PNG (its IEND chunk and that chunk's CRC) and of a whole JPEG.
let pngEnd: [UInt8] = [0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]
let jpegEnd: [UInt8] = [0xFF, 0xD9]

// Whether these last bytes of a file end a PNG or JPEG. HEIC has no end
// marker, so it waits for its size to settle.
public func endsImage(_ tail: [UInt8]) -> Bool {
    tail.count >= pngEnd.count && Array(tail.suffix(pngEnd.count)) == pngEnd
        || tail.count >= jpegEnd.count && Array(tail.suffix(jpegEnd.count)) == jpegEnd
}

// The last `count` bytes of a file; empty when it cannot be read.
public func fileTail(_ url: URL, count: Int = 8) -> [UInt8] {
    let fd = open(url.path, O_RDONLY)
    defer { close(fd) }
    var bytes = [UInt8](repeating: 0, count: count)
    let end = lseek(fd, 0, SEEK_END)
    let read = end < off_t(count) ? -1 : pread(fd, &bytes, count, end - off_t(count))
    return read == count ? bytes : []
}

public func fileSize(_ url: URL) -> Int {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
}

public enum WatchError: Error, Equatable {
    case cannotOpen(String)
}

// Watches a folder and calls onCapture once a new screenshot is fully written.
public final class CaptureWatcher {
    public let directory: URL
    public var onCapture: (URL) -> Void = { _ in }
    let pollInterval: TimeInterval
    let maxTries: Int
    // Without an end marker, the size must hold this many checks in a row
    // (150 ms at 50 ms a check), as long as one 150 ms check took before.
    let steadyChecks: Int
    var known = Set<String>()
    private var source: DispatchSourceFileSystemObject?
    // Directory events and delayed write checks belong to one run, even across a quick restart.
    private var generation = UUID()

    // A capture that is not whole yet is checked every 50 ms, for 3 seconds at most.
    public init(directory: URL, pollInterval: TimeInterval = 0.05, maxTries: Int = 60, steadyChecks: Int = 3) {
        self.directory = directory
        self.pollInterval = pollInterval
        self.maxTries = maxTries
        self.steadyChecks = steadyChecks
    }

    deinit { stop() }

    public func start() throws {
        stop()
        let run = generation
        known = Set(listImages(in: directory))
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { throw WatchError.cannotOpen(directory.path) }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        src.setEventHandler { [weak self] in
            if let self, self.generation == run { self.scan() }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }

    public func stop() {
        generation = UUID()
        source?.cancel()
        source = nil
    }

    func scan() {
        let current = Set(listImages(in: directory))
        let added = newImages(current: current, known: known)
        known = current
        let run = generation
        for name in added {
            // An earlier callback can stop or restart monitoring synchronously.
            guard generation == run else { return }
            waitUntilWritten(directory.appendingPathComponent(name), lastSize: -1, tries: 0, steady: 0)
        }
    }

    func waitUntilWritten(_ url: URL, lastSize: Int, tries: Int, steady: Int) {
        let size = fileSize(url)
        let steady = size == lastSize ? steady + 1 : 0
        // A whole image goes at once, unless it is not tagged as a capture
        // yet: a tool may tag it after the bytes land, so that one waits as before.
        let complete = endsImage(fileTail(url)) && isCapture(url)
        switch writeCheck(
            size: size, lastSize: lastSize, tries: tries, maxTries: maxTries, complete: complete,
            steady: steady, needed: steadyChecks)
        {
        case .ready:
            // Checked once written: a tool may tag the file after the bytes land.
            if isCapture(url) && isFresh(created: creationDate(url), now: Date()) { onCapture(url) }
        case .giveUp:
            return
        case .retry:
            let run = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) { [weak self] in
                guard let self, self.generation == run else { return }
                self.waitUntilWritten(url, lastSize: size, tries: tries + 1, steady: steady)
            }
        }
    }
}
