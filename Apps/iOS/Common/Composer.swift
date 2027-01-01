import PhotosUI
import SwiftUI

@MainActor
final class Composer: ObservableObject {
    @Published var connection: Receiver?
    @Published var receiver: Receiver?
    @Published var environments: [Receiver] = []
    @Published private(set) var discovery = UUID()
    @Published private var preference: String?
    private let defaults: UserDefaults

    private let draftFolder: () throws -> URL
    private var cache: PickerCache? { (try? draftFolder()).map { PickerCache(folder: $0) } }
    private var refreshID = UUID()
    @Published private(set) var refreshError: String?
    private let transport: Receiver.Transport

    init(
        defaults: UserDefaults = Draft.defaults, connection: Receiver? = Receiver.load(),
        draftFolder: URL? = nil,
        transport: @escaping Receiver.Transport = Receiver.liveTransport
    ) {
        self.draftFolder = { try draftFolder ?? Draft.folder }
        self.transport = transport
        self.connection = connection
        self.defaults = defaults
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
    @Published private(set) var cachedModels = false
    @Published var modelError: String?
    @Published var error: String?
    @Published var busy = false
    @Published var loading = false
    @Published var receipt: PhoneReceipt?
    @Published var notice: String?
    @Published var importing = false
    @Published var files: [URL] = []
    @Published var picked: [PhotosPickerItem] = []

    @Published private var modelGeneration = UUID()

    struct ModelRevision: Equatable {
        let generation: UUID
        let draftID: UUID
    }

    // A rejected submission gets a new draft ID. SwiftUI can skip the
    // intermediate locked state if the rejection happens in the same frame.
    var modelRevision: ModelRevision? {
        guard let receiver, receiver.matches(draft.selectedOn),
            let target = draft.target, target.thread == nil, draft.submittedTo == nil
        else { return nil }
        return ModelRevision(generation: modelGeneration, draftID: draft.id)
    }

    var missingModel: Bool {
        guard draft.submittedTo == nil, let id = draft.model?["model"], let models else { return false }
        // Changing effort also pins the current model, even with no model override.
        return models.current?.id != id || models.current?.instance != draft.model?["instance"]
    }

    var canSend: Bool {
        !missingModel && receiver != nil && draft.target != nil && !busy && !importing
            && PhoneShot.hasContent(prompt: draft.prompt, images: draft.images)
    }

    func includeVideo(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { self.draft.clips?.first { $0.id == id }?.include ?? false },
            set: { value in
                guard !self.busy, self.draft.submittedTo == nil,
                    let index = self.draft.clips?.firstIndex(where: { $0.id == id })
                else { return }
                self.draft.clips?[index].include = value
            })
    }

    func connect(_ value: Receiver?) {
        let sameConnection = connection?.matches(value?.url) == true && connection?.token == value?.token
        connection = value
        discovery = UUID()
        if sameConnection { return }
        for old in environments { cache?.clear(old) }
        environments = []
        receiver = nil
        refreshID = UUID()
        refreshError = nil
        loading = false
        rows = []
        if draft.submittedTo == nil {
            select(nil)
            draft.selectedOn = nil
        }
    }

    func discover(
        loadConnection: () -> Receiver? = Receiver.load,
        saveConnection: (Receiver) throws -> Void = { try $0.save() }
    ) async {
        guard let connection else { return }
        let revision = discovery
        // Older receivers have no peer list and still work as a single Mac.
        var directory = connection
        if directory.peers == nil {
            let peers: [String]? = try? await connection.call(.environments, "", transport: transport)
            guard !Task.isCancelled, revision == discovery else { return }
            if let peers, !peers.isEmpty {
                directory.peers = peers
                if loadConnection() == connection {
                    do {
                        try saveConnection(directory)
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
            models = nil
            loading = false
            refreshID = UUID()
            refreshError = nil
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
        guard draft.needsDestination != true, draft.target == nil, let receiver else { return }
        // The Share Extension can change the suggestion while this app stays open.
        let recent = defaults.dictionary(forKey: "recent")
        let date = recent?["date"] as? Date ?? .distantPast
        let prior = (recent?["receiver"] as? String).flatMap { URL(string: $0) }
        let last =
            date.timeIntervalSinceNow > -900 && receiver.matches(prior)
            ? rows.first { $0.thread == nil && $0.id == recent?["id"] as? String } : nil
        select(last ?? rows.first { $0.thread == nil })
    }

    func choose(_ value: Receiver) {
        guard draft.submittedTo == nil, !busy, value != receiver, environments.contains(value) else { return }
        receiver = value
        refreshID = UUID()
        refreshError = nil
        loading = false
        rows = []
        error = nil
        select(nil)
        // A deliberate Mac switch starts a new suggestion. An automatic
        // restore of the same draft still requires a replacement folder.
        draft.needsDestination = nil
        draft.selectedOn = value.url
    }

    func destinations(on receiver: Receiver, query: String = "") async throws -> [Destination] {
        try await receiver.destinations(query, transport: transport)
    }

    func projects(on receiver: Receiver) async throws -> [Destination] {
        try await receiver.call(.projects, "", transport: transport)
    }

    func refresh() async {
        guard let receiver, !Task.isCancelled else { return }
        let id = UUID()
        refreshID = id
        refreshError = nil
        loading = true
        defer { if refreshID == id { loading = false } }
        if rows.isEmpty {
            rows = cache?.read(receiver).projects ?? []
            suggestProject()
        }
        do {
            let results = try await projects(on: receiver)
            guard !Task.isCancelled, id == refreshID, receiver == self.receiver else { return }
            rows = results.filter { $0.thread == nil }
            cache?.update(receiver) { snapshot in
                snapshot.projects = rows
                let ids = Set(rows.map(\.id))
                snapshot.models = snapshot.models.filter { ids.contains($0.key) }
            }
            // Don't silently reroute a prompt when a cached folder disappears.
            if let target = draft.target, target.thread == nil, draft.submittedTo == nil,
                !rows.contains(where: { $0.id == target.id })
            {
                select(nil)
                draft.needsDestination = true
            }
            suggestProject()
        } catch {
            if !Task.isCancelled, id == refreshID, receiver == self.receiver {
                refreshError = error.localizedDescription
                if self.error == nil { self.error = refreshError }
            }
        }
    }

    func select(_ target: Destination?) {
        if target != nil { draft.needsDestination = nil }
        guard target?.id != draft.target?.id else { return }
        modelGeneration = UUID()
        draft.target = target
        draft.selectedOn = receiver?.url
        draft.model = nil
        draft.pickedModel = nil
        models = nil
        modelError = nil
    }

    func chooseModel(_ model: ThreadModels.Model?) {
        models?.chooseModel(model, pin: true)
        draft.pickedModel = model == nil ? nil : true
        draft.model = model == nil ? nil : models?.selection
    }

    func loadModels() async {
        guard let request = modelRevision, let receiver, let target = draft.target else { return }
        modelError = nil
        if models == nil, var known = cache?.read(receiver).models[target.id] {
            known.restore(draft.model, pin: draft.pickedModel == true)
            cachedModels = true
            models = known
        }
        do {
            var catalog: ThreadModels = try await receiver.call(.models, target.id, transport: transport)
            guard !Task.isCancelled, request == modelRevision, self.receiver == receiver else { return }
            cache?.update(receiver) { $0.models[target.id] = catalog }
            catalog.restore(draft.model, pin: draft.pickedModel == true)
            cachedModels = false
            models = catalog
            if !missingModel { draft.model = catalog.selection.isEmpty ? nil : catalog.selection }
        } catch {
            if !Task.isCancelled, request == modelRevision { modelError = error.localizedDescription }
        }
    }

    func loadFiles() {
        do { files = try Draft.saved(in: draftFolder()) } catch { self.error = error.localizedDescription }
    }

    // A capture can merge into another draft, and a failed send can change
    // the draft ID. Keep the return tied to the attachment through retries.
    private var returnTarget: (urls: [URL], images: [Data])?
    private var openingReturn: UUID?

    func cancelReturn() {
        returnTarget = nil
        openingReturn = nil
    }

    func returnToSource(open: (URL) async -> Bool) async {
        guard receipt?.state == .sent, let target = returnTarget else { return }
        returnTarget = nil
        guard target.images.contains(where: draft.images.contains) else { return }

        // A failed open can complete after backgrounding or a new capture.
        let attempt = UUID()
        openingReturn = attempt
        defer { if openingReturn == attempt { openingReturn = nil } }
        for url in target.urls {
            guard openingReturn == attempt, !(await open(url)) else { return }
        }
    }

    // Only fixed, bare app URLs. Never use the automation's input as a URL
    // or forward any part of the capture to the app being reopened.
    private static let directReturns = [
        "com.hammerandchisel.discord": "discord://",
        "com.apple.mobileslideshow": "photos-redirect://",
        "md.obsidian": "obsidian://",
        "com.tinyspeck.chatlyio": "slack://",
        "ph.telegra.telegraph": "tg://",
        "net.whatsapp.whatsapp": "whatsapp://",
        "com.spotify.client": "spotify://",
        "com.google.ios.youtube": "youtube://",
        "com.burbn.instagram": "instagram://",
        "com.google.gmail": "googlegmail://",
    ]

    private func rememberSource(_ id: String?, images: [Data]) {
        guard let id, id.lowercased() != Bundle.main.bundleIdentifier?.lowercased(),
            id.lowercased() != "com.apple.springboard",
            id.range(of: #"\A[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\z"#, options: .regularExpression) != nil
        else { return }
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [
            URLQueryItem(name: "name", value: "ShotPrompt Return"),
            URLQueryItem(name: "input", value: "text"),
            URLQueryItem(name: "text", value: id),
        ]
        let direct = Self.directReturns[id.lowercased()].flatMap(URL.init(string:))
        returnTarget = ([direct, components.url].compactMap { $0 }, images)
    }

    // The intent opens the app before its capture is ready. Never
    // replace text entered while waiting. The intent already saved the file.
    func receiveCapture(
        _ url: URL, returnApp: String? = nil,
        removeCapture: (URL) throws -> Void = { try Draft.removeFile($0) }
    ) throws {
        cancelReturn()
        if receipt != nil || draft.isEmpty {
            try load(url)
            rememberSource(returnApp, images: draft.images)
            return
        }
        let incoming = try Draft.read(url)
        guard incoming.id != draft.id else { return }
        guard draft.submittedTo == nil, draft.images.count + incoming.images.count <= PhoneShot.maxImages else {
            notice = "New capture in Saved. Your current prompt is still here."
            return
        }
        var merged = draft
        merged.appendCapture(incoming)
        // Save the combined draft before retiring the intent's temporary copy.
        try merged.save(in: url.deletingLastPathComponent())
        draft = merged
        rememberSource(returnApp, images: incoming.images)
        do { try removeCapture(url) } catch {
            notice = "A separate copy of this capture remains in Saved."
        }
    }

    func load(_ url: URL) throws {
        let saved = try Draft.read(url)
        if receipt == nil && !draft.isEmpty && draft.id != saved.id { try draft.save(in: draftFolder()) }
        models = nil
        modelError = nil
        modelGeneration = UUID()
        cancelReturn()
        draft = saved
        if receiver != nil { restoreReceiver() }
        receipt = nil
        notice = nil
        error = nil
    }

    func reset() {
        cancelReturn()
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
            try draft.save(in: draftFolder())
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
            try draft.save(in: draftFolder())
            try old.remove(in: draftFolder())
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
        let shot = PhoneShot(
            id: draft.id, target: target, prompt: draft.message,
            images: draft.images, model: draft.model, videos: draft.videos)
        // Reject oversized combinations before building a large plist and
        // base64 request in the memory-constrained Share Extension.
        if let videos = shot.videos,
            !Recording.fits(frames: shot.images, videoSizes: videos.map(\.count))
        {
            error = "Trim the video or turn it off to fit the 25 MB request limit."
            return
        }
        let previous = draft.submittedTo
        draft.submittedTo = receiver.url
        guard store() else {
            draft.submittedTo = previous
            return
        }
        let submitted = draft
        do {
            // Reuse the immutable submission and UUID after a lost response.
            var result: PhoneReceipt = try await receiver.call(
                shot.videos == nil ? .send : .sendVideo, shot, transport: transport)
            for _ in 0..<10 where result.state == .pending {
                try await Task.sleep(for: .milliseconds(600))
                result = try await receiver.call(.status, shot.id, transport: transport)
            }
            // A delayed reply belongs only to the draft that started this send.
            guard draft.id == shot.id else {
                if result.state == .sent { try submitted.remove(in: draftFolder()) }
                return
            }
            switch result.state {
            case .pending:
                notice = "The Mac has your request. Check again here or in Saved."
            case .failed:
                unlockForEditing(result.message)
            case .sent:
                if target.thread == nil {
                    defaults.set(
                        ["id": target.id, "date": Date(), "receiver": receiver.url.absoluteString],
                        forKey: "recent")
                }
                receipt = result
                try draft.remove(in: draftFolder())
            }
        } catch {
            guard draft.id == shot.id else { return }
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
