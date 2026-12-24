import Darwin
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
public func dispatch(executable: String, prompt: String, images: [URL], cwd: String,
                     environment: [String: String], home: URL, thread: String? = nil,
                     threadEnvironment: String? = nil, modelChoice: [String: String]? = nil) -> (ok: Bool, output: String) {
    var arguments = modelArguments(modelChoice, thread: thread, executable: executable)
    arguments += threadArguments(thread: thread, environment: threadEnvironment)
    arguments += ["--cwd", cwd]
    for image in images { arguments += ["--image", image.path] }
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
    private var pid: pid_t = 0
    private var cancelled = false
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 6) { self.timeout = timeout }

    public func cancel() {
        lock.lock()
        cancelled = true
        let running = pid
        lock.unlock()
        if running > 0 { kill(running, SIGTERM) }
    }

    fileprivate func begin(_ launch: () -> (Int32, pid_t)) -> (Int32, pid_t) {
        lock.lock()
        if cancelled {
            lock.unlock()
            return (ECANCELED, 0)
        }
        let (rc, child) = launch()
        if rc == 0 { pid = child }
        lock.unlock()
        if rc == 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.cancel() }
        }
        return (rc, child)
    }

    fileprivate func finish() {
        lock.lock()
        pid = 0
        lock.unlock()
    }
}

func retryOnEINTR(_ body: () -> Int) -> Int {
    var rc: Int
    repeat { rc = body() } while rc < 0 && errno == EINTR
    return rc
}

// Runs the dispatch command via posix_spawn (avoiding Foundation.Process's ~70 ms
// waitUntilExit overhead on macOS) and waits. Returns whether it exited 0 and
// its trimmed output.
public func runDispatcher(executable: String, arguments: [String], environment: [String: String],
                          home: URL, search: SearchRequest? = nil) -> (ok: Bool, output: String) {
    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { return (false, String(cString: strerror(errno))) }

    let dropStderr = search != nil && arguments.first != "--list-models"
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawn_file_actions_addclose(&actions, fds[0])
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO)
    if dropStderr {
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
    } else {
        posix_spawn_file_actions_adddup2(&actions, fds[1], STDERR_FILENO)
    }
    posix_spawn_file_actions_addclose(&actions, fds[1])

    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

    var childEnv = environment
    childEnv["PATH"] = childPath(home: home)
    let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = childEnv.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
        for p in argv { free(p) }
        for p in envp { free(p) }
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attr)
    }

    func launch() -> (Int32, pid_t) {
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        return (rc, pid)
    }

    let (rc, pid) = search?.begin(launch) ?? launch()
    close(fds[1])
    guard rc == 0 else {
        close(fds[0])
        return (false, String(cString: strerror(rc)))
    }

    var data = Data()
    var buf = [UInt8](repeating: 0, count: 16384)
    while true {
        let n = retryOnEINTR { read(fds[0], &buf, buf.count) }
        if n > 0 { data.append(buf, count: n) } else { break }
    }
    close(fds[0])

    var status: Int32 = 0
    _ = retryOnEINTR { Int(waitpid(pid, &status, 0)) }
    search?.finish()

    let exitedZero = (status & 0x7f) == 0 && ((status >> 8) & 0xff) == 0
    let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return (exitedZero, out)
}
