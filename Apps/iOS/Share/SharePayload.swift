import UIKit
import ImageIO
import UniformTypeIdentifiers

enum SharePayload {
    // Photos usually vends a file representation. Some screenshot and text
    // providers instead register a UIKit object, archived by the data API.
    static func load(_ item: NSItemProvider, _ type: UTType) async throws -> Data {
        // A single screenshot can advertise multiple representations. A
        // generic image may be empty or archived even with a usable PNG.
        let formats = type == .image ? item.registeredTypeIdentifiers.filter {
            $0 != type.identifier && UTType($0)?.conforms(to: .image) == true
        } : []
        for identifier in formats + [type.identifier] {
            let bytes: Data? = await withCheckedContinuation { continuation in
                item.loadDataRepresentation(forTypeIdentifier: identifier) { data, _ in
                    continuation.resume(returning: data)
                }
            }
            guard let bytes, !bytes.isEmpty, !bytes.starts(with: "bplist00".utf8) else { continue }
            if type == .image {
                guard bytes.count <= PhoneShot.maxBytes,
                      let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                      CGImageSourceGetCount(source) > 0 else { continue }
            }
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
                    case let file as URL where type == .image && file.isFileURL:
                        // The provider can revoke access as soon as this callback returns.
                        result = try Data(contentsOf: file, options: .mappedIfSafe)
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
