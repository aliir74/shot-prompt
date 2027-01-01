import CryptoKit
import Darwin
import Foundation
import ShotPromptKit

// After dispatch hold only a receipt on disk. A lost HTTP reply, simultaneous retry or
// receiver restart must never start the same turn twice.
public final class PhoneReceiver {
    let directory: URL
    let machine: String
    let threads: (String) -> [OpenThread]
    let models: (String) -> String
    let send: (PhoneShot, [URL], String) -> (ok: Bool, output: String)
    private let lock = NSLock()
    private var inFlight = Set<UUID>()

    private struct Record: Codable {
        let digest: Data
        let receipt: PhoneReceipt
    }

    // ProcessInfo.hostName can wait on DNS before the receiver starts listening.
    // Normalize case. If DNS used a different name, old destination IDs expire.
    static func localMachine(read: (UnsafeMutablePointer<CChar>, Int) -> Int32 = gethostname) -> String {
        var name = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        guard read(&name, name.count - 1) == 0, name[0] != 0 else { return UUID().uuidString }
        return String(cString: name).lowercased()
    }

    public init(
        directory: URL, machine: String? = nil, threads: @escaping (String) -> [OpenThread],
        models: @escaping (String) -> String,
        send: @escaping (PhoneShot, [URL], String) -> (ok: Bool, output: String)
    ) {
        self.directory = directory
        self.machine = machine ?? Self.localMachine()
        self.threads = threads
        self.models = models
        self.send = send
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
            return response(
                PhoneReceipt(.failed, "The Mac stopped before confirming the send. Check T3 before retrying."))
        }
        return response(record.receipt)
    }

    private func start(_ shot: PhoneShot, root: String?, context: ReceiverContext) throws -> HTTPResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let digest = Data(SHA256.hash(data: try encoder.encode(shot)))
        let file = directory.appendingPathComponent(shot.id.uuidString)
        lock.lock()
        defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: file.path) { return try receipt(shot.id, digest: digest) }
        guard let root else { return HTTPResponse(status: 400, message: "Select the destination again.") }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let pending = PhoneReceipt(.pending, "Waiting for T3")
        try encoder.encode(Record(digest: digest, receipt: pending)).write(to: file, options: .atomic)
        inFlight.insert(shot.id)
        DispatchQueue.global().async { [self] in
            var files: [URL] = []
            defer {
                for file in files { try? FileManager.default.removeItem(at: file) }
                lock.lock()
                inFlight.remove(shot.id)
                lock.unlock()
            }
            let reply: PhoneReceipt
            do {
                for image in shot.images { files.append(try context.saveImage(image, imageExtension(image)!)) }
                for video in shot.videos ?? [] {
                    files.append(try context.saveImage(video, PhoneShot.videoExtension(video)!))
                }
                let result = send(shot, files, root)
                reply =
                    result.ok
                    ? PhoneReceipt(
                        .sent, shot.target.thread == nil ? "Thread started" : "Added to thread",
                        appLink: threadLinks(result.output)?.app)
                    : PhoneReceipt(.failed, "T3 could not confirm the send. Check the thread before retrying.")
            } catch {
                reply = PhoneReceipt(.failed, "Could not save attachments on the Mac.")
            }
            do {
                try JSONEncoder().encode(Record(digest: digest, receipt: reply)).write(to: file, options: .atomic)
            } catch {
                NSLog("ShotPrompt: could not save phone receipt: %@", error.localizedDescription)
            }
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
        case .projects, .destinations:
            guard let query = try? decoder.decode(String.self, from: body),
                query.unicodeScalars.count <= 200, !query.contains("\0")
            else { return invalid }
            let projects = entries().map { Destination(id: projectID($0), title: $0.name, detail: machine) }
            // Folder selection and model lookup must not wait for linked environments.
            if route == .projects {
                return HTTPResponse(status: 200, json: try! JSONEncoder().encode(projects))
            }
            let rows = threads(query).prefix(50).map {
                Destination(
                    id: threadID($0.id, $0.environment?.id), title: $0.title,
                    detail: threadDetail($0, now: Date()), thread: $0.id, environment: $0.environment?.id)
            }
            let matches = rankedMatches(projects, query: query) { [$0.title] }
            return HTTPResponse(status: 200, json: try! JSONEncoder().encode(matches + rows))
        case .models:
            guard let id = try? decoder.decode(String.self, from: body),
                let project = entries().first(where: { projectID($0) == id })
            else { return invalid }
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
        case .send, .sendVideo:
            guard let shot = try? decoder.decode(PhoneShot.self, from: body),
                (route == .sendVideo) == (shot.videos != nil),
                shot.videos.map({
                    !$0.isEmpty && $0.count <= shot.images.count
                        && $0.allSatisfy { PhoneShot.videoExtension($0) != nil }
                }) ?? true,
                PhoneShot.hasContent(prompt: shot.prompt, images: shot.images),
                shot.prompt.utf8.count <= PhoneShot.maxText,
                !shot.prompt.contains("\0"), shot.images.count <= PhoneShot.maxImages,
                shot.images.allSatisfy({ imageExtension($0) != nil })
            else { return invalid }
            let target = shot.target
            let root: String?
            if let id = target.thread {
                guard shot.model == nil else { return invalid }
                root = threadID(id, target.environment) == target.id ? ctx.defaultRoot : nil
            } else {
                guard target.environment == nil,
                    (shot.model ?? [:]).allSatisfy({
                        ["instance", "model", "effort"].contains($0.key)
                            && $0.value.utf8.count <= 512
                    })
                else { return invalid }
                root = entries().first(where: { projectID($0) == target.id })?.root
            }
            do { return try start(shot, root: root, context: ctx) } catch {
                return HTTPResponse(status: 502, message: "Could not save the request on the Mac.")
            }
        }
    }
}
