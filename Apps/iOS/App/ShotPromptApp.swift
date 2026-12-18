import SwiftUI
import AppIntents

@main
struct ShotPromptApp: App {
    @StateObject private var composer = Composer()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ComposerView(composer: composer)
                .tint(.indigo)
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

struct CaptureIntent: AppIntent {
    static var title: LocalizedStringResource = "Compose in ShotPrompt"
    static var description = IntentDescription("Open a screenshot in ShotPrompt to choose a T3 thread and review your prompt.")
    static var openAppWhenRun: Bool { true }

    @Parameter(title: "Screenshot", supportedContentTypes: [.image])
    var screenshot: IntentFile

    @MainActor func perform() async throws -> some IntentResult {
        var draft = Draft()
        try draft.addImage(screenshot.data)
        try draft.save()
        Draft.defaults.set(draft.id.uuidString, forKey: "capture")
        NotificationCenter.default.post(name: .captureReady, object: nil)
        return .result()
    }
}
