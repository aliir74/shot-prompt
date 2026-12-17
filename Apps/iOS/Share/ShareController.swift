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
        }).tint(.indigo)
        let host = UIHostingController(rootView: content)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        Task {
            defer { composer.importing = false }
            for item in providers {
                do { try await read(item) }
                catch { composer.error = error.localizedDescription }
            }
        }
    }

    private func read(_ item: NSItemProvider) async throws {
        if item.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            let image = try await payload(item, .image)
            try composer.draft.addImage(image)
        } else if item.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
            let data = try await payload(item, .pdf)
            guard let pdf = PDFDocument(data: data), let text = pdf.string, !text.isEmpty else {
                throw Problem("No selectable text in this PDF. Share a screenshot instead.")
            }
            try add(text)
        } else if item.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                  !item.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let data = try await payload(item, .url)
            guard let link = URL(dataRepresentation: data, relativeTo: nil),
                  var parts = URLComponents(url: link, resolvingAgainstBaseURL: false),
                  ["https", "http"].contains(parts.scheme) else { throw Problem("Only web links can be shared.") }
            parts.user = nil
            parts.password = nil
            parts.query = nil
            parts.fragment = nil
            try add(parts.string ?? "")
        } else if item.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            let data = try await payload(item, .plainText)
            guard let text = String(data: data, encoding: .utf8) else { throw Problem("Share UTF-8 text or an image.") }
            try add(text)
        } else {
            throw Problem("Share an image, web link, plain text or a PDF with selectable text.")
        }
    }

    private func add(_ text: String) throws {
        guard !text.isEmpty, text.utf8.count + composer.draft.message.utf8.count < PhoneShot.maxText else {
            throw Problem("Shared text was empty or too long. Select a shorter excerpt.")
        }
        composer.draft.context.append(text)
    }

    private func payload(_ item: NSItemProvider, _ type: UTType) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            item.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                if let data, data.count <= PhoneShot.maxBytes {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? Problem("Could not load this attachment. Use a file under 25 MB."))
                }
            }
        }
    }
}
