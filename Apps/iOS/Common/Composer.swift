import SwiftUI
import PhotosUI

@MainActor
final class Composer: ObservableObject {
    @Published var receiver = Receiver.load()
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

    var canSend: Bool {
        receiver != nil && draft.target != nil && !busy && !importing
        && !draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func connect(_ value: Receiver?) {
        receiver = value
        rows = []
        if draft.submittedTo == nil { select(nil) }
        Draft.defaults.removeObject(forKey: "recent")
        Task { await refresh() }
    }

    func refresh() async {
        guard let receiver else { return }
        loading = true
        defer { loading = false }
        do {
            let results = try await receiver.destinations()
            guard receiver == self.receiver else { return }
            rows = results
            if draft.target == nil {
                let last = Draft.defaults.dictionary(forKey: "recent")
                let recent = (last?["date"] as? Date)?.timeIntervalSinceNow ?? -.infinity
                let pick = recent > -900 ? results.first { $0.id == last?["id"] as? String } : nil
                select(pick ?? results.first { $0.thread == nil })
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    func select(_ target: Destination?) {
        guard target?.id != draft.target?.id else { return }
        draft.target = target
        draft.model = nil
        models = nil
        modelError = nil
    }

    func loadModels() async {
        guard let receiver, let target = draft.target, target.thread == nil else { return }
        modelError = nil
        do {
            var catalog: ThreadModels = try await receiver.call(.models, target.id)
            guard draft.target?.id == target.id else { return }
            catalog.restore(draft.model)
            models = catalog
            if draft.submittedTo == nil {
                draft.model = catalog.selection.isEmpty ? nil : catalog.selection
            }
        } catch {
            if !Task.isCancelled { modelError = error.localizedDescription }
        }
    }

    func loadFiles() {
        do { files = try Draft.saved() }
        catch { self.error = error.localizedDescription }
    }

    func load(_ url: URL) throws {
        let saved = try Draft.read(url)
        if receipt == nil && !draft.isEmpty && draft.id != saved.id { try draft.save() }
        models = nil
        modelError = nil
        draft = saved
        if draft.target == nil { select(rows.first { $0.thread == nil }) }
        receipt = nil
        notice = nil
        error = nil
    }

    func reset() {
        let target = draft.target
        draft = Draft()
        draft.target = target
        models?.chooseModel(nil)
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

    private func unlockForEditing() throws {
        var copy = draft
        copy.id = UUID()
        copy.submittedTo = nil
        try copy.save()
        try draft.remove()
        draft = copy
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
                self.error = result.message
                try unlockForEditing()
            case .sent:
                Draft.defaults.set(["id": target.id, "date": Date()], forKey: "recent")
                receipt = result
                try draft.remove()
            }
        } catch {
            if let rejection = error as? Rejection {
                do {
                    try unlockForEditing()
                    self.error = rejection.message
                } catch { self.error = error.localizedDescription }
            } else {
                self.error = error.localizedDescription + " Saved on this iPhone. Retry uses the same request."
            }
        }
    }
}
