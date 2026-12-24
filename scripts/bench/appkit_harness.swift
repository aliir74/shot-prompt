// AppKit in-process release benchmark & visual snapshot harness.
// Appended to an unmodified copy of Apps/macOS/Sources/main.swift (with top-level app.run() replaced)
// so it executes the exact Controller, TargetPopup, ModelBar, CaptureWatcher and ShotPromptCore
// in release (-O) mode with zero modifications to baseline logic.

import AppKit
import Foundation
import QuartzCore

private func benchNowMs() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000.0
}

private func benchPercentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return -1 }
    if sorted.count == 1 { return sorted[0] }
    let idx = p * Double(sorted.count - 1)
    let lo = Int(floor(idx))
    let hi = Int(ceil(idx))
    if lo == hi { return sorted[lo] }
    return sorted[lo] + (sorted[hi] - sorted[lo]) * (idx - Double(lo))
}

private struct BenchDispatchRec: Decodable {
    let arrival_ms: Double
    let pid: Int
    let argv: [String]
}

private func benchReadDispatches(_ url: URL) -> [BenchDispatchRec] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    let dec = JSONDecoder()
    return text.split(separator: "\n").compactMap { try? dec.decode(BenchDispatchRec.self, from: Data($0.utf8)) }
}

private func benchSpin(timeoutMs: Double, until predicate: () -> Bool) -> Bool {
    let deadline = benchNowMs() + timeoutMs
    while !predicate() && benchNowMs() < deadline {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.0005))
    }
    return predicate()
}

private func benchStagePNG(pngData: Data, dir: URL, name: String) throws -> (URL, Double) {
    let tmp = dir.appendingPathComponent(".tmp-\(UUID().uuidString).png")
    let dest = dir.appendingPathComponent(name)
    try? FileManager.default.removeItem(at: dest)
    try pngData.write(to: tmp)
    let flag = Data([1])
    _ = flag.withUnsafeBytes { setxattr(tmp.path, "com.apple.metadata:kMDItemIsScreenCapture", $0.baseAddress, $0.count, 0, 0) }
    // Place capture offscreen-safe top-left rect so windows stay offscreen when running headless.
    let rect: [Double] = [340.0, 1180.0, 640.0, 360.0]
    let plist = try PropertyListSerialization.data(fromPropertyList: rect, format: .binary, options: 0)
    _ = plist.withUnsafeBytes { setxattr(tmp.path, "com.apple.metadata:kMDItemScreenCaptureGlobalRect", $0.baseAddress, $0.count, 0, 0) }
    let ts = benchNowMs()
    guard rename(tmp.path, dest.path) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    return (dest, ts)
}

private func benchRenderView(_ view: NSView) -> CGImage? {
    view.layoutSubtreeIfNeeded()
    let b = view.bounds
    guard b.width > 0, b.height > 0,
          let rep = view.bitmapImageRepForCachingDisplay(in: b) else { return nil }
    view.cacheDisplay(in: b, to: rep)
    return rep.cgImage
}

private func benchSaveCanvas(path: URL, width: Int, height: Int, label: String, subtitle: String,
                             panels: [(CGImage, CGRect)]) {
    let scale = 2
    let pw = width * scale, ph = height * scale
    guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    // Clean dark macOS workspace backdrop
    ctx.setFillColor(CGColor(srgbRed: 0.09, green: 0.105, blue: 0.14, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    // Subtle header bar
    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.current = nsCtx
    let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
        .foregroundColor: NSColor.white.withAlphaComponent(0.92),
    ]
    let subAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
        .foregroundColor: NSColor.white.withAlphaComponent(0.62),
    ]
    (label as NSString).draw(at: NSPoint(x: 24, y: CGFloat(height) - 34), withAttributes: titleAttrs)
    (subtitle as NSString).draw(at: NSPoint(x: 24, y: CGFloat(height) - 52), withAttributes: subAttrs)
    NSGraphicsContext.restoreGraphicsState()

    for (img, rect) in panels {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 18,
                      color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
        let rounded = CGPath(roundedRect: rect, cornerWidth: 12, cornerHeight: 12, transform: nil)
        ctx.addPath(rounded)
        ctx.setFillColor(CGColor(srgbRed: 0.14, green: 0.15, blue: 0.18, alpha: 1))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(rounded)
        ctx.clip()
        ctx.draw(img, in: rect)
        ctx.restoreGState()
    }

    guard let out = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(path as CFURL, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, out, nil)
    CGImageDestinationFinalize(dest)
}

private struct AppKitSample: Encodable {
    let index: Int
    let is_cold: Bool
    let capture_to_icon_ms: Double
    let key_to_composer_immediate_ms: Double
    let capture_to_composer_immediate_ms: Double
    let key_to_composer_settled_ms: Double
    let typing_median_key_ms: Double
    let typing_max_key_ms: Double
    let picker_open_to_usable_ms: Double
    let query_typo_sync_ui_ms: Double
    let query_typo_selectable_ms: Double
    let query_direct_sync_ui_ms: Double
    let query_direct_selectable_ms: Double
    let query_nomatch_sync_ui_ms: Double
    let query_nomatch_complete_ms: Double
    let pick_thread_chip_ms: Double
    let enter_thread_ui_lock_ms: Double
    let enter_thread_dispatch_handoff_ms: Double
    let enter_thread_feedback_ms: Double
    let enter_new_ui_lock_ms: Double
    let enter_new_dispatch_handoff_ms: Double
    let enter_new_feedback_ms: Double
    let hitches_ms: [Double]
    let routed_thread_ok: Bool
    let routed_new_ok: Bool
}

private struct AppKitSummaryStat: Encodable {
    let cold_ms: Double
    let median_ms: Double
    let p95_ms: Double
    let min_ms: Double
    let max_ms: Double
}

private struct AppKitBenchReport: Encodable {
    let label: String
    let warm_count: Int
    let summary: [String: AppKitSummaryStat]
    let total_hitches_warm: Int
    let max_hitch_warm_ms: Double
    let samples: [AppKitSample]
}

private func benchSummarize(_ samples: [AppKitSample], _ kp: KeyPath<AppKitSample, Double>) -> AppKitSummaryStat {
    let cold: Double = samples.first?[keyPath: kp] ?? -1
    let warm = samples.dropFirst().map { $0[keyPath: kp] }.filter { $0 >= 0 }.sorted()
    return AppKitSummaryStat(
        cold_ms: cold,
        median_ms: benchPercentile(warm, 0.5),
        p95_ms: benchPercentile(warm, 0.95),
        min_ms: warm.first ?? -1,
        max_ms: warm.last ?? -1
    )
}

private extension TargetPopup {
    var benchSelected: Int? { selected }
    var benchPending: Int { pending }
}

extension Controller {
    func benchRun(fixturesRoot: URL, captureDir: URL, dispatchLog: URL, label: String,
                  warmSamples: Int, outJSON: URL, visualDir: URL?) throws {
        let pngSource = fixturesRoot.appendingPathComponent("capture_2560x1440.png")
        let pngBytes = try Data(contentsOf: pngSource)
        let defaultCwd = fixturesRoot.appendingPathComponent("projects/alpha/checkout-web").path

        // Park offscreen so nothing ever flickers on Ali's displays.
        func moveOffscreen(_ w: NSWindow?) {
            guard let w else { return }
            w.setFrameOrigin(NSPoint(x: -12000, y: -12000))
        }

        // Wait past the 1.0s post-launch warmUp() timer in Controller.start()
        _ = benchSpin(timeoutMs: 1450) { false }

        // Track hitches via an 8ms main runloop timer (same threshold >20ms as Trace.swift)
        var allHitches: [Double] = []
        var lastTick = benchNowMs()
        let hitchProbe = Timer(timeInterval: 0.008, repeats: true) { _ in
            let now = benchNowMs()
            let gap = now - lastTick
            if gap > 20 { allHitches.append(gap) }
            lastTick = now
        }
        RunLoop.main.add(hitchProbe, forMode: .common)
        defer { hitchProbe.invalidate() }

        let total = 1 + warmSamples
        var samples: [AppKitSample] = []

        for idx in 0..<total {
            let hitchesStart = allHitches.count
            let isVisual = (visualDir != nil && idx == 1)

            // === Phase A: Immediate fast-typist flow (type right as icon appears) ===
            let imgName = String(format: "SCR-appkit-%03d.png", idx)
            let (imgURL, tCaptureAvail) = try benchStagePNG(pngData: pngBytes, dir: captureDir, name: imgName)

            let gotIcon = benchSpin(timeoutMs: 5000) { self.icon != nil }
            guard gotIcon else {
                fputs("ERROR: icon did not appear on sample \(idx)\n", stderr)
                exit(1)
            }
            let tIconReady = benchNowMs()
            moveOffscreen(self.icon)
            let iconCG = isVisual ? self.icon?.contentView.flatMap(benchRenderView) : nil

            // Immediately expand + first keystroke (before prefetch completes if slow)
            let tKeyImm = benchNowMs()
            self.expand()
            moveOffscreen(self.panel)
            if let f = self.field {
                f.string = "F"
                self.textDidChange(Notification(name: NSText.didChangeNotification, object: f))
            }
            self.panel?.contentView?.layoutSubtreeIfNeeded()
            self.panel?.displayIfNeeded()
            let tComposerImm = benchNowMs()

            // === Phase B: Typing remaining prompt characters ===
            let suffix = Array("ix checkout total")
            var typeTimes: [Double] = []
            if let f = self.field {
                for ch in suffix {
                    let tk0 = benchNowMs()
                    f.string.append(ch)
                    self.textDidChange(Notification(name: NSText.didChangeNotification, object: f))
                    self.panel?.contentView?.layoutSubtreeIfNeeded()
                    typeTimes.append(benchNowMs() - tk0)
                }
            }
            typeTimes.sort()
            let typingMedian = benchPercentile(typeTimes, 0.5)
            let typingMax = typeTimes.last ?? 0

            if isVisual, let vdir = visualDir, let pView = self.panel?.contentView, let pCG = benchRenderView(pView) {
                var panels: [(CGImage, CGRect)] = []
                if let iCG = iconCG {
                    panels.append((iCG, CGRect(x: 40, y: 420, width: 64, height: 64)))
                }
                let pf = pView.bounds
                panels.append((pCG, CGRect(x: 130, y: 500 - pf.height, width: pf.width, height: pf.height)))
                benchSaveCanvas(
                    path: vdir.appendingPathComponent("\(label)-1-composer.png"),
                    width: 650, height: 560,
                    label: "ShotPrompt · \(label.uppercased()) · Composer Ready",
                    subtitle: String(format: "Capture->Composer %.1f ms · 2560x1440 PNG · 120 projects · 2,000 threads",
                                     tComposerImm - tCaptureAvail),
                    panels: panels
                )
            }

            // === Phase C: Picker open -> usable destinations ===
            let tTab = benchNowMs()
            self.openPopup()
            moveOffscreen(self.popup?.window)
            self.popup?.window.contentView?.layoutSubtreeIfNeeded()
            self.popup?.window.displayIfNeeded()
            let tPickerUsable = benchNowMs()
            guard (self.popup?.rows.count ?? 0) >= 4 else {
                fputs("ERROR: picker rows < 4 on sample \(idx)\n", stderr)
                exit(1)
            }

            if isVisual, let vdir = visualDir,
               let pView = self.panel?.contentView, let pCG = benchRenderView(pView),
               let popView = self.popup?.window.contentView, let popCG = benchRenderView(popView) {
                let pf = pView.bounds, qf = popView.bounds
                let totalH = Int(pf.height + qf.height + 110)
                let pY = CGFloat(totalH) - 70 - pf.height
                let qY = pY - 6 - qf.height
                benchSaveCanvas(
                    path: vdir.appendingPathComponent("\(label)-2-picker.png"),
                    width: 560, height: max(totalH, 520),
                    label: "ShotPrompt · \(label.uppercased()) · Destination Picker Open",
                    subtitle: String(format: "Picker open %.1f ms · %d rows visible", tPickerUsable - tTab, self.popup?.rows.count ?? 0),
                    panels: [(pCG, CGRect(x: 40, y: pY, width: pf.width, height: pf.height)),
                             (popCG, CGRect(x: 40, y: qY, width: qf.width, height: qf.height))]
                )
            }

            // === Phase D1: Query typo ("chcekout") -> matching rows & selectable ===
            func runQuery(_ q: String, expectNeedle: String?) -> (syncMs: Double, usableMs: Double) {
                guard let pop = self.popup else { return (-1, -1) }
                let t0 = benchNowMs()
                pop.search.stringValue = q
                pop.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pop.search))
                pop.window.contentView?.layoutSubtreeIfNeeded()
                pop.window.displayIfNeeded()
                let syncMs = benchNowMs() - t0

                // Wait until matching results are selectable (or search completes for no-match)
                _ = benchSpin(timeoutMs: 8000) {
                    if let needle = expectNeedle {
                        let hasHit = pop.rows.contains { row in
                            if case .item(let item) = row {
                                return item.title.localizedCaseInsensitiveContains(needle)
                            }
                            return false
                        }
                        if hasHit, let sel = pop.benchSelected,
                           case .target(.thread) = popupChoice(pop.rows, at: sel) {
                            return true
                        }
                        return false
                    } else {
                        return pop.benchPending == 0
                    }
                }
                pop.window.contentView?.layoutSubtreeIfNeeded()
                pop.window.displayIfNeeded()
                let usableMs = benchNowMs() - t0
                return (syncMs, usableMs)
            }

            let qTypo = runQuery("chcekout", expectNeedle: "checkout")

            if isVisual, let vdir = visualDir,
               let pView = self.panel?.contentView, let pCG = benchRenderView(pView),
               let popView = self.popup?.window.contentView, let popCG = benchRenderView(popView) {
                let pf = pView.bounds, qf = popView.bounds
                let totalH = Int(pf.height + qf.height + 110)
                let pY = CGFloat(totalH) - 70 - pf.height
                let qY = pY - 6 - qf.height
                benchSaveCanvas(
                    path: vdir.appendingPathComponent("\(label)-3-search.png"),
                    width: 560, height: max(totalH, 520),
                    label: "ShotPrompt · \(label.uppercased()) · Fuzzy Query \"chcekout\"",
                    subtitle: String(format: "Sync UI %.1f ms · Selectable %.1f ms · 2,000 threads + 120 projects",
                                     qTypo.syncMs, qTypo.usableMs),
                    panels: [(pCG, CGRect(x: 40, y: pY, width: pf.width, height: pf.height)),
                             (popCG, CGRect(x: 40, y: qY, width: qf.width, height: qf.height))]
                )
            }

            let qNomatch = runQuery("zzzzq", expectNeedle: nil)
            let qDirect = runQuery("wholesale", expectNeedle: "wholesale")

            // === Phase E: Pick matching thread ("thread-0001") -> chip disambiguation & relayout ===
            let tPick = benchNowMs()
            self.pick(.thread(id: "thread-0001"))
            self.panel?.contentView?.layoutSubtreeIfNeeded()
            self.panel?.displayIfNeeded()
            let pickThreadMs = benchNowMs() - tPick

            if isVisual, let vdir = visualDir, let pView = self.panel?.contentView, let pCG = benchRenderView(pView) {
                let pf = pView.bounds
                benchSaveCanvas(
                    path: vdir.appendingPathComponent("\(label)-4-picked.png"),
                    width: 560, height: Int(pf.height + 120),
                    label: "ShotPrompt · \(label.uppercased()) · Existing Thread Selected",
                    subtitle: String(format: "Pick + chip fit %.1f ms · sibling disambiguation across 2,000 threads", pickThreadMs),
                    panels: [(pCG, CGRect(x: 40, y: 40, width: pf.width, height: pf.height))]
                )
            }

            // === Phase F: Enter -> local dispatch handoff (existing thread) ===
            let beforeCount1 = benchReadDispatches(dispatchLog).filter { $0.argv.contains("--image") }.count
            let tEnter1 = benchNowMs()
            self.send(shift: false)
            self.panel?.contentView?.layoutSubtreeIfNeeded()
            let enterThreadUILockMs = benchNowMs() - tEnter1

            let gotNotice = benchSpin(timeoutMs: 10_000) { self.sent }
            self.panel?.contentView?.layoutSubtreeIfNeeded()
            let enterThreadFeedbackMs = benchNowMs() - tEnter1
            guard gotNotice else {
                fputs("ERROR: thread send notice did not appear on sample \(idx)\n", stderr)
                exit(1)
            }
            let recs1 = benchReadDispatches(dispatchLog).filter { $0.argv.contains("--image") }
            guard recs1.count > beforeCount1, let r1 = recs1.last else {
                fputs("ERROR: missing fake dispatch record 1 on sample \(idx)\n", stderr)
                exit(1)
            }
            let enterThreadHandoffMs = max(0, r1.arrival_ms - tEnter1)
            let routedThreadOK = r1.argv.contains("--thread")
                && r1.argv.contains("thread-0001")
                && r1.argv.contains(imgURL.path)
                && r1.argv.last == "Fix checkout total"

            if isVisual, let vdir = visualDir, let pView = self.panel?.contentView, let pCG = benchRenderView(pView) {
                let pf = pView.bounds
                benchSaveCanvas(
                    path: vdir.appendingPathComponent("\(label)-5-sent.png"),
                    width: 560, height: Int(pf.height + 120),
                    label: "ShotPrompt · \(label.uppercased()) · Sent Feedback",
                    subtitle: String(format: "Enter->Handoff %.1f ms · Enter->Feedback %.1f ms",
                                     enterThreadHandoffMs, enterThreadFeedbackMs),
                    panels: [(pCG, CGRect(x: 40, y: 40, width: pf.width, height: pf.height))]
                )
            }

            self.dismiss()
            // Wait briefly for any queued main-thread work from dismiss
            _ = benchSpin(timeoutMs: 25) { false }

            // === Phase G: Settled-icon expand + New-thread Enter -> local dispatch handoff ===
            let imgName2 = String(format: "SCR-appkit-new-%03d.png", idx)
            let (imgURL2, _) = try benchStagePNG(pngData: pngBytes, dir: captureDir, name: imgName2)
            _ = benchSpin(timeoutMs: 5000) { self.icon != nil }
            moveOffscreen(self.icon)
            // Wait until prefetch completes (settled icon)
            _ = benchSpin(timeoutMs: 3000) { self.prefetched != nil }

            let tKeySettled = benchNowMs()
            self.expand()
            moveOffscreen(self.panel)
            if let f = self.field {
                f.string = "Check new thread routing"
                self.textDidChange(Notification(name: NSText.didChangeNotification, object: f))
            }
            self.panel?.contentView?.layoutSubtreeIfNeeded()
            self.panel?.displayIfNeeded()
            let keySettledMs = benchNowMs() - tKeySettled

            let beforeCount2 = benchReadDispatches(dispatchLog).filter { $0.argv.contains("--image") }.count
            let tEnter2 = benchNowMs()
            self.send(shift: false)
            self.panel?.contentView?.layoutSubtreeIfNeeded()
            let enterNewUILockMs = benchNowMs() - tEnter2
            // New thread closes panel on success!
            let gotClose = benchSpin(timeoutMs: 10_000) { self.panel == nil }
            let enterNewFeedbackMs = benchNowMs() - tEnter2
            guard gotClose else {
                fputs("ERROR: new thread panel did not close on sample \(idx)\n", stderr)
                exit(1)
            }
            let recs2 = benchReadDispatches(dispatchLog).filter { $0.argv.contains("--image") }
            guard recs2.count > beforeCount2, let r2 = recs2.last else {
                fputs("ERROR: missing fake dispatch record 2 on sample \(idx)\n", stderr)
                exit(1)
            }
            let enterNewHandoffMs = max(0, r2.arrival_ms - tEnter2)
            let routedNewOK = !r2.argv.contains("--thread")
                && r2.argv.contains("--cwd")
                && r2.argv.contains(defaultCwd)
                && r2.argv.contains(imgURL2.path)
                && r2.argv.last == "Check new thread routing"

            let runHitches = Array(allHitches.dropFirst(hitchesStart))
            samples.append(AppKitSample(
                index: idx,
                is_cold: idx == 0,
                capture_to_icon_ms: tIconReady - tCaptureAvail,
                key_to_composer_immediate_ms: tComposerImm - tKeyImm,
                capture_to_composer_immediate_ms: tComposerImm - tCaptureAvail,
                key_to_composer_settled_ms: keySettledMs,
                typing_median_key_ms: typingMedian,
                typing_max_key_ms: typingMax,
                picker_open_to_usable_ms: tPickerUsable - tTab,
                query_typo_sync_ui_ms: qTypo.syncMs,
                query_typo_selectable_ms: qTypo.usableMs,
                query_direct_sync_ui_ms: qDirect.syncMs,
                query_direct_selectable_ms: qDirect.usableMs,
                query_nomatch_sync_ui_ms: qNomatch.syncMs,
                query_nomatch_complete_ms: qNomatch.usableMs,
                pick_thread_chip_ms: pickThreadMs,
                enter_thread_ui_lock_ms: enterThreadUILockMs,
                enter_thread_dispatch_handoff_ms: enterThreadHandoffMs,
                enter_thread_feedback_ms: enterThreadFeedbackMs,
                enter_new_ui_lock_ms: enterNewUILockMs,
                enter_new_dispatch_handoff_ms: enterNewHandoffMs,
                enter_new_feedback_ms: enterNewFeedbackMs,
                hitches_ms: runHitches,
                routed_thread_ok: routedThreadOK,
                routed_new_ok: routedNewOK
            ))
            _ = benchSpin(timeoutMs: 40) { false }
        }

        let warm = Array(samples.dropFirst())
        let warmHitches = warm.flatMap(\.hitches_ms)
        let summary: [String: AppKitSummaryStat] = [
            "capture_to_icon_ms": benchSummarize(samples, \.capture_to_icon_ms),
            "key_to_composer_immediate_ms": benchSummarize(samples, \.key_to_composer_immediate_ms),
            "capture_to_composer_immediate_ms": benchSummarize(samples, \.capture_to_composer_immediate_ms),
            "key_to_composer_settled_ms": benchSummarize(samples, \.key_to_composer_settled_ms),
            "typing_median_key_ms": benchSummarize(samples, \.typing_median_key_ms),
            "typing_max_key_ms": benchSummarize(samples, \.typing_max_key_ms),
            "picker_open_to_usable_ms": benchSummarize(samples, \.picker_open_to_usable_ms),
            "query_typo_sync_ui_ms": benchSummarize(samples, \.query_typo_sync_ui_ms),
            "query_typo_selectable_ms": benchSummarize(samples, \.query_typo_selectable_ms),
            "query_direct_sync_ui_ms": benchSummarize(samples, \.query_direct_sync_ui_ms),
            "query_direct_selectable_ms": benchSummarize(samples, \.query_direct_selectable_ms),
            "query_nomatch_sync_ui_ms": benchSummarize(samples, \.query_nomatch_sync_ui_ms),
            "query_nomatch_complete_ms": benchSummarize(samples, \.query_nomatch_complete_ms),
            "pick_thread_chip_ms": benchSummarize(samples, \.pick_thread_chip_ms),
            "enter_thread_ui_lock_ms": benchSummarize(samples, \.enter_thread_ui_lock_ms),
            "enter_thread_dispatch_handoff_ms": benchSummarize(samples, \.enter_thread_dispatch_handoff_ms),
            "enter_thread_feedback_ms": benchSummarize(samples, \.enter_thread_feedback_ms),
            "enter_new_ui_lock_ms": benchSummarize(samples, \.enter_new_ui_lock_ms),
            "enter_new_dispatch_handoff_ms": benchSummarize(samples, \.enter_new_dispatch_handoff_ms),
            "enter_new_feedback_ms": benchSummarize(samples, \.enter_new_feedback_ms),
        ]
        let report = AppKitBenchReport(
            label: label,
            warm_count: warm.count,
            summary: summary,
            total_hitches_warm: warmHitches.count,
            max_hitch_warm_ms: warmHitches.max() ?? 0,
            samples: samples
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(report).write(to: outJSON)
        fputs("appkit bench (\(label)) wrote \(outJSON.path)\n", stderr)
    }
}

// Harness entry point replacing app.run()
let runByLaunchAgent = true
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let controller = Controller()
let settingsMenu = SettingsMenu()
let settingsWindow = SettingsWindow()
controller.start()

do {
    let env = ProcessInfo.processInfo.environment
    guard let fixtures = env["SHOT_PROMPT_BENCH_FIXTURES"],
          let captureDir = env["SHOT_PROMPT_CAPTURE_DIR"],
          let dispatchLog = env["SHOT_PROMPT_BENCH_DISPATCH_LOG"],
          let outJSON = env["SHOT_PROMPT_BENCH_OUT"] else {
        fputs("missing SHOT_PROMPT_BENCH_* env vars\n", stderr)
        exit(2)
    }
    let label = env["SHOT_PROMPT_BENCH_LABEL"] ?? "run"
    let warm = Int(env["SHOT_PROMPT_BENCH_WARM"] ?? "10") ?? 10
    let visual = env["SHOT_PROMPT_BENCH_VISUAL_DIR"].map { URL(fileURLWithPath: $0) }
    try controller.benchRun(
        fixturesRoot: URL(fileURLWithPath: fixtures),
        captureDir: URL(fileURLWithPath: captureDir),
        dispatchLog: URL(fileURLWithPath: dispatchLog),
        label: label,
        warmSamples: warm,
        outJSON: URL(fileURLWithPath: outJSON),
        visualDir: visual
    )
    exit(0)
} catch {
    fputs("FATAL: \(error)\n", stderr)
    exit(1)
}
