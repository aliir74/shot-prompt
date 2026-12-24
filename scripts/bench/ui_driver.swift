import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import QuartzCore

// End-to-end macOS ShotPrompt UI benchmark & visual demo driver.
// Drives an isolated .app copy of any ShotPrompt release binary (baseline or optimized)
// on the Built-in Retina Display using synthetic fixtures and a fake t3-dispatch.

func nowMs() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000.0
}

struct TraceEvent {
    let tsMs: Double
    let line: String
}

final class TraceLog {
    private let lock = NSLock()
    private var events: [TraceEvent] = []
    private var hitches: [Double] = []
    private var allStderr: [String] = []

    func append(_ rawLine: String) {
        lock.lock()
        allStderr.append(rawLine)
        if rawLine.hasPrefix("trace ") {
            let rest = rawLine.dropFirst(6)
            if let sp = rest.firstIndex(of: " ") {
                let tsStr = String(rest[..<sp])
                let stage = String(rest[rest.index(after: sp)...])
                if let ts = Double(tsStr) {
                    events.append(TraceEvent(tsMs: ts, line: stage))
                    if stage.hasPrefix("hitch "), let ms = Double(stage.dropFirst(6)) {
                        hitches.append(ms)
                    }
                }
            }
        }
        lock.unlock()
    }

    func count() -> Int {
        lock.lock(); defer { lock.unlock() }
        return events.count
    }

    func hitchSnapshot() -> [Double] {
        lock.lock(); defer { lock.unlock() }
        return hitches
    }

    func firstEvent(since index: Int, matching predicate: (String) -> Bool) -> (Int, TraceEvent)? {
        lock.lock(); defer { lock.unlock() }
        guard index < events.count else { return nil }
        for i in index..<events.count {
            if predicate(events[i].line) { return (i, events[i]) }
        }
        return nil
    }

    func waitFor(since index: Int, timeoutMs: Double, matching predicate: (String) -> Bool) -> (Int, TraceEvent)? {
        let deadline = nowMs() + timeoutMs
        while nowMs() < deadline {
            if let hit = firstEvent(since: index, matching: predicate) { return hit }
            usleep(500)
        }
        return firstEvent(since: index, matching: predicate)
    }

    func eventsSince(_ index: Int) -> [TraceEvent] {
        lock.lock(); defer { lock.unlock() }
        guard index < events.count else { return [] }
        return Array(events[index...])
    }

    func stderrTail(_ n: Int = 40) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(allStderr.suffix(n))
    }
}

// MARK: - Accessibility helpers

func axAttr(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    var val: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success ? val : nil
}

func axString(_ el: AXUIElement, _ attr: String) -> String? {
    axAttr(el, attr) as? String
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    (axAttr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

func axWindows(_ app: AXUIElement) -> [AXUIElement] {
    (axAttr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
}

func axFindFirst(_ root: AXUIElement, role: String, maxNodes: Int = 300) -> AXUIElement? {
    var queue: [AXUIElement] = [root]
    var idx = 0
    while idx < queue.count && idx < maxNodes {
        let cur = queue[idx]
        idx += 1
        if axString(cur, kAXRoleAttribute) == role { return cur }
        queue.append(contentsOf: axChildren(cur))
    }
    return nil
}

func axRowTexts(_ row: AXUIElement) -> [String] {
    var out: [String] = []
    var queue: [AXUIElement] = [row]
    var idx = 0
    while idx < queue.count && idx < 40 {
        let cur = queue[idx]
        idx += 1
        if axString(cur, kAXRoleAttribute) == kAXStaticTextRole,
           let v = axString(cur, kAXValueAttribute), !v.isEmpty {
            out.append(v)
        }
        queue.append(contentsOf: axChildren(cur))
    }
    return out
}

struct PickerSnapshot {
    let rowCount: Int
    let selectedCount: Int
    let firstRowTexts: [[String]]
    let selectedTexts: [String]
}

func inspectPickerTable(_ app: AXUIElement) -> PickerSnapshot? {
    for win in axWindows(app) {
        if let table = axFindFirst(win, role: kAXTableRole) {
            let rows = (axAttr(table, kAXRowsAttribute) as? [AXUIElement]) ?? []
            let selected = (axAttr(table, kAXSelectedRowsAttribute) as? [AXUIElement]) ?? []
            let sampleRows = rows.prefix(6).map(axRowTexts)
            let selTexts = selected.first.map(axRowTexts) ?? []
            return PickerSnapshot(rowCount: rows.count, selectedCount: selected.count,
                                  firstRowTexts: sampleRows, selectedTexts: selTexts)
        }
    }
    return nil
}

// MARK: - Keyboard posting (layout-independent)

let keyMap: [Character: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
    "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
    "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
    "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
    " ": 49,
]

func postKey(pid: pid_t, keyCode: CGKeyCode, unicode: String? = nil, flags: CGEventFlags = []) {
    let src = CGEventSource(stateID: .hidSystemState)
    for down in [true, false] {
        guard let ev = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: down) else { continue }
        ev.flags = flags
        if let u = unicode {
            let utf16 = Array(u.utf16)
            ev.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
        }
        ev.postToPid(pid)
    }
}

func postText(pid: pid_t, _ text: String, interKeyUs: useconds_t = 0) {
    for ch in text {
        let lower = Character(ch.lowercased())
        let code = keyMap[lower] ?? 0
        let flags: CGEventFlags = ch.isUppercase ? .maskShift : []
        postKey(pid: pid, keyCode: code, unicode: String(ch), flags: flags)
        if interKeyUs > 0 { usleep(interKeyUs) }
    }
}

// MARK: - Capture staging

func stageCapture(sourcePNG: URL, into captureDir: URL, name: String, topLeftRect: [Double]) throws -> (URL, Double) {
    let tmp = captureDir.appendingPathComponent(".tmp-\(UUID().uuidString).png")
    let dest = captureDir.appendingPathComponent(name)
    try? FileManager.default.removeItem(at: dest)
    let bytes = try Data(contentsOf: sourcePNG)
    try bytes.write(to: tmp)
    let flag = Data([1])
    _ = flag.withUnsafeBytes { setxattr(tmp.path, "com.apple.metadata:kMDItemIsScreenCapture", $0.baseAddress, $0.count, 0, 0) }
    let plist = try PropertyListSerialization.data(fromPropertyList: topLeftRect, format: .binary, options: 0)
    _ = plist.withUnsafeBytes { setxattr(tmp.path, "com.apple.metadata:kMDItemScreenCaptureGlobalRect", $0.baseAddress, $0.count, 0, 0) }
    // Atomic rename mirrors macOS screenshot delivery.
    let ts = nowMs()
    guard rename(tmp.path, dest.path) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    return (dest, ts)
}

func builtInDisplayInfo() -> (screen: NSScreen?, displayTopLeft: CGRect, captureRect: [Double]) {
    let screens = NSScreen.screens
    guard let primary = screens.first else {
        return (nil, CGRect(x: 0, y: 0, width: 1512, height: 982), [100, 100, 640, 360])
    }
    let primaryH = primary.frame.height
    // Pick Built-in Retina Display if present, else last screen
    let target = screens.first(where: { $0.localizedName.localizedCaseInsensitiveContains("built-in") })
        ?? (screens.count > 1 ? screens[1] : primary)
    let f = target.frame
    let tl = CGRect(x: f.origin.x, y: primaryH - (f.origin.y + f.size.height), width: f.size.width, height: f.size.height)
    let cap: [Double] = [Double(tl.minX + 120), Double(tl.minY + 90), 640.0, 360.0]
    return (target, tl, cap)
}

func makeIsolatedBundle(binary: URL, bundleDir: URL, bundleID: String) throws -> URL {
    try? FileManager.default.removeItem(at: bundleDir)
    let macosDir = bundleDir.appendingPathComponent("Contents/MacOS")
    try FileManager.default.createDirectory(at: macosDir, withIntermediateDirectories: true)
    let destBin = macosDir.appendingPathComponent("ShotPrompt")
    try FileManager.default.copyItem(at: binary, to: destBin)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destBin.path)
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
      <key>CFBundleExecutable</key><string>ShotPrompt</string>
      <key>CFBundleIdentifier</key><string>\(bundleID)</string>
      <key>CFBundleName</key><string>ShotPromptBench</string>
      <key>CFBundlePackageType</key><string>APPL</string>
      <key>CFBundleShortVersionString</key><string>0.0.1</string>
      <key>LSUIElement</key><true/>
    </dict></plist>
    """
    try plist.write(to: bundleDir.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
    return destBin
}

struct DispatchRecord: Decodable {
    let arrival_ms: Double
    let pid: Int
    let argv: [String]
}

func readDispatches(from url: URL) -> [DispatchRecord] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    let dec = JSONDecoder()
    return text.split(separator: "\n").compactMap { line in
        try? dec.decode(DispatchRecord.self, from: Data(line.utf8))
    }
}

struct SampleResult: Encodable {
    let index: Int
    let is_cold: Bool
    let capture_to_file_written_ms: Double
    let capture_to_icon_ready_ms: Double
    let key_to_composer_ready_ms: Double
    let capture_to_composer_ready_ms: Double
    let typing_max_change_ms: Double
    let picker_open_to_usable_ms: Double
    let query_typo_to_rows_ms: Double
    let query_typo_to_selectable_ms: Double
    let query_direct_to_rows_ms: Double
    let query_direct_to_selectable_ms: Double
    let enter_to_send_start_ms: Double
    let enter_to_dispatch_handoff_ms: Double
    let enter_to_deliver_done_ms: Double
    let hitches_ms: [Double]
    let routed_thread: String
    let routed_prompt_ok: Bool
    let routed_image_ok: Bool
}

struct SummaryStat: Encodable {
    let cold_ms: Double
    let median_ms: Double
    let p95_ms: Double
    let min_ms: Double
    let max_ms: Double
}

struct BenchReport: Encodable {
    let label: String
    let binary: String
    let display_top_left: [Double]
    let warm_count: Int
    let summary: [String: SummaryStat]
    let total_hitches_warm: Int
    let max_hitch_warm_ms: Double
    let samples: [SampleResult]
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    if sorted.count == 1 { return sorted[0] }
    let idx = p * Double(sorted.count - 1)
    let lo = Int(floor(idx))
    let hi = Int(ceil(idx))
    if lo == hi { return sorted[lo] }
    return sorted[lo] + (sorted[hi] - sorted[lo]) * (idx - Double(lo))
}

func summarize(_ samples: [SampleResult], _ kp: KeyPath<SampleResult, Double>) -> SummaryStat {
    let cold: Double = samples.first?[keyPath: kp] ?? -1
    let warm = samples.dropFirst().map { $0[keyPath: kp] }.filter { $0 >= 0 }.sorted()
    return SummaryStat(
        cold_ms: cold,
        median_ms: percentile(warm, 0.5),
        p95_ms: percentile(warm, 0.95),
        min_ms: warm.first ?? -1,
        max_ms: warm.last ?? -1
    )
}

// MARK: - Main runner

func argValue(_ flag: String) -> String? {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func runBench() throws {
    guard let binaryPath = argValue("--binary"),
          let fixturePath = argValue("--fixtures"),
          let outPath = argValue("--out") else {
        fputs("usage: ui_driver --binary <bin> --fixtures <dir> --out <json> [--label name] [--samples 12] [--bundle-id id] [--visual-dir dir]\n", stderr)
        exit(2)
    }
    let label = argValue("--label") ?? "run"
    let warmSamples = Int(argValue("--samples") ?? "12") ?? 12
    let bundleID = argValue("--bundle-id") ?? "io.github.aliir74.shot-prompt.bench-\(label)"
    let visualDir = argValue("--visual-dir").map { URL(fileURLWithPath: $0) }
    let modeVisual = visualDir != nil

    let fixtures = URL(fileURLWithPath: fixturePath)
    let pngURL = fixtures.appendingPathComponent("capture_2560x1440.png")
    let dbURL = fixtures.appendingPathComponent("statev2.sqlite")
    let fakeDispatch = fixtures.appendingPathComponent("bin/t3-dispatch")
    let defaultCwd = fixtures.appendingPathComponent("projects/alpha/checkout-web")

    let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("shotprompt-ui-bench-\(UUID().uuidString)")
    let captureDir = workDir.appendingPathComponent("captures")
    let dispatchLog = workDir.appendingPathComponent("dispatch.jsonl")
    let bundleDir = workDir.appendingPathComponent("ShotPromptBench.app")
    try FileManager.default.createDirectory(at: captureDir, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: workDir)
        let del = Process()
        del.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        del.arguments = ["delete", bundleID]
        del.standardOutput = FileHandle.nullDevice
        del.standardError = FileHandle.nullDevice
        try? del.run()
        del.waitUntilExit()
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let execURL = try makeIsolatedBundle(binary: URL(fileURLWithPath: binaryPath), bundleDir: bundleDir, bundleID: bundleID)
    let (targetScreen, displayRect, capRect) = builtInDisplayInfo()

    // In visual capture mode, put a clean solid backdrop window on the Built-in display
    // below ShotPrompt's floating panels so no personal desktop clutter can appear in frame.
    var backdrop: NSWindow?
    if modeVisual, let screen = targetScreen {
        let win = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.level = .normal
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.backgroundColor = NSColor(srgbRed: 0.08, green: 0.10, blue: 0.14, alpha: 1.0)
        win.isOpaque = true
        win.hasShadow = false
        win.ignoresMouseEvents = true
        let title = NSTextField(labelWithString: "ShotPrompt Demo · \(label.uppercased()) · 2560×1440 PNG · 120 projects · 2,000 threads")
        title.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        title.textColor = NSColor.white.withAlphaComponent(0.55)
        title.frame = NSRect(x: 32, y: screen.frame.height - 54, width: 760, height: 24)
        win.contentView?.addSubview(title)
        win.orderFrontRegardless()
        win.display()
        backdrop = win
    }
    defer { backdrop?.orderOut(nil) }

    // Launch isolated ShotPrompt binary
    let proc = Process()
    proc.executableURL = execURL
    proc.arguments = [
        "-welcomed", "YES",
        "-showMenuBarIcon", "NO",
        "-target", "command",
        "-mirrorReplies", "NO",
        "-typeToOpen", "YES",
        "-pasteIntoT3", "NO",
        "-contextApp", "NO",
        "-contextTitle", "NO",
        "-contextURL", "NO",
        "-contextElement", "NO",
        "-contextWindowShot", "NO",
        "-contextAutoProject", "NO",
        "-lastTargetMinutes", "0",
    ]
    var env = ProcessInfo.processInfo.environment
    env["SHOT_PROMPT_TRACE"] = "1"
    env["SHOT_PROMPT_CAPTURE_DIR"] = captureDir.path
    env["SHOT_PROMPT_T3_DB"] = dbURL.path
    env["SHOT_PROMPT_DISPATCH"] = fakeDispatch.path
    env["SHOT_PROMPT_CWD"] = defaultCwd.path
    env["SHOT_PROMPT_BENCH_DISPATCH_LOG"] = dispatchLog.path
    proc.environment = env

    let stderrPipe = Pipe()
    proc.standardError = stderrPipe
    proc.standardOutput = FileHandle.nullDevice

    let traceLog = TraceLog()
    let readerGroup = DispatchGroup()
    readerGroup.enter()
    DispatchQueue.global(qos: .userInteractive).async {
        let fh = stderrPipe.fileHandleForReading
        var buf = Data()
        while true {
            let chunk = fh.availableData
            if chunk.isEmpty { break }
            buf.append(chunk)
            while let nl = buf.firstIndex(of: 0x0A) {
                let lineData = buf.prefix(upTo: nl)
                buf.removeSubrange(...nl)
                if let s = String(data: lineData, encoding: .utf8) {
                    traceLog.append(s)
                }
            }
        }
        readerGroup.leave()
    }

    try proc.run()
    defer {
        if proc.isRunning { proc.terminate() }
        proc.waitUntilExit()
        readerGroup.wait()
    }

    let pid = proc.processIdentifier
    let appAX = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(appAX, 1.0)

    // Wait for launch + 1.4s warm-up timer in main.swift (which fires at +1.0s)
    // Wait: for cold sample 0, should we wait past the 1s launch warm-up (realistic everyday first use after app has started at login)?
    // YES! ShotPrompt runs as a background LaunchAgent; "first use" is the first screenshot taken after launch warm-up completes.
    usleep(1_600_000)

    if modeVisual, let vdir = visualDir {
        try FileManager.default.createDirectory(at: vdir, withIntermediateDirectories: true)
        let rx = Int(displayRect.minX), ry = Int(displayRect.minY)
        let rw = Int(displayRect.width), rh = Int(displayRect.height)

        func snap(_ name: String) {
            let sc = Process()
            sc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            sc.arguments = ["-x", "-R\(rx),\(ry),\(rw),\(rh)", vdir.appendingPathComponent(name).path]
            try? sc.run()
            sc.waitUntilExit()
        }

        // Start screen recording on built-in display for 9 seconds
        let rec = Process()
        rec.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        rec.arguments = ["-x", "-v", "-V", "9", "-R\(rx),\(ry),\(rw),\(rh)", vdir.appendingPathComponent("\(label).mp4").path]
        try rec.run()
        usleep(400_000)

        let idx0 = traceLog.count()
        _ = try stageCapture(sourcePNG: pngURL, into: captureDir, name: "SCR-demo-visual.png", topLeftRect: capRect)
        _ = traceLog.waitFor(since: idx0, timeoutMs: 5000) { $0 == "show runloop free" }
        usleep(450_000)
        snap("\(label)-1-icon.png")

        // Type prompt to open composer
        postText(pid: pid, "Fix checkout total rounding", interKeyUs: 25_000)
        usleep(350_000)
        snap("\(label)-2-composer.png")

        // Open target picker
        postKey(pid: pid, keyCode: 48) // Tab
        usleep(500_000)
        snap("\(label)-3-picker.png")

        // Type fuzzy typo query
        postText(pid: pid, "chcekout", interKeyUs: 30_000)
        usleep(700_000)
        snap("\(label)-4-search.png")

        // Pick top thread
        postKey(pid: pid, keyCode: 36) // Return picks thread
        usleep(400_000)
        snap("\(label)-5-picked.png")

        // Send prompt
        postKey(pid: pid, keyCode: 36) // Return sends
        usleep(500_000)
        snap("\(label)-6-sent.png")

        rec.waitUntilExit()
        fputs("visual demo \(label) captured to \(vdir.path)\n", stderr)
        return
    }

    let totalRuns = 1 + warmSamples
    var results: [SampleResult] = []

    for runIdx in 0..<totalRuns {
        let hitchesBefore = traceLog.hitchSnapshot().count
        let idxStart = traceLog.count()

        // 1. Stage screenshot atomically -> capture available
        let imgName = String(format: "SCR-bench-%03d.png", runIdx)
        let (imgURL, tCaptureAvail) = try stageCapture(sourcePNG: pngURL, into: captureDir, name: imgName, topLeftRect: capRect)

        guard let (_, evFileWritten) = traceLog.waitFor(since: idxStart, timeoutMs: 5000, matching: { $0 == "file written" }),
              let (idxIcon, evIconFree) = traceLog.waitFor(since: idxStart, timeoutMs: 5000, matching: { $0 == "show runloop free" }) else {
            fputs("ERROR: timeout waiting for icon on sample \(runIdx). stderr:\n\(traceLog.stderrTail().joined(separator: "\n"))\n", stderr)
            exit(1)
        }
        let tIconReady = evIconFree.tsMs

        // 2. Immediately send first key ('F') to open composer right as icon appears (fast-typist test)
        let tFirstKey = nowMs()
        postKey(pid: pid, keyCode: 3, unicode: "F", flags: .maskShift)

        guard let (idxPanel, evPanelFree) = traceLog.waitFor(since: idxIcon, timeoutMs: 10000, matching: { $0 == "panel runloop free" }) else {
            fputs("ERROR: timeout waiting for panel on sample \(runIdx). stderr:\n\(traceLog.stderrTail().joined(separator: "\n"))\n", stderr)
            exit(1)
        }
        let tComposerReady = evPanelFree.tsMs

        // 3. Type remaining prompt characters
        let idxTypeStart = traceLog.count()
        postText(pid: pid, "ix checkout total", interKeyUs: 8_000)
        usleep(60_000)
        let typeEvents = traceLog.eventsSince(idxTypeStart)
        var maxTypeMs = 0.0
        var lastChangeStart: Double?
        for e in typeEvents {
            if e.line == "text change start" { lastChangeStart = e.tsMs }
            else if e.line == "text change end", let s = lastChangeStart {
                maxTypeMs = max(maxTypeMs, e.tsMs - s)
                lastChangeStart = nil
            }
        }

        // 4. Open picker (Tab) -> wait until AXTable shows usable destination rows
        let tTab = nowMs()
        postKey(pid: pid, keyCode: 48) // Tab
        var tPickerUsable = -1.0
        let tabDeadline = nowMs() + 10_000
        while nowMs() < tabDeadline {
            if let snap = inspectPickerTable(appAX), snap.rowCount >= 4 {
                tPickerUsable = nowMs()
                break
            }
            usleep(500)
        }
        guard tPickerUsable > 0 else {
            fputs("ERROR: timeout waiting for picker rows on sample \(runIdx)\n", stderr)
            exit(1)
        }

        // 5a. Query typo ("chcekout") -> measure rows visible & selectable
        let tQueryTypo = nowMs()
        postText(pid: pid, "chcekout", interKeyUs: 0)
        var tTypoRows = -1.0
        var tTypoSel = -1.0
        let q1Deadline = nowMs() + 10_000
        while nowMs() < q1Deadline {
            if let snap = inspectPickerTable(appAX) {
                let hasCheckout = snap.firstRowTexts.contains { texts in
                    texts.contains { $0.localizedCaseInsensitiveContains("checkout") }
                }
                if hasCheckout && tTypoRows < 0 { tTypoRows = nowMs() }
                let selCheckout = snap.selectedTexts.contains { $0.localizedCaseInsensitiveContains("checkout") }
                if hasCheckout && selCheckout {
                    tTypoSel = nowMs()
                    break
                }
            }
            usleep(500)
        }

        // Clear search field (Cmd+A, Delete)
        postKey(pid: pid, keyCode: 0, unicode: "a", flags: .maskCommand)
        usleep(15_000)
        postKey(pid: pid, keyCode: 51) // Backspace
        usleep(80_000)

        // 5b. Direct query ("wholesale") -> measure rows visible & selectable
        let tQueryDirect = nowMs()
        postText(pid: pid, "wholesale", interKeyUs: 0)
        var tDirectRows = -1.0
        var tDirectSel = -1.0
        let q2Deadline = nowMs() + 10_000
        while nowMs() < q2Deadline {
            if let snap = inspectPickerTable(appAX) {
                let hasWholesale = snap.firstRowTexts.contains { texts in
                    texts.contains { $0.localizedCaseInsensitiveContains("wholesale") }
                }
                if hasWholesale && tDirectRows < 0 { tDirectRows = nowMs() }
                let selWholesale = snap.selectedTexts.contains { $0.localizedCaseInsensitiveContains("wholesale") }
                if hasWholesale && selWholesale {
                    tDirectSel = nowMs()
                    break
                }
            }
            usleep(500)
        }

        // 6. Press Return to pick the selected thread ("Fix checkout total calculation for wholesale orders")
        postKey(pid: pid, keyCode: 36)
        let closeDeadline = nowMs() + 5000
        while nowMs() < closeDeadline {
            if inspectPickerTable(appAX) == nil { break }
            usleep(500)
        }
        usleep(50_000)

        // 7. Press Return in compose panel -> measure Enter -> local dispatch handoff
        let dispatchesBefore = readDispatches(from: dispatchLog).filter { $0.argv.contains("--image") }.count
        let idxSend = traceLog.count()
        let tEnter = nowMs()
        postKey(pid: pid, keyCode: 36)

        guard let (_, evSendStart) = traceLog.waitFor(since: idxSend, timeoutMs: 10_000, matching: { $0 == "send start" }),
              let (_, evDeliverDone) = traceLog.waitFor(since: idxSend, timeoutMs: 10_000, matching: { $0.hasPrefix("deliver done") }) else {
            fputs("ERROR: timeout waiting for send/deliver on sample \(runIdx). stderr:\n\(traceLog.stderrTail().joined(separator: "\n"))\n", stderr)
            exit(1)
        }

        // Wait briefly for fake dispatcher log flush (already flushed before process exit!)
        let sendRecords = readDispatches(from: dispatchLog).filter { $0.argv.contains("--image") }
        guard sendRecords.count > dispatchesBefore, let rec = sendRecords.last else {
            fputs("ERROR: no fake dispatch record logged on sample \(runIdx)\n", stderr)
            exit(1)
        }

        // Verify routing, prompt text, and image path!
        var routedThread = ""
        if let ti = rec.argv.firstIndex(of: "--thread"), ti + 1 < rec.argv.count {
            routedThread = rec.argv[ti + 1]
        }
        let promptOk = rec.argv.last == "Fix checkout total"
        let imageOk = rec.argv.contains(imgURL.path)

        let allHitches = traceLog.hitchSnapshot()
        let runHitches = Array(allHitches.dropFirst(hitchesBefore))

        let sample = SampleResult(
            index: runIdx,
            is_cold: runIdx == 0,
            capture_to_file_written_ms: max(0, evFileWritten.tsMs - tCaptureAvail),
            capture_to_icon_ready_ms: max(0, tIconReady - tCaptureAvail),
            key_to_composer_ready_ms: max(0, tComposerReady - tFirstKey),
            capture_to_composer_ready_ms: max(0, tComposerReady - tCaptureAvail),
            typing_max_change_ms: maxTypeMs,
            picker_open_to_usable_ms: max(0, tPickerUsable - tTab),
            query_typo_to_rows_ms: tTypoRows > 0 ? max(0, tTypoRows - tQueryTypo) : -1,
            query_typo_to_selectable_ms: tTypoSel > 0 ? max(0, tTypoSel - tQueryTypo) : -1,
            query_direct_to_rows_ms: tDirectRows > 0 ? max(0, tDirectRows - tQueryDirect) : -1,
            query_direct_to_selectable_ms: tDirectSel > 0 ? max(0, tDirectSel - tQueryDirect) : -1,
            enter_to_send_start_ms: max(0, evSendStart.tsMs - tEnter),
            enter_to_dispatch_handoff_ms: max(0, rec.arrival_ms - tEnter),
            enter_to_deliver_done_ms: max(0, evDeliverDone.tsMs - tEnter),
            hitches_ms: runHitches,
            routed_thread: routedThread,
            routed_prompt_ok: promptOk,
            routed_image_ok: imageOk
        )
        results.append(sample)

        // Dismiss the "Added to" notice cleanly (Esc or wait for dismiss) before next sample
        // Notice panel has keyable=false and closes after addedNoticeSeconds (2s); wait for dismiss trace!
        _ = traceLog.waitFor(since: idxPanel, timeoutMs: 4000, matching: { $0 == "dismiss" })
        // Give app 150ms idle between warm cycles (so spare panel rebuild finishes if scheduled after dismiss)
        usleep(150_000)
    }

    let warm = Array(results.dropFirst())
    let warmHitches = warm.flatMap(\.hitches_ms)
    let summary: [String: SummaryStat] = [
        "capture_to_file_written_ms": summarize(results, \.capture_to_file_written_ms),
        "capture_to_icon_ready_ms": summarize(results, \.capture_to_icon_ready_ms),
        "key_to_composer_ready_ms": summarize(results, \.key_to_composer_ready_ms),
        "capture_to_composer_ready_ms": summarize(results, \.capture_to_composer_ready_ms),
        "typing_max_change_ms": summarize(results, \.typing_max_change_ms),
        "picker_open_to_usable_ms": summarize(results, \.picker_open_to_usable_ms),
        "query_typo_to_rows_ms": summarize(results, \.query_typo_to_rows_ms),
        "query_typo_to_selectable_ms": summarize(results, \.query_typo_to_selectable_ms),
        "query_direct_to_rows_ms": summarize(results, \.query_direct_to_rows_ms),
        "query_direct_to_selectable_ms": summarize(results, \.query_direct_to_selectable_ms),
        "enter_to_send_start_ms": summarize(results, \.enter_to_send_start_ms),
        "enter_to_dispatch_handoff_ms": summarize(results, \.enter_to_dispatch_handoff_ms),
        "enter_to_deliver_done_ms": summarize(results, \.enter_to_deliver_done_ms),
    ]
    let report = BenchReport(
        label: label,
        binary: binaryPath,
        display_top_left: [Double(displayRect.minX), Double(displayRect.minY), Double(displayRect.width), Double(displayRect.height)],
        warm_count: warm.count,
        summary: summary,
        total_hitches_warm: warmHitches.count,
        max_hitch_warm_ms: warmHitches.max() ?? 0,
        samples: results
    )
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try enc.encode(report).write(to: URL(fileURLWithPath: outPath))
    fputs("wrote \(outPath)\n", stderr)
}

do {
    try runBench()
} catch {
    fputs("FATAL: \(error)\n", stderr)
    exit(1)
}
