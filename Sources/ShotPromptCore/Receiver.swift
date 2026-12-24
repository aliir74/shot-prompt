import ShotPromptKit
import Foundation

// The phone receiver: an opt-in HTTP endpoint on 127.0.0.1 that an iPhone
// shortcut reaches through `tailscale serve`. `GET /projects` lists the picker's
// project names; `POST /shot` (multipart form: image, prompt, optional project)
// saves the image and runs the same dispatch command as the prompt panel.
// `GET /route` names the receiver the phone should send to: the first Mac in
// `receiverPeers` that answers, so a Mac that is off falls through to the next.
// All need `Authorization: Bearer <receiverToken>`. See ios/README.md.

// UserDefaults keys. The receiver runs only when both are set.
public let receiverPortKey = "receiverPort"
public let receiverTokenKey = "receiverToken"
// Optional: receiver URLs (https://<mac>.<tailnet>.ts.net:8444) in the order
// `GET /route` tries them. Every one must take the same token.
public let receiverPeersKey = "receiverPeers"
// Optional: true runs only the receiver (no capture watching, no menu bar
// icon), for a Mac that only stands in when another is off.
public let receiverOnlyKey = "receiverOnly"

// Largest request body accepted. An iPhone 16 Pro Max screenshot is about 5 MB.
public let maxReceiverBody = PhoneShot.maxBytes
// Largest header block accepted before the blank line.
let maxHeaderBytes = 64 * 1024

// The port and token to serve with, or nil when the receiver is off.
public func receiverSettings(port: Int, token: String?) -> (port: UInt16, token: String)? {
    guard (1...65535).contains(port), let token, !token.isEmpty else { return nil }
    return (UInt16(port), token)
}

public struct HTTPRequest: Equatable {
    public let method: String
    public let path: String
    // Header names lowercased.
    public let headers: [String: String]
    public let body: Data

    public init(method: String, path: String, headers: [String: String] = [:], body: Data = Data()) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }
}

public enum ParseResult: Equatable {
    case incomplete
    case bad
    case tooLarge
    case done(HTTPRequest)
}

let crlfcrlf = Data("\r\n\r\n".utf8)

// Reads one HTTP/1.1 request. Each connection owns its buffer. Once the
// header is complete, later chunks only append bytes to the request body.
final class RequestReader {
    private var buffer = Data()
    private var header: (method: String, path: String, fields: [String: String], length: Int)?

    func append(_ data: Data, maxBody: Int) -> ParseResult {
        let previous = buffer.count
        buffer.append(data)
        if header == nil {
            // Only a delimiter split across reads can start in the old bytes.
            let startIndex = max(0, previous - crlfcrlf.count + 1)
            let limit = min(buffer.count, maxHeaderBytes + crlfcrlf.count)
            guard let end = buffer.range(of: crlfcrlf, in: startIndex..<limit) else {
                return buffer.count >= maxHeaderBytes + crlfcrlf.count ? .bad : .incomplete
            }
            guard let head = String(data: buffer[buffer.startIndex..<end.lowerBound], encoding: .utf8) else { return .bad }
            var lines = head.components(separatedBy: "\r\n")
            let start = lines.removeFirst().split(separator: " ")
            guard start.count == 3, start[2].hasPrefix("HTTP/1.") else { return .bad }
            var headers: [String: String] = [:]
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { return .bad }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                    .trimmingCharacters(in: .whitespaces)
            }
            if headers["transfer-encoding"] != nil { return .bad }
            var length = 0
            if let value = headers["content-length"] {
                guard let n = Int(value), n >= 0 else { return .bad }
                length = n
            }
            if length > maxBody { return .tooLarge }
            // Drop any query string; the routes take none.
            let path = String(start[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0])
            header = (String(start[0]), path, headers, length)
            buffer.removeSubrange(buffer.startIndex..<end.upperBound)
        }
        guard let header, buffer.count >= header.length else { return .incomplete }
        if buffer.count > header.length { buffer.removeLast(buffer.count - header.length) }
        return .done(HTTPRequest(method: header.method, path: header.path, headers: header.fields, body: buffer))
    }
}

public func parseRequest(_ buffer: Data, maxBody: Int = maxReceiverBody) -> ParseResult {
    RequestReader().append(buffer, maxBody: maxBody)
}

public struct HTTPResponse: Equatable {
    public let status: Int
    public let contentType: String
    public let body: Data

    public init(status: Int, text: String) {
        self.status = status
        contentType = "text/plain; charset=utf-8"
        body = Data(text.utf8)
    }

    // `{"ok": <2xx>, "message": ..., plus extra string fields}`: what the shortcut
    // reads (its Get Dictionary Value actions take "message" and "appLink").
    public init(status: Int, message: String, extra: [String: String] = [:]) {
        var object: [String: Any] = extra
        object["ok"] = (200..<300).contains(status)
        object["message"] = message
        self.init(status: status, json: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
    }

    public init(status: Int, json: Data) {
        self.status = status
        contentType = "application/json"
        body = json
    }

    static let reasons = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found",
                          405: "Method Not Allowed", 413: "Payload Too Large",
                          415: "Unsupported Media Type", 502: "Bad Gateway", 503: "Service Unavailable"]

    // The bytes on the wire. Every response closes the connection.
    public func serialized() -> Data {
        let head = "HTTP/1.1 \(status) \(HTTPResponse.reasons[status] ?? "Error")\r\n"
            + "Content-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}

public struct FormPart: Equatable {
    public let name: String
    public let filename: String?
    public let data: Data
}

// The parts of a multipart/form-data body, or nil when it is not one.
public func parseMultipart(body: Data, contentType: String) -> [FormPart]? {
    guard contentType.lowercased().hasPrefix("multipart/form-data"),
          let b = contentType.components(separatedBy: ";").lazy
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { $0.lowercased().hasPrefix("boundary=") })
    else { return nil }
    let boundary = String(b.dropFirst("boundary=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    guard !boundary.isEmpty else { return nil }
    let delimiter = Data("--\(boundary)".utf8)
    var parts: [FormPart] = []
    var cursor = body.startIndex
    guard let first = body.range(of: delimiter, in: cursor..<body.endIndex) else { return nil }
    cursor = first.upperBound
    // "--" after a delimiter ends the body.
    while !body[cursor...].starts(with: Data("--".utf8)) {
        guard body[cursor...].starts(with: Data("\r\n".utf8)) else { return nil }
        let partStart = cursor + 2
        guard let next = body.range(of: Data("\r\n".utf8) + delimiter, in: partStart..<body.endIndex),
              let split = body.range(of: crlfcrlf, in: partStart..<next.lowerBound)
        else { return nil }
        let head = String(decoding: body[partStart..<split.lowerBound], as: UTF8.self)
        if let part = formPart(head: head, data: Data(body[split.upperBound..<next.lowerBound])) {
            parts.append(part)
        }
        cursor = next.upperBound
    }
    return parts
}

func formPart(head: String, data: Data) -> FormPart? {
    guard let disposition = head.components(separatedBy: "\r\n")
        .first(where: { $0.lowercased().hasPrefix("content-disposition:") }) else { return nil }
    var name: String?, filename: String?
    for field in disposition.components(separatedBy: ";").dropFirst() {
        let pair = field.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
        guard pair.count == 2 else { continue }
        let value = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        switch pair[0].lowercased() {
        case "name": name = value
        case "filename": filename = value
        default: break
        }
    }
    guard let name else { return nil }
    return FormPart(name: name, filename: filename, data: data)
}

// The file extension T3 accepts for these image bytes, or nil.
public func imageExtension(_ data: Data) -> String? {
    if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "png" }
    if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
    if data.starts(with: Data("GIF8".utf8)) { return "gif" }
    if data.starts(with: Data("RIFF".utf8)), data.count >= 12,
       data[data.startIndex + 8..<data.startIndex + 12] == Data("WEBP".utf8) { return "webp" }
    return nil
}

// Compares without leaking where the first difference is.
func constantTimeEqual(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    var diff = UInt8(x.count == y.count ? 0 : 1)
    for i in 0..<min(x.count, y.count) { diff |= x[i] ^ y[i] }
    return diff == 0
}

// What the routes need from the app, injected so tests can stand in.
public struct ReceiverContext {
    public let token: String
    public let defaultRoot: String
    public let projects: () -> [Project]
    // Writes the image and returns its file.
    public let saveImage: (Data, String) throws -> URL
    // Runs the dispatch command: prompt, image, project folder.
    public let dispatch: (String, URL, String) -> (ok: Bool, output: String)
    // The receiver URLs `GET /route` tries, in order. Empty: it names this one.
    public let peers: [String]
    // Whether the receiver at this URL answers right now.
    public let probe: (String) -> Bool
    // How long `POST /shot` waits for the dispatch before it answers 202 and
    // lets the dispatch finish on its own. A normal dispatch takes about a
    // second; one stuck on a macOS privacy prompt waited 7 minutes
    // (2026-12-09), long after the phone had given up and shown an error.
    public let dispatchWait: TimeInterval
    // Gets the result of a dispatch that outlived `dispatchWait`, for the log.
    public let onLateDispatch: (Bool, String) -> Void

    public init(token: String, defaultRoot: String, projects: @escaping () -> [Project],
                saveImage: @escaping (Data, String) throws -> URL,
                dispatch: @escaping (String, URL, String) -> (ok: Bool, output: String),
                peers: [String] = [], probe: @escaping (String) -> Bool = { _ in false },
                dispatchWait: TimeInterval = defaultDispatchWait,
                onLateDispatch: @escaping (Bool, String) -> Void = { _, _ in }) {
        self.token = token
        self.defaultRoot = defaultRoot
        self.projects = projects
        self.saveImage = saveImage
        self.dispatch = dispatch
        self.peers = peers
        self.probe = probe
        self.dispatchWait = dispatchWait
        self.onLateDispatch = onLateDispatch
    }
}

// Below the iPhone's wait for Get Contents of URL (not measured; a healthy dispatch takes about 1 s).
public let defaultDispatchWait: TimeInterval = 20

// Runs `work` and waits up to `timeout` seconds for it. Returns its result, or
// nil when it is still running; it then keeps running and hands its result to
// `late`. Nothing is cancelled, so a slow dispatch still opens its thread.
public func waitBounded<T>(_ timeout: TimeInterval, _ work: @escaping () -> T,
                           late: @escaping (T) -> Void) -> T? {
    let state = BoundedWait<T>()
    DispatchQueue.global().async {
        let value = work()
        if state.finish(value) { late(value) }
    }
    _ = state.done.wait(timeout: .now() + timeout)
    return state.giveUp()
}

// The hand-off between `waitBounded` and its work, under one lock.
final class BoundedWait<T>: @unchecked Sendable {
    let lock = NSLock()
    let done = DispatchSemaphore(value: 0)
    var result: T?
    var gaveUp = false

    // Stores the result; true when the waiter already gave up, so it is late.
    func finish(_ value: T) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        result = value
        done.signal()
        return gaveUp
    }

    // The result if there is one by now; otherwise marks it late.
    func giveUp() -> T? {
        lock.lock()
        defer { lock.unlock() }
        gaveUp = result == nil
        return result
    }
}

// The first peer that answers, tried in order; nil when none does.
public func firstLive(_ peers: [String], probe: (String) -> Bool) -> String? {
    peers.first(where: probe)
}

// True when `<base>/projects` answers 200 to this token within `timeout` seconds.
public func probeReceiver(_ base: String, token: String, timeout: TimeInterval = 3) -> Bool {
    guard let url = URL(string: base + "/projects") else { return false }
    var request = URLRequest(url: url, timeoutInterval: timeout)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let done = DispatchSemaphore(value: 0)
    var ok = false
    URLSession.shared.dataTask(with: request) { _, response, _ in
        ok = (response as? HTTPURLResponse)?.statusCode == 200
        done.signal()
    }.resume()
    _ = done.wait(timeout: .now() + timeout + 1)
    return ok
}

// `GET /route`: the receiver URL the phone should POST its shot to.
func route(_ request: HTTPRequest, _ ctx: ReceiverContext) -> HTTPResponse {
    if ctx.peers.isEmpty {
        guard let host = request.headers["host"], !host.isEmpty else {
            return HTTPResponse(status: 503, message: "no receiverPeers set and no Host header")
        }
        return HTTPResponse(status: 200, message: "Sending to this Mac.", extra: ["url": "https://\(host)"])
    }
    guard let live = firstLive(ctx.peers, probe: ctx.probe) else {
        return HTTPResponse(status: 503, message: "No Mac answered (\(ctx.peers.joined(separator: ", "))).")
    }
    return HTTPResponse(status: 200, message: "Sending to \(live).", extra: ["url": live])
}

public func handle(_ request: HTTPRequest, _ ctx: ReceiverContext, phone: PhoneReceiver? = nil) -> HTTPResponse {
    let native = PhoneRoute(rawValue: request.path)
    let routes = ["/projects": "GET", "/shot": "POST", "/route": "GET"]
    guard let method = native != nil && phone != nil ? "POST" : routes[request.path] else { return HTTPResponse(status: 404, message: "not found") }
    guard constantTimeEqual(request.headers["authorization"] ?? "", "Bearer \(ctx.token)") else {
        return HTTPResponse(status: 401, message: "wrong or missing token")
    }
    guard request.method == method else { return HTTPResponse(status: 405, message: "use \(method)") }
    if let native, let phone { return phone.handle(native, request.body, ctx) }
    if request.path == "/route" { return route(request, ctx) }
    let entries = pickerEntries(projects: ctx.projects(), defaultRoot: ctx.defaultRoot)
    if request.path == "/projects" {
        // A JSON array of names: Shortcuts' Choose from List takes it as is.
        return HTTPResponse(status: 200, json: try! JSONEncoder().encode(entries.map(\.name)))
    }
    guard let shot = parseShot(body: request.body, contentType: request.headers["content-type"] ?? "") else {
        return HTTPResponse(status: 400, message: "send JSON (prompt, image as base64, project) or a multipart form")
    }
    guard let image = shot.image, !image.isEmpty else { return HTTPResponse(status: 400, message: "no image") }
    guard let ext = imageExtension(image) else {
        return HTTPResponse(status: 415, message: "T3 takes PNG, JPEG, GIF or WebP images")
    }
    let wanted = shot.project.trimmingCharacters(in: .whitespacesAndNewlines)
    var entry = entries[0], text = shot.prompt
    if !wanted.isEmpty {
        guard let named = entries.first(where: { $0.name == wanted }) else {
            return HTTPResponse(status: 400, message: "unknown project: \(wanted)")
        }
        entry = named
    } else if let picked = projectPrefix(shot.prompt, entries: entries) {
        (entry, text) = picked
    }
    guard let prompt = sendablePrompt(text) else { return HTTPResponse(status: 400, message: "empty prompt") }
    let file: URL
    do { file = try ctx.saveImage(image, ext) } catch {
        return HTTPResponse(status: 502, message: "could not save the image: \(error.localizedDescription)")
    }
    let project = entry.name
    guard let (ok, output) = waitBounded(ctx.dispatchWait, { ctx.dispatch(prompt, file, entry.root) },
                                         late: { ctx.onLateDispatch($0.ok, $0.output) }) else {
        // The phone must not read this as a failure: sending again would open a second thread.
        return HTTPResponse(status: 202, message: "The Mac took the shot, but T3 is slow to start the thread in \(project). "
                            + "It will appear on its own; don't send it again.",
                            extra: ["project": project, "pending": "true"])
    }
    guard ok else { return HTTPResponse(status: 502, message: "dispatch failed: \(output)") }
    var extra = ["project": entry.name]
    if let links = threadLinks(output) { extra["threadUrl"] = links.web; extra["appLink"] = links.app }
    return HTTPResponse(status: 200, message: "Started a T3 thread in \(entry.name).", extra: extra)
}

// The thread's links from the dispatch output, whose last line is the thread URL
// `<origin>/<environmentId>/<threadId>`: that URL, and the T3 iOS app's
// `t3code://threads/<environmentId>/<threadId>`. Nil when the output has no such URL.
public func threadLinks(_ output: String) -> (web: String, app: String)? {
    guard let last = output.split(whereSeparator: \.isNewline).last,
          let url = URL(string: String(last).trimmingCharacters(in: .whitespaces)),
          let scheme = url.scheme, scheme.hasPrefix("http"), url.host != nil
    else { return nil }
    let parts = url.path.split(separator: "/")
    guard parts.count == 2 else { return nil }
    return (url.absoluteString, "t3code://threads/\(parts[0])/\(parts[1])")
}

// What a /shot body carries.
public struct Shot: Equatable {
    public let prompt: String
    public let project: String
    public let image: Data?
}

// A multipart form (prompt, project, image file), or JSON with the image as
// base64, which is what the iPhone shortcut sends. Nil when it is neither.
public func parseShot(body: Data, contentType: String) -> Shot? {
    if contentType.lowercased().hasPrefix("application/json") {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        let image = (object["image"] as? String).flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
        return Shot(prompt: object["prompt"] as? String ?? "", project: object["project"] as? String ?? "",
                    image: image)
    }
    guard let parts = parseMultipart(body: body, contentType: contentType) else { return nil }
    let field = { (name: String) in
        parts.first { $0.name == name }.map { String(decoding: $0.data, as: UTF8.self) } ?? ""
    }
    return Shot(prompt: field("prompt"), project: field("project"), image: parts.first { $0.name == "image" }?.data)
}

// "@name rest of prompt" sends the thread to the project called name (any
// case; spaces allowed; "ovou-platform" also matches "ovou-platform · ovou").
// The longest matching name wins; between equal names, picker order (the
// default project, then most recently used). Nil when the prompt has no such
// prefix; an @word that names no project stays part of the prompt.
public func projectPrefix(_ prompt: String, entries: [PickerEntry]) -> (PickerEntry, String)? {
    let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("@") else { return nil }
    let rest = String(trimmed.dropFirst())
    let lower = rest.lowercased()
    var best: (entry: PickerEntry, length: Int)?
    for entry in entries {
        for name in Set([entry.name, entry.name.components(separatedBy: " · ")[0]]) {
            let key = name.lowercased()
            guard !key.isEmpty, lower.hasPrefix(key), key.count > best?.length ?? 0 else { continue }
            // The name must end at a space or the end of the prompt, so @app never matches "@apple".
            let after = lower.dropFirst(key.count).first
            if after == nil || after!.isWhitespace { best = (entry, key.count) }
        }
    }
    guard let best else { return nil }
    return (best.entry, String(rest.dropFirst(best.length)))
}

// Writes phone images to `dir` as PHONE-<time>.<ext>; the name never matches
// Shottr's SCR- captures, so the capture watcher ignores them.
public func imageSaver(dir: URL, now: @escaping () -> Date = Date.init) -> (Data, String) throws -> URL {
    { data, ext in
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        let file = dir.appendingPathComponent("PHONE-\(f.string(from: now()))-\(UUID().uuidString.prefix(6)).\(ext)")
        try data.write(to: file)
        return file
    }
}
