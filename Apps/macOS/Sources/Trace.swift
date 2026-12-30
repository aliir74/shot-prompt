import Foundation
import QuartzCore

// Timing marks for measuring the app's speed, written to stderr only when
// SHOT_PROMPT_TRACE is set: `trace "<ms since launch> <stage>"`.
let tracing = ProcessInfo.processInfo.environment["SHOT_PROMPT_TRACE"] != nil

func trace(_ stage: @autoclosure () -> String) {
    guard tracing else { return }
    FileHandle.standardError.write(
        String(format: "trace %.1f %@\n", CACurrentMediaTime() * 1000, stage()).data(using: .utf8)!)
}

// With tracing on, a timer every 8 ms reports each gap over 20 ms between
// its ticks: a main-thread stall long enough to drop a frame at 60 Hz.
var hitchTimer: Timer?
func watchHitches() {
    guard tracing else { return }
    var last = CACurrentMediaTime()
    let t = Timer(timeInterval: 0.008, repeats: true) { _ in
        let now = CACurrentMediaTime()
        let gap = (now - last) * 1000
        if gap > 20 { trace(String(format: "hitch %.1f", gap)) }
        last = now
    }
    RunLoop.main.add(t, forMode: .common)
    hitchTimer = t
}
