import SwiftUI
import AppIntents
import UniformTypeIdentifiers

@main
struct ShotPromptApp: App {
    @StateObject private var composer = Composer()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ComposerView(composer: composer)
                .onAppear { consumeCapture() }
                .onChange(of: phase) { _, value in
                    if value == .active {
                        let current = Receiver.load()
                        if !composer.busy, current != composer.connection { composer.connect(current) }
                        composer.syncDefault()
                        consumeCapture()
                    }
                    if value == .background && !composer.draft.isEmpty && composer.receipt == nil {
                        _ = composer.store()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .captureReady)) { _ in consumeCapture() }
                .onChange(of: composer.importing) { _, importing in if !importing { consumeCapture() } }
                .onChange(of: composer.busy) { _, busy in if !busy { consumeCapture() } }
        }
    }

    private func consumeCapture() {
        guard !composer.busy, !composer.importing, let id = Draft.defaults.string(forKey: "capture"),
              UUID(uuidString: id) != nil else { return }
        do {
            try composer.receiveCapture(Draft.folder.appendingPathComponent(id))
            Draft.defaults.removeObject(forKey: "capture")
        } catch {
            if (error as? CocoaError)?.code == .fileReadNoSuchFile {
                Draft.defaults.removeObject(forKey: "capture")
            } else { composer.error = error.localizedDescription }
        }
    }
}

private extension Notification.Name {
    static let captureReady = Notification.Name("ShotPromptCaptureReady")
}

struct CaptureIntent: ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "Compose in ShotPrompt"
    static var description = IntentDescription("Confirm a screenshot or recording in ShotPrompt to choose a T3 thread and review your prompt.")
    // Xcode 16's iOS 18 SDK predates dynamic foreground modes.
    #if compiler(>=6.2)
    @available(iOS 26, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }
    #endif

    @Parameter(title: "Screenshot or recording", supportedContentTypes: [.image, .movie])
    var screenshot: IntentFile

    @MainActor func perform() async throws -> some IntentResult {
        let movie = Recording.isMovie(type: screenshot.type, filename: screenshot.filename)
        let question: IntentDialog = movie
            ? "Open ShotPrompt and attach four still frames from this recording?"
            : "Open ShotPrompt and attach this screenshot to a prompt?"
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            try await continueInForeground(question, alwaysConfirm: true)
        } else {
            try await requestToContinueInForeground(question)
        }
        #else
        try await requestToContinueInForeground(question)
        #endif
        var draft = Draft()
        if movie {
            if let url = screenshot.fileURL {
                draft.images = try await Recording.frames(from: url, limit: PhoneShot.maxImages)
            } else {
                let ext = screenshot.type?.preferredFilenameExtension ?? (screenshot.filename as NSString).pathExtension
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension(ext.isEmpty ? "mov" : ext)
                let movieData = screenshot.data
                try await Task.detached(priority: .userInitiated) { try movieData.write(to: url, options: .atomic) }.value
                draft.images = try await Recording(url: url).consume(limit: PhoneShot.maxImages)
            }
        } else {
            let jpeg = try await Draft.prepareJPEG(screenshot.data)
            try draft.appendPreparedImage(jpeg)
        }
        let prepared = draft
        try await Task.detached(priority: .userInitiated) { try prepared.save() }.value
        Draft.defaults.set(draft.id.uuidString, forKey: "capture")
        NotificationCenter.default.post(name: .captureReady, object: nil)
        return .result()
    }
}
