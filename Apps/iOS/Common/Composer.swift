import SwiftUI
import PhotosUI

@MainActor
final class Composer: ObservableObject {
    @Published var connection = Receiver.load()
    @Published var receiver: Receiver?
    @Published var environments: [Receiver] = []
    @Published private(set) var discovery = UUID()
    @Published private var preference: String?
    private let defaults: UserDefaults
    private let cache: ListCache?
    // The project picked for the user, who has not confirmed it.
    private var suggested: String?

    init(defaults: UserDefaults = Draft.defaults, cache: ListCache? = nil) {
        self.defaults = defaults
        self.cache = cache
    }

    var defaultReceiver: Receiver? {
        connection?.preferred(in: environments, saved: preference) ?? receiver
    }

    func setDefault(_ value: Receiver) {
        guard environments.contains(value) else { return }
        defaults.set(value.url.absoluteString, forKey: "defaultReceiver")
        syncDefault()
    }

    func syncDefault() {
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
    @Published private(set) var refreshFailed = false
    @Published var receipt: PhoneReceipt?
    @Published var notice: String?
    @Published var importing = false
    @Published var files: [URL] = []

    @Published private var modelGeneration = UUID()

    struct ModelRevision: Equatable {
        let generation: UUID
        let draftID: UUID
    }

    // A rejected submission gets a new draft ID. SwiftUI can skip the
    // intermediate locked state if the rejection happens in the same frame.
    var modelRevision: ModelRevision? {
        guard let receiver, receiver.matches(draft.selectedOn),
              let target = draft.target, target.thread == nil, draft.submittedTo == nil else { return nil }
        return ModelRevision(generation: modelGeneration, draftID: draft.id)
    }

    var canSend: Bool {
        receiver != nil && draft.target != nil && !busy && !importing
        && PhoneShot.hasContent(prompt: draft.prompt, images: draft.images)
    }

    func connect(_ value: Receiver?) {
        let sameConnection = connection?.matches(value?.url) == true && connection?.token == value?.token
        // Destination IDs depend on the token. The first connection after a
        // launch replaces nothing, so it keeps the lists.
        if connection != nil && !sameConnection { cache?.clear() }
        connection = value
        discovery = UUID()
        if sameConnection { return }
        environments = []
        receiver = nil
        rows = []
        if draft.submittedTo == nil {
            select(nil)
            draft.selectedOn = nil
        }
    }

    func discover() async {
        guard let connection else { return }
        let revision = discovery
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
        let match = environments.first { $0.matches(saved) }
        let next = match ?? defaultReceiver
        if next != receiver {
            rows = []
            modelGeneration = UUID()
        }
        receiver = next
        if draft.submittedTo == nil && next?.matches(draft.selectedOn) != true {
            select(nil)
            draft.selectedOn = next?.url
        }
        suggestProject()
    }

    private func suggestProject() {
        guard draft.target == nil, let receiver else { return }
        // The Share Extension can change the suggestion while this app stays open.
        let recent = defaults.dictionary(forKey: "recent")
        let date = recent?["date"] as? Date ?? .distantPast
        let prior = (recent?["receiver"] as? String).flatMap { URL(string: $0) }
        let last = date.timeIntervalSinceNow > -900 && receiver.matches(prior)
            ? rows.first { $0.thread == nil && $0.id == recent?["id"] as? String } : nil
        select(last ?? rows.first { $0.thread == nil })
        suggested = draft.target?.id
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
        refreshFailed = false
        defer { if receiver == self.receiver && !Task.isCancelled { loading = false } }
        if rows.isEmpty, let known = cache?.entry(receiver).rows, !known.isEmpty {
            rows = known
            suggestProject()
        }
        do {
            let results = try await receiver.destinations()
            guard !Task.isCancelled, receiver == self.receiver else { return }
            show(results, from: receiver)
        } catch {
            if !Task.isCancelled, receiver == self.receiver {
                refreshFailed = true
                self.error = error.localizedDescription
            }
        }
    }

    func show(_ results: [Destination], from receiver: Receiver) {
        rows = results
        cache?.update(receiver) { $0.rows = results }
        // A suggested project can be gone from the Mac. Never move a prompt
        // the user already started to another project.
        if let suggested, draft.target?.id == suggested, draft.submittedTo == nil,
           !results.contains(where: { $0.id == suggested }) {
            select(nil)
            if !draft.isEmpty { return }
        }
        suggestProject()
    }

    func select(_ target: Destination?) {
        suggested = nil
        guard target?.id != draft.target?.id else { return }
        modelGeneration = UUID()
        draft.target = target
        draft.selectedOn = receiver?.url
        draft.model = nil
        models = nil
        modelError = nil
    }

    func loadModels() async {
        guard let request = modelRevision, let receiver, let target = draft.target else { return }
        modelError = nil
        // Leave draft.model alone until the Mac answers.
        if models == nil, var known = cache?.entry(receiver).models[target.id] {
            known.restore(draft.model)
            models = known
        }
        do {
            var catalog: ThreadModels = try await receiver.call(.models, target.id)
            guard !Task.isCancelled, request == modelRevision, self.receiver == receiver else { return }
            cache?.update(receiver) { [catalog] in $0.models[target.id] = catalog }
            catalog.restore(draft.model)
            models = catalog
            draft.model = catalog.selection.isEmpty ? nil : catalog.selection
        } catch {
            if !Task.isCancelled, request == modelRevision { modelError = error.localizedDescription }
        }
    }

    func loadFiles() {
        do { files = try Draft.saved() }
        catch { self.error = error.localizedDescription }
    }

    // The intent opens the app before its capture is ready. Never
    // replace text entered while waiting. The intent already saved the file.
    func receiveCapture(_ url: URL) throws {
        if receipt != nil || draft.isEmpty { return try load(url) }
        let incoming = try Draft.read(url)
        guard incoming.id != draft.id else { return }
        guard draft.submittedTo == nil, draft.images.count + incoming.images.count <= PhoneShot.maxImages else {
            notice = "New capture in Saved. Your current prompt is still here."
            return
        }
        var merged = draft
        merged.images += incoming.images
        // Save the combined draft before retiring the intent's temporary copy.
        try merged.save(to: url.deletingLastPathComponent().appendingPathComponent(merged.id.uuidString))
        draft = merged
        do { try FileManager.default.removeItem(at: url) }
        catch { notice = "A separate copy of this capture remains in Saved." }
    }

    func load(_ url: URL) throws {
        let saved = try Draft.read(url)
        if receipt == nil && !draft.isEmpty && draft.id != saved.id { try draft.save() }
        models = nil
        modelError = nil
        modelGeneration = UUID()
        draft = saved
        suggested = nil
        if receiver != nil { restoreReceiver() }
        receipt = nil
        notice = nil
        error = nil
    }

    func reset() {
        draft = Draft()
        models = nil
        modelError = nil
        modelGeneration = UUID()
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
        guard draft.submittedTo == nil || receiver.matches(draft.submittedTo) else {
            error = "Reconnect to the original Mac before checking this send."
            return
        }
        busy = true
        defer { busy = false }
        let shot = PhoneShot(id: draft.id, target: target, prompt: draft.message,
                             images: draft.images, model: draft.model)
        let previous = draft.submittedTo
        draft.submittedTo = receiver.url
        guard store() else { draft.submittedTo = previous; return }
        do {
            // Reuse the immutable submission and UUID after a lost response.
            var result: PhoneReceipt = try await receiver.call(.send, shot)
            // T3 usually answers in under a second. Ask often at first, then back off.
            for delay in [100, 100, 100, 100, 150, 150, 200, 300] + Array(repeating: 600, count: 9)
            where result.state == .pending {
                try await Task.sleep(for: .milliseconds(delay))
                result = try await receiver.call(.status, shot.id)
            }
            switch result.state {
            case .pending:
                notice = "The Mac has your request. Check again here or in Saved."
            case .failed:
                unlockForEditing(result.message)
            case .sent:
                if target.thread == nil {
                    defaults.set(["id": target.id, "date": Date(), "receiver": receiver.url.absoluteString],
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

// Shared by the app and the share extension. Keep the same text storage and
// selection while SwiftUI refreshes the dock on each keystroke.
struct PromptEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var typing: Bool
    @Environment(\.isEnabled) private var enabled

    static func makeEditor() -> UITextView {
        // Avoid viewport-based rendering when the first line scrolls out.
        let view = UITextView(usingTextLayoutManager: false)
        view.backgroundColor = .clear
        view.textColor = .label
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        return view
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = Self.makeEditor()
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.editor = self
        view.isUserInteractionEnabled = enabled
        if (!typing || !enabled) && view.isFirstResponder { view.resignFirstResponder() }
        if view.markedTextRange == nil && view.text != text { view.text = text }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var editor: PromptEditor
        init(_ editor: PromptEditor) { self.editor = editor }

        func textViewDidBeginEditing(_ textView: UITextView) { editor.typing = true }
        func textViewDidEndEditing(_ textView: UITextView) {
            // Locking the dock can end editing synchronously inside updateUIView.
            guard editor.typing else { return }
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView, !textView.isFirstResponder else { return }
                self.editor.typing = false
            }
        }
        func textViewDidChange(_ textView: UITextView) { editor.text = textView.text }
    }
}
