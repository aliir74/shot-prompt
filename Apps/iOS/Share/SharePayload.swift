import UIKit
import UniformTypeIdentifiers

enum SharePayload {
    // Photos usually vends a file representation. Some screenshot and text
    // providers instead register a UIKit object, archived by the data API.
    static func load(_ item: NSItemProvider, _ type: UTType) async throws -> Data {
        let bytes: Data? = await withCheckedContinuation { continuation in
            item.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
        if let bytes, !bytes.starts(with: "bplist00".utf8) {
            return try checked(bytes)
        }
        return try await withCheckedThrowingContinuation { continuation in
            item.loadItem(forTypeIdentifier: type.identifier, options: nil) { value, error in
                do {
                    let result: Data
                    switch value {
                    case let image as UIImage where type == .image:
                        guard let data = image.jpegData(compressionQuality: 0.95) else {
                            throw Problem("Could not load image.")
                        }
                        result = data
                    case let text as String where type == .plainText:
                        result = Data(text.utf8)
                    case let link as URL where type == .url && !link.isFileURL:
                        result = link.dataRepresentation
                    case let data as Data:
                        result = data
                    default:
                        throw error ?? Problem("Could not read the shared item.")
                    }
                    continuation.resume(returning: try checked(result))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func checked(_ data: Data) throws -> Data {
        guard !data.isEmpty, data.count <= PhoneShot.maxBytes else {
            throw Problem("Use a nonempty attachment under 25 MB.")
        }
        return data
    }
}
