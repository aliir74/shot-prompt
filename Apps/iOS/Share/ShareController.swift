import SwiftUI
import UniformTypeIdentifiers
import PDFKit

final class ShareController: UIViewController {
    private let composer = Composer()

    override func viewDidLoad() {
        super.viewDidLoad()
        composer.importing = true
        let content = ComposerView(composer: composer, close: { [weak self] in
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
            let hasMovie = providers.contains {
                $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier) &&
                !$0.hasItemConformingToTypeIdentifier(UTType.livePhoto.identifier)
            }
            if !hasMovie && providers.count > 1 && providers.allSatisfy({ $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }) {
                do {
                    let batch = Array(providers.prefix(PhoneShot.maxImages))
                    var jpegs = Array<Data?>(repeating: nil, count: batch.count)
                    try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                        for (index, item) in batch.enumerated() {
                            group.addTask(priority: .userInitiated) {
                                let raw = try await SharePayload.load(item, .image)
                                return (index, try Draft.jpeg(raw))
                            }
                        }
                        for try await (index, data) in group { jpegs[index] = data }
                    }
                    for jpeg in jpegs.compactMap({ $0 }) { try composer.draft.appendPreparedImage(jpeg) }
                    if providers.count > PhoneShot.maxImages {
                        composer.error = Problem("Each prompt can include up to four images.").localizedDescription
                    }
                } catch { composer.error = error.localizedDescription }
                return
            }
            for (index, item) in providers.enumerated() {
                let remaining = providers.dropFirst(index + 1).filter {
                    $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) ||
                    $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                }
                do { try await read(item, reserving: remaining.count) }
                catch { composer.error = error.localizedDescription }
            }
        }
    }

    private func read(_ item: NSItemProvider, reserving: Int) async throws {
        if item.hasItemConformingToTypeIdentifier(UTType.movie.identifier),
           !item.hasItemConformingToTypeIdentifier(UTType.livePhoto.identifier) {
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
            let jpeg = try await Draft.prepareJPEG(image)
            try composer.draft.appendPreparedImage(jpeg)
        } else if item.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
            let data = try await SharePayload.load(item, .pdf)
            let text = try await Task.detached(priority: .userInitiated) { () -> String in
                guard let pdf = PDFDocument(data: data), let text = pdf.string, !text.isEmpty else {
                    throw Problem("No selectable text in this PDF. Share a screenshot instead.")
                }
                return text
            }.value
            try add(text)
        } else if item.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                  !item.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let data = try await SharePayload.load(item, .url)
            guard let link = URL(dataRepresentation: data, relativeTo: nil),
                  let text = sharedWebLink(link) else { throw Problem("Only web links can be shared.") }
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
