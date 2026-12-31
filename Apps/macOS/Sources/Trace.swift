import Foundation
import QuartzCore

// Timing marks for measuring the app's speed, written to stderr only when
// SHOT_PROMPT_TRACE is set: `trace "<ms since launch> <stage>"`.
let tracing = ProcessInfo.processInfo.environment["SHOT_PROMPT_TRACE"] != nil

private let traceOutput = FileHandle.standardError

func trace(_ stage: String, enabled: Bool = tracing, output: FileHandle = traceOutput) {
    guard enabled else { return }
    output.write(
        String(format: "trace %.1f %@\n", CACurrentMediaTime() * 1000, stage).data(using: .utf8)!)
}

// The same mark, once the main thread has finished its current work.
func traceWhenIdle(_ stage: String, enabled: Bool = tracing, output: FileHandle = traceOutput) {
    guard enabled else { return }
    DispatchQueue.main.async { trace(stage, enabled: enabled, output: output) }
}

// With tracing on, a timer every 8 ms reports each gap over 20 ms between
// its ticks: a main-thread stall long enough to drop a frame at 60 Hz.
@discardableResult
func watchHitches(
    enabled: Bool = tracing, clock: @escaping () -> CFTimeInterval = CACurrentMediaTime,
    output: FileHandle = traceOutput
) -> Timer? {
    guard enabled else { return nil }
    var last = clock()
    let t = Timer(timeInterval: 0.008, repeats: true) { _ in
        let now = clock()
        let gap = (now - last) * 1000
        if gap > 20 { trace(String(format: "hitch %.1f", gap), enabled: enabled, output: output) }
        last = now
    }
    RunLoop.main.add(t, forMode: .common)
    return t
}
