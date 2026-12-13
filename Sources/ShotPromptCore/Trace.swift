import Foundation
import QuartzCore

// Timing marks for measuring the app's speed, written to stderr only when
// SHOT_PROMPT_TRACE is set: `trace "<ms since launch> <stage>"`.
public let tracing = ProcessInfo.processInfo.environment["SHOT_PROMPT_TRACE"] != nil

public func trace(_ stage: @autoclosure () -> String) {
    guard tracing else { return }
    FileHandle.standardError.write(String(format: "trace %.1f %@\n", CACurrentMediaTime() * 1000, stage()).data(using: .utf8)!)
}
