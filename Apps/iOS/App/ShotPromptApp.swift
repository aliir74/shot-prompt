import AppIntents
import SwiftUI
import UniformTypeIdentifiers

@main
struct ShotPromptApp: App {
    @StateObject private var composer = Composer()
    @Environment(\.scenePhase) private var phase

    var body: some Scene { WindowGroup(makeContent: content) }

    var content: () -> CaptureScene {
        {
            CaptureScene(
                composer: composer, phase: phase, connection: Receiver.load, consume: consumeCapture,
                open: Self.open)
        }
    }

    @MainActor static func open(_ url: URL) async -> Bool {
        guard UIApplication.shared.applicationState == .active else { return false }
        return await UIApplication.shared.open(url)
    }

    @MainActor static func transition(
        to phase: ScenePhase, composer: Composer, connection: () -> Receiver?, consume: () -> Void
    ) {
        if phase == .active {
            if !composer.busy {
                let current = connection()
                if current != composer.connection { composer.connect(current) }
            }
            composer.syncDefault()
            consume()
        } else if phase == .background {
            CaptureIntent.source = nil
            composer.cancelReturn()
            if !composer.draft.isEmpty && composer.receipt == nil { _ = composer.store() }
        }
    }

    func consumeCapture() {
        Self.consumeCapture(composer: composer, defaults: Draft.defaults, folder: { try Draft.folder })
    }

    @MainActor static func consumeCapture(composer: Composer, defaults: UserDefaults, folder: () throws -> URL) {
        guard !composer.busy, !composer.importing, let id = defaults.string(forKey: "capture"),
            UUID(uuidString: id) != nil
        else { return }
        let source = CaptureIntent.source
        do {
            try composer.receiveCapture(
                folder().appendingPathComponent(id),
                returnApp: source?.id.uuidString == id ? source?.bundleID : nil)
        } catch {
            guard (error as? CocoaError)?.code == .fileReadNoSuchFile else {
                composer.error = error.localizedDescription
                return  // Retain both the capture and its source for retry.
            }
        }
        defaults.removeObject(forKey: "capture")
        if source?.id.uuidString == id { CaptureIntent.source = nil }
    }
}

struct CaptureScene: View {
    @ObservedObject var composer: Composer
    let phase: ScenePhase
    let connection: () -> Receiver?
    let consume: () -> Void
    let open: @MainActor (URL) async -> Bool

    var body: some View {
        ComposerView(composer: composer)
            .onAppear { consume() }
            .onChange(of: phase) { _, value in
                ShotPromptApp.transition(to: value, composer: composer, connection: connection, consume: consume)
            }
            .onChange(of: composer.receipt?.state) { _, state in
                // Loading the next capture clears the previous receipt, sometimes
                // before the scene is active. Leave the new target intact.
                guard state == .sent else { return }
                guard phase == .active else {
                    composer.cancelReturn()
                    return
                }
                Task { @MainActor in
                    await composer.returnToSource(open: open)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .captureReady)) { _ in consume() }
            .onChange(of: composer.importing) { _, importing in if !importing { consume() } }
            .onChange(of: composer.busy) { _, busy in if !busy { consume() } }
    }
}

extension Notification.Name {
    static let captureReady = Notification.Name("ShotPromptCaptureReady")
}

struct CaptureIntent: ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "Compose in ShotPrompt"
    static var description = IntentDescription(
        "Confirm a screenshot or recording in ShotPrompt to choose a T3 thread and review your prompt.")
    // Xcode 16's iOS 18 SDK predates dynamic foreground modes.
    #if compiler(>=6.2)
        @available(iOS 26, *)
        static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }
    #endif

    @Parameter(title: "Screenshot or recording", supportedContentTypes: [.image, .movie])
    var screenshot: IntentFile

    @Parameter(
        title: "Return App Bundle ID",
        description:
            "Use Get Current App’s Bundle Identifier. Install ShotPrompt Return for apps without a direct link.")
    var returnApp: String?

    // Foreground intent and scene share a process. Never persist the source
    // app with the draft or include it in the request sent to the Mac.
    @MainActor static var source: (id: UUID, bundleID: String)?

    // Only Shortcuts can bring the app forward. Tests replace the question and the shared folder.
    typealias Confirm = (CaptureIntent, IntentDialog) async throws -> Void
    #if compiler(>=6.2)
        @MainActor static var confirm: Confirm = { intent, question in
            if #available(iOS 26, *) {
                try await intent.continueInForeground(question, alwaysConfirm: true)
            } else {
                try await intent.requestToContinueInForeground(question)
            }
        }
    #else
        @MainActor static var confirm: Confirm = { try await $0.requestToContinueInForeground($1) }
    #endif
    @MainActor static var folder: () throws -> URL = { try Draft.folder }

    @MainActor func perform() async throws -> some IntentResult {
        let movie = Recording.isMovie(type: screenshot.type, filename: screenshot.filename)
        let question: IntentDialog =
            movie
            ? "Open ShotPrompt to choose still frames or include the original recording?"
            : "Open ShotPrompt and attach this screenshot to a prompt?"
        try await Self.confirm(self, question)
        try await Self.importCapture(screenshot, returnApp: returnApp, defaults: Draft.defaults, folder: Self.folder)
        NotificationCenter.default.post(name: .captureReady, object: nil)
        return .result()
    }

    @MainActor static func importCapture(
        _ screenshot: IntentFile, returnApp: String?, defaults: UserDefaults, folder: () throws -> URL
    ) async throws {
        let movie = Recording.isMovie(type: screenshot.type, filename: screenshot.filename)
        var draft = Draft()
        // Set this before frame extraction can suspend. Leaving the app
        // clears it, even if the import finishes after we come back.
        Self.source = returnApp.map { (draft.id, $0) }
        var saved = false
        defer { if !saved, Self.source?.id == draft.id { Self.source = nil } }
        if movie {
            if let url = screenshot.fileURL {
                draft.append(try await Recording.prepare(from: url, limit: PhoneShot.maxImages))
            } else {
                let ext = screenshot.type?.preferredFilenameExtension ?? (screenshot.filename as NSString).pathExtension
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension(ext.isEmpty ? "mov" : ext)
                try screenshot.data.write(to: url, options: .atomic)
                draft.append(try await Recording(url: url).consume(limit: PhoneShot.maxImages))
            }
        } else {
            try draft.addImage(screenshot.data)
        }
        try draft.save(in: folder())
        saved = true
        defaults.set(draft.id.uuidString, forKey: "capture")
    }
}
