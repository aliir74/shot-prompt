import ImageIO
import UIKit
import UniformTypeIdentifiers

enum SharePayload {
    // Photos usually vends a file representation. Some screenshot and text
    // providers instead register a UIKit object, archived by the data API.
    static func load(_ item: NSItemProvider, _ type: UTType) async throws -> Data {
        // A single screenshot can advertise multiple representations. A
        // generic image may be empty or archived even with a usable PNG.
        let formats =
            type == .image
            ? item.registeredTypeIdentifiers.filter {
                $0 != type.identifier && UTType($0)?.conforms(to: .image) == true
            } : []
        for identifier in formats + [type.identifier] {
            let bytes: Data? = await withCheckedContinuation { continuation in
                item.loadDataRepresentation(forTypeIdentifier: identifier) { data, _ in
                    continuation.resume(returning: data)
                }
            }
            guard let bytes, !bytes.isEmpty, !bytes.starts(with: "bplist00".utf8) else { continue }
            if type != .image { return try checked(bytes, type) }
            if let usable = try? checked(bytes, type) { return usable }
        }
        // Object-only providers may also register a concrete image type.
        for identifier in formats {
            if let data = try? await object(item, type, identifier) { return data }
        }
        return try await object(item, type, type.identifier)
    }

    private static func object(_ item: NSItemProvider, _ type: UTType, _ identifier: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            item.loadItem(forTypeIdentifier: identifier, options: nil) { value, error in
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
                    continuation.resume(returning: try checked(result, type))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func checked(_ data: Data, _ type: UTType) throws -> Data {
        guard !data.isEmpty, data.count <= PhoneShot.maxBytes else {
            throw Problem("Use a nonempty attachment under 25 MB.")
        }
        if type == .image {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                CGImageSourceGetCount(source) > 0
            else { throw Problem("Could not read this image.") }
        }
        return data
    }
}
