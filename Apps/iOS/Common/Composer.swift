import SwiftUI
import PhotosUI

// Show direct title and detail matches from this Mac immediately. The receiver still
// searches messages, older threads and linked Macs after the typing pause.
struct DestinationSearch: Equatable {
    let receiver: Receiver?
    let query: String

    func suggestions(in rows: [Destination]) -> [Destination] {
        guard receiver != nil, query.unicodeScalars.count <= 200 else { return [] }
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return rows.filter { row in
            terms.allSatisfy { (row.title + "\n" + row.detail).localizedStandardContains($0) }
        }
    }
}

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
    private var refreshID = UUID()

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
    @Published private var refreshError: String?
    var refreshFailed: Bool { refreshError != nil }

    private func clearRefreshError() {
        if error == refreshError { error = nil }
        refreshError = nil
    }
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
        changeReceiver(to: nil)
        if draft.submittedTo == nil {
            clearDestination()
            draft.selectedOn = nil
        }
    }

    func discover() async {
        guard let connection else { return }
        let revision = discovery
        // Older receivers have no peer list and still work as a single Mac.
        var directory = connection
        if directory.peers == nil {
            let peers: [String]?
            do { peers = try await connection.call(.environments, "") }
            catch is Receiver.MissingRoute { peers = [] }
            catch { peers = nil }
            guard !Task.isCancelled, revision == discovery else { return }
            if let peers {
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
        changeReceiver(to: next)
        if draft.submittedTo == nil && next?.matches(draft.selectedOn) != true {
            clearDestination()
            draft.selectedOn = next?.url
        }
        suggestProject()
    }

    private func changeReceiver(to next: Receiver?) {
        guard receiver != next else { return }
        refreshID = UUID()
        loading = false
        clearRefreshError()
        rows = []
        models = nil
        modelError = nil
        modelGeneration = UUID()
        receiver = next
    }

    // Once a started draft loses its destination, only a deliberate choice
    // can route it again, even across a retry or reopening Saved.
    private func clearDestination() {
        if draft.target != nil && !draft.isEmpty { draft.needsDestination = true }
        select(nil)
    }

    private func suggestProject() {
        guard draft.needsDestination != true, draft.target == nil, let receiver else { return }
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
        changeReceiver(to: value)
        error = nil
        clearDestination()
        draft.selectedOn = value.url
    }

    func refresh(using load: Receiver.Lookup = Receiver.lookup) async {
        guard let receiver, !Task.isCancelled else { return }
        let id = UUID()
        refreshID = id
        loading = true
        if modelError != nil { modelGeneration = UUID() }
        clearRefreshError()
        defer { if id == refreshID { loading = false } }
        if rows.isEmpty, let known = cache?.entry(receiver).rows, !known.isEmpty {
            rows = known
            suggestProject()
        }
        do {
            let first = try await receiver.initialDestinations(using: load)
            guard !Task.isCancelled, id == refreshID, receiver == self.receiver else { return }
            if first.needsThreads {
                // An incomplete refresh says nothing about the cached threads.
                show(first.rows + rows.filter { $0.thread != nil }, from: receiver)
                let full = try await load(receiver, .destinations)
                guard !Task.isCancelled, id == refreshID, receiver == self.receiver else { return }
                show(full, from: receiver)
            } else {
                show(first.rows, from: receiver)
            }
        } catch {
            if !Task.isCancelled, id == refreshID, receiver == self.receiver {
                refreshError = error.localizedDescription
                if self.error == nil { self.error = refreshError }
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
            clearDestination()
        }
        suggestProject()
    }

    func select(_ target: Destination?) {
        suggested = nil
        if target != nil { draft.needsDestination = nil }
        guard target?.id != draft.target?.id else { return }
        modelGeneration = UUID()
        draft.target = target
        draft.selectedOn = receiver?.url
        draft.model = nil
        models = nil
        modelError = nil
    }

    func loadModels(using load: (Receiver, String) async throws -> ThreadModels = {
        try await $0.call(.models, $1)
    }) async {
        guard let request = modelRevision, let receiver, let target = draft.target else { return }
        modelError = nil
        // Leave draft.model alone until the Mac answers.
        if models == nil, var known = cache?.entry(receiver).models[target.id] {
            known.restore(draft.model)
            models = known
        }
        do {
            var catalog = try await load(receiver, target.id)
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
        suggested = nil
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
