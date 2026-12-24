import CryptoKit
import Darwin
import Foundation
import ShotPromptKit

// Hold only a receipt on disk. A lost HTTP reply, simultaneous retry or
// receiver restart must never start the same turn twice.
public final class PhoneReceiver {
    let directory: URL
    let machine: String
    let threads: (String) -> [OpenThread]
    let models: (String) -> String
    let send: (PhoneShot, [URL], String) -> (ok: Bool, output: String)
    let sendWait: TimeInterval
    private let lock = NSLock()
    private var inFlight = Set<UUID>()

    private struct Record: Codable {
        let digest: Data
        let receipt: PhoneReceipt
    }

    private final class SendCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private var reply: PhoneReceipt?

        func set(_ value: PhoneReceipt) {
            lock.lock()
            reply = value
            lock.unlock()
        }

        func get() -> PhoneReceipt? {
            lock.lock()
            defer { lock.unlock() }
            return reply
        }
    }

    // ProcessInfo.hostName can wait on DNS before the receiver starts listening.
    // Normalize case. If DNS used a different name, old destination IDs expire.
    static func localMachine(read: (UnsafeMutablePointer<CChar>, Int) -> Int32 = gethostname) -> String {
        var name = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        guard read(&name, name.count - 1) == 0, name[0] != 0 else { return UUID().uuidString }
        return String(cString: name).lowercased()
    }

    public init(directory: URL, machine: String? = nil, threads: @escaping (String) -> [OpenThread],
                models: @escaping (String) -> String,
                send: @escaping (PhoneShot, [URL], String) -> (ok: Bool, output: String),
                sendWait: TimeInterval = 0) {
        self.directory = directory
        self.machine = machine ?? Self.localMachine()
        self.threads = threads
        self.models = models
        self.send = send
        self.sendWait = sendWait
    }

    // Stream fields and raw image bytes directly into SHA256 instead of
    // base64-encoding megabytes of images into JSON just to hash the shot.
    static func shotDigest(_ shot: PhoneShot) -> Data {
        var hasher = SHA256()
        func feed(_ text: String) {
            let bytes = Data(text.utf8)
            var count = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &count) { hasher.update(bufferPointer: $0) }
            hasher.update(data: bytes)
        }
        feed(shot.id.uuidString)
        feed(shot.target.id)
        feed(shot.target.title)
        feed(shot.target.detail)
        feed(shot.target.thread ?? "")
        feed(shot.target.environment ?? "")
        feed(shot.prompt)
        let model = (shot.model ?? [:]).sorted { $0.key < $1.key }
        var modelCount = UInt64(model.count).bigEndian
        withUnsafeBytes(of: &modelCount) { hasher.update(bufferPointer: $0) }
        for (k, v) in model { feed(k); feed(v) }
        var imageCount = UInt64(shot.images.count).bigEndian
        withUnsafeBytes(of: &imageCount) { hasher.update(bufferPointer: $0) }
        for image in shot.images {
            var count = UInt64(image.count).bigEndian
            withUnsafeBytes(of: &count) { hasher.update(bufferPointer: $0) }
            hasher.update(data: image)
        }
        return Data(hasher.finalize())
    }

    // Bind a thread to its environment and a project to its canonical picker
    // entry. Only routes returned by this receiver are valid on a later send.
    private func key(_ parts: [String], _ token: String) -> String {
        let data = try! JSONEncoder().encode([machine] + parts)
        return Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: Data(token.utf8))))
            .base64EncodedString()
    }

    private func response(_ value: PhoneReceipt) -> HTTPResponse {
        HTTPResponse(status: value.state == .pending ? 202 : 200, json: try! JSONEncoder().encode(value))
    }

    // Called under lock. A pending record from an earlier process has an
    // unknown outcome. Never automatically dispatch it again.
    private func receipt(_ id: UUID, digest: Data? = nil) throws -> HTTPResponse {
        let file = directory.appendingPathComponent(id.uuidString)
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
        if let digest, digest != record.digest {
            return HTTPResponse(status: 400, message: "This request ID belongs to a different prompt. Check T3 first.")
        }
        if record.receipt.state == .pending && !inFlight.contains(id) {
            return response(PhoneReceipt(.failed, "The Mac stopped before confirming the send. Check T3 before retrying."))
        }
        return response(record.receipt)
    }

    private func start(_ shot: PhoneShot, root: String?, context: ReceiverContext) throws -> HTTPResponse {
        let digest = Self.shotDigest(shot)
        let file = directory.appendingPathComponent(shot.id.uuidString)
        let pending = PhoneReceipt(.pending, "Waiting for T3")
        let completion = SendCompletion()
        let done: DispatchSemaphore?
        lock.lock()
        if FileManager.default.fileExists(atPath: file.path) {
            defer { lock.unlock() }
            return try receipt(shot.id, digest: digest)
        }
        guard let root else {
            lock.unlock()
            return HTTPResponse(status: 400, message: "Select the destination again.")
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(Record(digest: digest, receipt: pending)).write(to: file, options: .atomic)
        } catch {
            lock.unlock()
            throw error
        }
        inFlight.insert(shot.id)
        done = sendWait > 0 ? DispatchSemaphore(value: 0) : nil
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var images: [URL] = []
            defer {
                for image in images { try? FileManager.default.removeItem(at: image) }
                lock.lock()
                inFlight.remove(shot.id)
                lock.unlock()
                done?.signal()
            }
            let reply: PhoneReceipt
            do {
                for image in shot.images { images.append(try context.saveImage(image, imageExtension(image)!)) }
                let result = send(shot, images, root)
                reply = result.ok
                    ? PhoneReceipt(.sent, shot.target.thread == nil ? "Thread started" : "Added to thread",
                                   appLink: threadLinks(result.output)?.app)
                    : PhoneReceipt(.failed, "T3 could not confirm the send. Check the thread before retrying.")
            } catch {
                reply = PhoneReceipt(.failed, "Could not save images on the Mac.")
            }
            do {
                try JSONEncoder().encode(Record(digest: digest, receipt: reply)).write(to: file, options: .atomic)
            } catch {
                NSLog("ShotPrompt: could not save phone receipt: %@", error.localizedDescription)
            }
            completion.set(reply)
        }
        if let done {
            _ = done.wait(timeout: .now() + sendWait)
            if let reply = completion.get() { return response(reply) }
        }
        return response(pending)
    }

    func handle(_ route: PhoneRoute, _ body: Data, _ ctx: ReceiverContext) -> HTTPResponse {
        let invalid = HTTPResponse(status: 400, message: "Check your prompt, attachments and destination.")
        let decoder = JSONDecoder()
        func entries() -> [PickerEntry] { pickerEntries(projects: ctx.projects(), defaultRoot: ctx.defaultRoot) }
        func projectID(_ entry: PickerEntry) -> String { key(["project", entry.root], ctx.token) }
        func threadID(_ id: String, _ environment: String?) -> String {
            key(["thread", id, environment ?? ""], ctx.token)
        }
        switch route {
        case .environments:
            return HTTPResponse(status: 200, json: try! JSONEncoder().encode(ctx.peers))
        case .destinations:
            guard let query = try? decoder.decode(String.self, from: body),
                  query.unicodeScalars.count <= 200, !query.contains("\0") else { return invalid }
            let projects = entries().map { Destination(id: projectID($0), title: $0.name, detail: machine) }
            let rows = threads(query).prefix(50).map {
                Destination(id: threadID($0.id, $0.environment?.id), title: $0.title,
                            detail: threadDetail($0, now: Date()), thread: $0.id, environment: $0.environment?.id)
            }
            let matches = rankedMatches(projects, query: query) { [$0.title] }
            return HTTPResponse(status: 200, json: try! JSONEncoder().encode(matches + rows))
        case .models:
            guard let id = try? decoder.decode(String.self, from: body),
                  let project = entries().first(where: { projectID($0) == id }) else { return invalid }
            let data = Data(models(project.root).utf8)
            guard (try? decoder.decode(ThreadModels.self, from: data)) != nil else {
                return HTTPResponse(status: 503, message: "Model list unavailable. You can use the project default.")
            }
            return HTTPResponse(status: 200, json: data)
        case .status:
            guard let id = try? decoder.decode(UUID.self, from: body) else { return invalid }
            lock.lock()
            defer { lock.unlock() }
            return (try? receipt(id))
                ?? HTTPResponse(status: 404, message: "No receipt yet. Check the connection and retry this send.")
        case .send:
            guard let shot = try? decoder.decode(PhoneShot.self, from: body),
                  PhoneShot.hasContent(prompt: shot.prompt, images: shot.images),
                  shot.prompt.utf8.count <= PhoneShot.maxText,
                  !shot.prompt.contains("\0"), shot.images.count <= PhoneShot.maxImages,
                  shot.images.allSatisfy({ imageExtension($0) != nil }) else { return invalid }
            let target = shot.target
            let root: String?
            if let id = target.thread {
                guard shot.model == nil else { return invalid }
                root = threadID(id, target.environment) == target.id ? ctx.defaultRoot : nil
            } else {
                guard target.environment == nil,
                      (shot.model ?? [:]).allSatisfy({ ["instance", "model", "effort"].contains($0.key)
                          && $0.value.utf8.count <= 512 }) else { return invalid }
                root = entries().first(where: { projectID($0) == target.id })?.root
            }
            do { return try start(shot, root: root, context: ctx) }
            catch { return HTTPResponse(status: 502, message: "Could not save the request on the Mac.") }
        }
    }
}
