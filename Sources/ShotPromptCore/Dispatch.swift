import Foundation

// A LaunchAgent starts with a bare PATH; t3-dispatch needs node and git.
public func childPath(home: URL) -> String {
    "\(home.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
}

// The prompt as sent, or nil when there is nothing to send.
public func sendablePrompt(_ text: String) -> String? {
    let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return prompt.isEmpty ? nil : prompt
}

// Runs `<executable> [--thread <id> [--environment <env>]] --cwd <cwd> --image <image> [--image <image>…] <prompt>`
// and waits. `thread` sends into that existing thread instead of a new one;
// `threadEnvironment` says it is on another Mac linked to T3.
// Returns whether it exited 0, and its trimmed stdout and stderr.
public func dispatch(
    executable: String, prompt: String, images: [URL], cwd: String,
    environment: [String: String], home: URL, thread: String? = nil,
    threadEnvironment: String? = nil, modelChoice: [String: String]? = nil
) -> (ok: Bool, output: String) {
    var arguments = modelArguments(modelChoice, thread: thread, executable: executable)
    arguments += threadArguments(thread: thread, environment: threadEnvironment)
    arguments += ["--cwd", cwd]
    for file in images {
        let video = ["mov", "mp4"].contains(file.pathExtension.lowercased())
        arguments += [video ? "--media" : "--image", file.path]
    }
    if prompt.hasPrefix("-") && listsLinkedThreads(dispatchBin: executable) {
        arguments.append("--")
    }
    arguments.append(prompt)
    return runDispatcher(executable: executable, arguments: arguments, environment: environment, home: home)
}

// `--thread <id>`, with `--environment <env>` for a thread on another Mac.
public func threadArguments(thread: String?, environment: String?) -> [String] {
    guard let thread else { return [] }
    return ["--thread", thread] + (environment.map { ["--environment", $0] } ?? [])
}

// Settles a T3 thread, as T3's own Settle button does: `<executable> --thread <id> --settle`.
public func settleArguments(thread: String) -> [String] {
    ["--thread", thread, "--settle"]
}

// One read-only lookup. Serialize cancellation with launch so closing the
// picker also stops a request that has not yet started on its worker queue.
public final class SearchRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 6) { self.timeout = timeout }

    public func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }

    fileprivate func start(_ task: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw CancellationError() }
        try task.run()
        process = task
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.cancel() }
    }
}

// Run on a worker. Drain the pipe before waiting (large outputs can fill it).
// EOF can precede exit. Wait for the actual termination notification without
// the extra run-loop turn that Process.waitUntilExit can cost on macOS.
@discardableResult
public func runAndDrain(_ task: Process, output: Pipe? = nil, search: SearchRequest? = nil) throws -> Data {
    let exited = DispatchSemaphore(value: 0)
    task.terminationHandler = { _ in exited.signal() }
    if let output { task.standardOutput = output }
    if let search { try search.start(task) } else { try task.run() }
    let data = output?.fileHandleForReading.readDataToEndOfFile() ?? Data()
    exited.wait()
    return data
}

// Runs the dispatch command with these arguments and waits. Returns whether
// it exited 0, and its trimmed stdout and stderr.
public func runDispatcher(
    executable: String, arguments: [String], environment: [String: String],
    home: URL, search: SearchRequest? = nil
) -> (ok: Bool, output: String) {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: executable)
    task.arguments = arguments
    var childEnv = environment
    childEnv["PATH"] = childPath(home: home)
    task.environment = childEnv
    let pipe = Pipe()
    // A linked list can exit successfully after skipping a failed Mac.
    // Keep its warnings alongside the JSON. Local ID search needs pure JSON.
    if search != nil && arguments.first != "--list-models" && arguments.first != "--list-threads" {
        task.standardError = FileHandle.nullDevice
    } else {
        task.standardError = pipe
    }
    let data: Data
    do { data = try runAndDrain(task, output: pipe, search: search) } catch {
        return (false, error.localizedDescription)
    }
    let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return (task.terminationStatus == 0, out)
}
