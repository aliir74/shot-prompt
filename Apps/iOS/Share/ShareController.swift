import PDFKit
import SwiftUI
import UniformTypeIdentifiers

final class ShareController: UIViewController {
    private let composer = Composer()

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
        Task {
            defer { composer.importing = false }
            for (index, item) in providers.enumerated() {
                let remaining = providers.dropFirst(index + 1).filter {
                    $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
                        || $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                }
                do { try await read(item, reserving: remaining.count) } catch {
                    composer.error = error.localizedDescription
                }
            }
        }
    }

    private func read(_ item: NSItemProvider, reserving: Int) async throws {
        if item.hasItemConformingToTypeIdentifier(UTType.movie.identifier),
            !item.hasItemConformingToTypeIdentifier(UTType.livePhoto.identifier)
        {
            let recording: Recording = try await withCheckedThrowingContinuation { continuation in
                item.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, error in
                    guard let url else {
                        continuation.resume(throwing: error ?? Problem("Could not load recording."))
                        return
                    }
                    continuation.resume(with: Result { try Recording.copy(url) })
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
            try add(text)
        } else if item.hasItemConformingToTypeIdentifier(UTType.url.identifier),
            !item.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        {
            let data = try await SharePayload.load(item, .url)
            guard let link = URL(dataRepresentation: data, relativeTo: nil),
                let text = sharedWebLink(link)
            else { throw Problem("Only web links can be shared.") }
            try add(text)
        } else if item.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            let data = try await SharePayload.load(item, .plainText)
            guard let text = String(data: data, encoding: .utf8) else { throw Problem("Share UTF-8 text or an image.") }
            try add(text)
        } else {
            throw Problem("Share an image, recording, web link, plain text or a PDF with selectable text.")
        }
    }

    private func add(_ text: String) throws {
        guard !text.isEmpty, text.utf8.count + composer.draft.message.utf8.count < PhoneShot.maxText else {
            throw Problem("Shared text was empty or too long. Select a shorter excerpt.")
        }
        composer.draft.context.append(text)
    }
}
