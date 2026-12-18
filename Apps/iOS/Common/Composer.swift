import SwiftUI
import PhotosUI

@MainActor
final class Composer: ObservableObject {
    @Published var connection = Receiver.load()
    @Published var receiver: Receiver?
    @Published var environments: [Receiver] = []
    @Published private(set) var discovery = UUID()
    @Published private var preference: String?

    var defaultReceiver: Receiver? {
        connection?.preferred(in: environments, saved: preference) ?? receiver
    }

    func setDefault(_ value: Receiver, defaults: UserDefaults = Draft.defaults) {
        guard environments.contains(value) else { return }
        defaults.set(value.url.absoluteString, forKey: "defaultReceiver")
        syncDefault(defaults: defaults)
    }

    func syncDefault(defaults: UserDefaults = Draft.defaults) {
        let saved = defaults.string(forKey: "defaultReceiver")
        guard preference != saved else { return }
        preference = saved
        if draft.isEmpty, let next = defaultReceiver { choose(next) }
    }

    @Published var draft = Draft()
    @Published var rows: [Destination] = []
    @Published var models: ThreadModels?
    @Published var modelError: String?
    @Published var error: String?
    @Published var busy = false
    @Published var loading = false
    @Published var receipt: PhoneReceipt?
    @Published var notice: String?
    @Published var importing = false
    @Published var files: [URL] = []

    @Published private(set) var modelRevision = UUID()

    var canSend: Bool {
        receiver != nil && draft.target != nil && !busy && !importing
        && !draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func connect(_ value: Receiver?) {
        connection = value
        environments = []
        receiver = nil
        rows = []
        if draft.submittedTo == nil {
            select(nil)
            draft.selectedOn = nil
        }
        discovery = UUID()
    }

    func discover(defaults: UserDefaults = Draft.defaults) async {
        guard let connection else { return }
        let revision = discovery
        loading = true
        // Older receivers have no peer list and still work as a single Mac.
        var directory = connection
        if directory.peers == nil {
            let peers: [String]? = try? await connection.call(.environments, "")
            guard !Task.isCancelled, revision == discovery else { return }
            if let peers, !peers.isEmpty {
                directory.peers = peers
                if Receiver.load() == connection {
                    do {
                        try directory.save()
                        self.connection = directory
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
        environments = directory.environments(directory.peers ?? [])
        preference = defaults.string(forKey: "defaultReceiver")
        restoreReceiver()
    }

    private func restoreReceiver() {
        let saved = draft.submittedTo ?? draft.selectedOn
        let match = environments.first { $0.url == saved }
        let next = match ?? defaultReceiver
        if next != receiver { rows = [] }
        receiver = next
        if draft.submittedTo == nil && draft.selectedOn != next?.url {
            select(nil)
            draft.selectedOn = next?.url
        }
        if draft.target == nil { select(rows.first { $0.thread == nil }) }
    }

    func choose(_ value: Receiver) {
        guard draft.submittedTo == nil, !busy, value != receiver, environments.contains(value) else { return }
        receiver = value
        rows = []
        error = nil
        select(nil)
        draft.selectedOn = value.url
    }

    func refresh() async {
        guard let receiver else { return }
        loading = true
        defer { if receiver == self.receiver && !Task.isCancelled { loading = false } }
        do {
            let results = try await receiver.destinations()
            guard !Task.isCancelled, receiver == self.receiver else { return }
            rows = results
            if draft.target == nil {
                let recent = Draft.defaults.dictionary(forKey: "recent")
                let date = recent?["date"] as? Date ?? .distantPast
                let last = date.timeIntervalSinceNow > -900 && recent?["receiver"] as? String == receiver.url.absoluteString
                    ? results.first { $0.thread == nil && $0.id == recent?["id"] as? String } : nil
                select(last ?? results.first { $0.thread == nil })
            }
        } catch {
            if !Task.isCancelled, receiver == self.receiver { self.error = error.localizedDescription }
        }
    }

    func select(_ target: Destination?) {
        guard target?.id != draft.target?.id else { return }
        modelRevision = UUID()
        draft.target = target
        draft.selectedOn = receiver?.url
        draft.model = nil
        models = nil
        modelError = nil
    }

    func loadModels() async {
        let request = modelRevision
        guard let receiver, let target = draft.target, target.thread == nil,
              draft.submittedTo == nil, draft.selectedOn == receiver.url else { return }
        modelError = nil
        do {
            var catalog: ThreadModels = try await receiver.call(.models, target.id)
            guard !Task.isCancelled, request == modelRevision, self.receiver == receiver else { return }
            catalog.restore(draft.model)
            models = catalog
            if draft.submittedTo == nil {
                draft.model = catalog.selection.isEmpty ? nil : catalog.selection
            }
        } catch {
            if !Task.isCancelled, request == modelRevision { modelError = error.localizedDescription }
        }
    }

    func loadFiles() {
        do { files = try Draft.saved() }
        catch { self.error = error.localizedDescription }
    }

    // The intent opens the app before its screenshot is ready. Never
    // replace text entered while waiting. The intent already saved the file.
    func receiveCapture(_ url: URL) throws {
        guard receipt != nil || draft.isEmpty else {
            notice = "New screenshot in Saved. Your current prompt is still here."
            return
        }
        try load(url)
    }

    func load(_ url: URL) throws {
        let saved = try Draft.read(url)
        if receipt == nil && !draft.isEmpty && draft.id != saved.id { try draft.save() }
        models = nil
        modelError = nil
        modelRevision = UUID()
        draft = saved
        if receiver != nil { restoreReceiver() }
        receipt = nil
        notice = nil
        error = nil
    }

    func reset() {
        draft = Draft()
        models = nil
        modelError = nil
        modelRevision = UUID()
        restoreReceiver()
        receipt = nil
        notice = nil
        error = nil
    }

    func store() -> Bool {
        do {
            try draft.save()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func unlockForEditing(_ message: String) {
        let old = draft
        draft.id = UUID()
        draft.submittedTo = nil
        error = message
        do {
            try draft.save()
            try old.remove()
        } catch {
            self.error = message + " Could not update Saved. " + error.localizedDescription
        }
    }

    func send() async {
        guard let receiver, let target = draft.target, canSend else { return }
        error = nil
        notice = nil
        guard draft.message.utf8.count <= PhoneShot.maxText else {
            error = "Shorten the prompt or shared text to 64 KB."
            return
        }
        guard draft.submittedTo == nil || draft.submittedTo == receiver.url else {
            error = "Reconnect to the original Mac before checking this send."
            return
        }
        busy = true
        defer { busy = false }
        let shot = PhoneShot(id: draft.id, target: target, prompt: draft.message,
                             images: draft.images, model: draft.model)
        draft.submittedTo = receiver.url
        guard store() else { draft.submittedTo = nil; return }
        do {
            // Reuse the immutable submission and UUID after a lost response.
            var result: PhoneReceipt = try await receiver.call(.send, shot)
            for _ in 0..<10 where result.state == .pending {
                try await Task.sleep(for: .milliseconds(600))
                result = try await receiver.call(.status, shot.id)
            }
            switch result.state {
            case .pending:
                notice = "The Mac has your request. Check again here or in Saved."
            case .failed:
                unlockForEditing(result.message)
            case .sent:
                if target.thread == nil {
                    Draft.defaults.set(["id": target.id, "date": Date(), "receiver": receiver.url.absoluteString],
                                       forKey: "recent")
                }
                receipt = result
                try draft.remove()
            }
        } catch {
            if let rejection = error as? Rejection {
                unlockForEditing(rejection.message)
            } else {
                self.error = error.localizedDescription + " Saved on this iPhone. Retry uses the same request."
            }
        }
    }
}
