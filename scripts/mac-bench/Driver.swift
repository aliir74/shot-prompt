// Appended only to disposable copies of main.swift. No menu, agent, receiver,
// global monitors, system input, Accessibility client or visible window.
let runByLaunchAgent = true
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let settingsMenu = SettingsMenu()
let settingsWindow = SettingsWindow()
let frames = config.environment["FRAMES"].map { URL(fileURLWithPath: $0) }
app.appearance = NSAppearance(named: config.environment["APPEARANCE"] == "darkAqua" ? .darkAqua : .aqua)
UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
UserDefaults.standard.setVolatileDomain(
    [
        targetKey: Target.command.rawValue,
        mirrorRepliesKey: false, pasteIntoT3Key: false, recentFoldersKey: [String](),
        typeToOpenKey: true, lastTargetMinutesKey: 15,
    ], forName: UserDefaults.argumentDomain)
precondition(currentTarget() == .command && config.dispatchBin == home.appendingPathComponent("t3-dispatch").path)
precondition(config.captureDirs.count == 1 && config.captureDir.deletingLastPathComponent().path == home.path)

func tick() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func ms(_ start: UInt64, _ end: UInt64 = tick()) -> Double { Double(end - start) / 1e6 }
func pump(until ready: () -> Bool) {
    let start = tick()
    while !ready() {
        precondition(ms(start) < 30000, "Timed out waiting for UI")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.0005))
    }
}

let direct = config.environment["DIRECT"] == "1"
let controller = Controller()
let source = try Data(contentsOf: home.appendingPathComponent("fixture.png"))
let prompt = "Check the chart spacing."
extension Controller {
    func snapshot(_ name: String) {
        guard let frames else { return }
        for (suffix, window) in [("panel", panel), ("picker", popup?.window)] {
            guard let view = window?.contentView else { continue }
            precondition(window?.isVisible == false)
            view.layoutSubtreeIfNeeded()
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: rep)
            let file = frames.appendingPathComponent("\(name)-\(suffix).png")
            try! rep.representation(using: .png, properties: [:])!.write(to: file)
        }
    }

    // In a separate untimed run, record the native view tree at 12 fps.
    // A blocked main loop holds the last frame. No display is captured.
    func pauseForVideo() {
        if frames != nil { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6)) }
    }

    func measure() throws {
        var result = [String: Double]()
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        result["load1"] = load[0]
        // Match the normal launch warm-up. Each cycle starts in the default project.
        lastTarget = nil
        let watcher = watchers[0]
        var observed: UInt64 = 0
        watcher.onCapture = { url in
            observed = tick()
            self.decodeThenShow(url)
        }
        try watcher.start()
        let file = config.captureDir.appendingPathComponent("SCR-\(UUID().uuidString).png")
        let hidden = config.captureDir.appendingPathComponent(".partial")
        try source.write(to: hidden)
        let start = tick()
        try FileManager.default.moveItem(at: hidden, to: file)
        pump { self.icon != nil }
        result["icon"] = ms(start)
        result["watch"] = ms(start, observed)
        watcher.stop()
        let key = tick()
        expand()
        let f = field!
        precondition(panel?.firstResponder === f && f.isEditable && threads.count == 2000 && entries.count == 120)
        f.insertText("C", replacementRange: NSRange(location: 0, length: 0))
        let typed = tick()
        precondition(f.string == "C")
        result["key"] = ms(key, typed)
        result["compose"] = ms(start, typed)
        f.insertText(String(prompt.dropFirst()), replacementRange: NSRange(location: 1, length: 0))
        precondition(f.string == prompt && sendButton?.isEnabled == true)
        // Let asynchronous model/peer reads finish as they would while typing.
        if !direct { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1)) }
        var movie: Timer?
        if frames != nil {
            let epoch = tick()
            movie = Timer.scheduledTimer(withTimeInterval: 1.0 / 12, repeats: true) { [weak self] _ in
                self?.snapshot(String(format: "%06d", Int(ms(epoch))))
            }
        }
        snapshot("typed")
        pauseForVideo()
        let tab = tick()
        precondition(textView(f, doCommandBy: NSSelectorFromString("insertTab:")))
        let pop = popup!
        precondition(pop.rows.count == 12 && pop.selected != nil)
        result["tab"] = ms(tab)
        snapshot("opened")
        pauseForVideo()
        let query = tick()
        pop.search.stringValue = "checkout"
        pop.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pop.search))
        result["querySync"] = ms(query)
        let hit = SendTarget.thread(id: "demo-1834")
        pump { popupTarget(pop.rows, at: 1) == hit }
        result["match"] = ms(query)
        pump { popupTarget(pop.rows, at: pop.selected) == hit }
        result["selectable"] = ms(query)
        snapshot("match")
        if !direct {
            pump { pop.pending == 0 }
            result["complete"] = ms(query)
        }
        if !direct && frames == nil {
            // Same popup, now refine the query and press Return at the first
            // safe opportunity, even when message/peer requests are pending.
            let refinement = tick()
            pop.search.stringValue = "checkout sp"
            pop.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pop.search))
            pump { popupTarget(pop.rows, at: pop.selected) == hit }
            result["refine"] = ms(refinement)
        }
        pauseForVideo()
        let pickStart = tick()
        precondition(pop.control(pop.search, textView: f, doCommandBy: NSSelectorFromString("insertNewline:")))
        result["pick"] = ms(pickStart)
        precondition(target == hit && popup == nil && field?.string == prompt)
        snapshot("picked")
        pauseForVideo()
        let enter = tick()
        precondition(textView(f, doCommandBy: NSSelectorFromString("insertNewline:")))
        result["sending"] = ms(enter)
        precondition(statusText == "Sending…" && !f.isEditable)
        snapshot("sending")
        pump { self.sent }
        let confirmed = tick()
        result["notice"] = ms(enter, confirmed)
        let launch = UInt64(try String(contentsOf: home.appendingPathComponent("handoff"), encoding: .utf8))!
        result["handoff"] = ms(enter, launch)
        if direct {
            result["totalLaunch"] = ms(start, launch)
            result["totalNotice"] = ms(start, confirmed)
        }
        let args = try Data(contentsOf: home.appendingPathComponent("received")).split(separator: 0)
            .map { String(decoding: $0, as: UTF8.self) }
        precondition(args == ["--thread", "demo-1834", "--cwd", config.threadCwd, "--image", file.path, prompt])
        let delivered = try Data(contentsOf: file)
        precondition(delivered == source && statusText.hasPrefix("✓ Added to"))
        snapshot("notice")
        pauseForVideo()
        movie?.invalidate()
        dismiss()
        if frames == nil {
            // Next capture after a successful send, starting at watcher callback.
            let next = tick()
            decodeThenShow(file)
            pump { self.icon != nil }
            expand()
            let again = field!
            again.insertText("C", replacementRange: NSRange(location: 0, length: 0))
            result["remembered"] = ms(next)
            precondition(again.string == "C" && target == hit && panel?.firstResponder === again)
            dismiss()
        }
        try FileManager.default.removeItem(at: file)
        // Breakdowns run separately, never included in UI timings.
        let db = tick()
        let projects = allProjects()
        result["projects"] = ms(db)
        let read = tick()
        let catalog = loadThreads(databasePath: config.t3Database, limit: -1, includeSettled: true)
        result["catalog"] = ms(read)
        let rank = tick()
        let matches = localSearchResults(query: "checkout", catalog: catalog, ids: [])
        result["rank"] = ms(rank)
        let chipTime = tick()
        let chip = targetChip(hit, threads: catalog, entries: [])
        result["chip"] = ms(chipTime)
        precondition(chip.toThread && matches.first?.id == "demo-1834" && projects.count == 120)
        print(String(data: try JSONSerialization.data(withJSONObject: result, options: .sortedKeys), encoding: .utf8)!)
        fflush(stdout)
    }

    // Untimed integration checks after each process's last sample.
    func checkRouting() throws {
        // CHECK_HANDOFF
        lastTarget = nil
        let first = home.appendingPathComponent("fixture.png")
        let second = home.appendingPathComponent("Extra capture.png")
        try Data(contentsOf: home.appendingPathComponent("second.png")).write(to: second)
        let calls = home.appendingPathComponent("linked-calls")
        let count = (try? Data(contentsOf: calls).count) ?? 0
        decodeThenShow(first)
        pump { self.icon != nil }
        expand()
        let f = field!
        let text = "--demo 👋\nCafé"
        f.insertText(text, replacementRange: NSRange(location: 0, length: 0))
        decodeThenShow(second)
        pump { self.extraImages == [second] }
        precondition(textView(f, doCommandBy: NSSelectorFromString("insertTab:")))
        func key(_ name: String) {
            let pop = popup!
            precondition(pop.control(pop.search, textView: f, doCommandBy: NSSelectorFromString(name)))
        }
        func type(_ query: String) {
            let pop = popup!
            pop.search.stringValue = query
            pop.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pop.search))
        }
        key("moveDown:")
        key("insertNewline:")
        precondition(target == .newThread(root: home.appendingPathComponent("Atlas 001").path))
        precondition(textView(f, doCommandBy: NSSelectorFromString("insertTab:")))
        type("checkout")
        type("checkuot")  // The typo must wait for a higher-ranked message hit.
        key("insertNewline:")
        precondition(popup != nil)
        pump { self.popup == nil || self.popup?.pending == 0 }
        // CHECK_QUEUED
        if let pop = popup {  // Older builds only highlight after the lookup.
            precondition(popupTarget(pop.rows, at: pop.selected) == .thread(id: "demo-6"))
        } else {
            precondition(target == .thread(id: "demo-6") && f.string == text && f.isEditable)
            precondition(textView(f, doCommandBy: NSSelectorFromString("insertTab:")))
        }
        type("harbor")
        pump { self.popup?.pending == 0 }
        key("insertNewline:")
        precondition(sendArguments(target, app: .command, defaultRoot: "").thread == "linked")
        precondition(textView(f, doCommandBy: NSSelectorFromString("insertNewline:")))
        pump { self.sent }
        let args = try Data(contentsOf: home.appendingPathComponent("received")).split(separator: 0)
            .map { String(decoding: $0, as: UTF8.self) }
        let after = try Data(contentsOf: calls)
        precondition(after.count == count + "sent\n".utf8.count)
        let expectedPrompt = promptWithContext(text, CaptureContext(), captures: 2)
        precondition(
            args == [
                "--thread", "linked", "--environment", "peer", "--cwd", config.threadCwd,
                "--image", first.path, "--image", second.path, "--", expectedPrompt,
            ])
        dismiss()
        // CHECK_FAILED_LISTING
    }

    func prepare() {
        Self.warmUp()
        spare = Self.panelShell()
    }
}
controller.prepare()
for _ in 0...Int(CommandLine.arguments[1])! {
    try autoreleasepool { try controller.measure() }
}
if frames == nil { try controller.checkRouting() }
