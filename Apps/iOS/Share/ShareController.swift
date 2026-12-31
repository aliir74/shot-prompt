import PDFKit
import SwiftUI
import UniformTypeIdentifiers

class ShareController: UIViewController {
    lazy var composer = Composer()

    override func viewDidLoad() {
        super.viewDidLoad()
        composer.importing = true
        let content = ComposerView(
            composer: composer,
            close: { [weak self] in
                self?.extensionContext?.completeRequest(returningItems: nil)
            })
        let host = UIHostingController(rootView: content)
        host.overrideUserInterfaceStyle = .dark
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        Task { await Self.readAll(providers, into: composer) }
    }

    static func readAll(_ providers: [NSItemProvider], into composer: Composer) async {
        defer { composer.importing = false }
        for (index, item) in providers.enumerated() {
            let remaining = providers.dropFirst(index + 1).filter {
                $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
                    || $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
            }
            do { try await Self.read(item, reserving: remaining.count, into: composer) } catch {
                composer.error = error.localizedDescription
            }
        }
    }

    static func copy(_ recording: URL?, _ error: Error?) throws -> Recording {
        if let recording { return try Recording.copy(recording) }
        if let error { throw error }
        throw Problem("Could not load recording.")
    }

    static func read(_ item: NSItemProvider, reserving: Int, into composer: Composer) async throws {
        if item.hasItemConformingToTypeIdentifier(UTType.movie.identifier),
            !item.hasItemConformingToTypeIdentifier(UTType.livePhoto.identifier)
        {
            let recording: Recording = try await withCheckedThrowingContinuation { continuation in
                item.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, error in
                    continuation.resume(with: Result { try copy(url, error) })
                }
            }
            let slots = Recording.slots(used: composer.draft.images.count, reserving: reserving)
            let frames = try await recording.consume(limit: slots)
            composer.draft.images += frames
            composer.notice = "Only still frames will be sent. No video or audio."
        } else if item.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            let image = try await SharePayload.load(item, .image)
            try composer.draft.addImage(image)
        } else if item.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
            let data = try await SharePayload.load(item, .pdf)
            guard let pdf = PDFDocument(data: data), let text = pdf.string, !text.isEmpty else {
                throw Problem("No selectable text in this PDF. Share a screenshot instead.")
            }
            try composer.draft.addSharedText(text)
        } else if item.hasItemConformingToTypeIdentifier(UTType.url.identifier),
            !item.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        {
            let data = try await SharePayload.load(item, .url)
            guard let link = URL(dataRepresentation: data, relativeTo: nil),
                let text = sharedWebLink(link)
            else { throw Problem("Only web links can be shared.") }
            try composer.draft.addSharedText(text)
        } else if item.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            let data = try await SharePayload.load(item, .plainText)
            guard let text = String(data: data, encoding: .utf8) else { throw Problem("Share UTF-8 text or an image.") }
            try composer.draft.addSharedText(text)
        } else {
            throw Problem("Share an image, recording, web link, plain text or a PDF with selectable text.")
        }
    }
}

extension Draft {
    mutating func addSharedText(_ text: String) throws {
        // Validate the actual payload, including the context wrapper, separators and escaped tags.
        let invalid = Problem("Shared text was empty or too long. Select a shorter excerpt.")
        guard !text.isEmpty, text.utf8.count <= PhoneShot.maxText else { throw invalid }
        var candidate = self
        candidate.context.append(text)
        guard candidate.message.utf8.count <= PhoneShot.maxText else { throw invalid }
        self = candidate
    }
}
