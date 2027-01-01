import Foundation

// Compiled by SwiftPM on macOS and both iOS targets. A destination is issued
// by one receiver. No request supplies a working directory or CLI flags.
public struct Destination: Codable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let detail: String
    public let thread: String?
    public let environment: String?

    public init(id: String, title: String, detail: String, thread: String? = nil, environment: String? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
        self.thread = thread
        self.environment = environment
    }
}

public struct PhoneShot: Codable {
    public static func hasContent(prompt: String, images: [Data]) -> Bool {
        !images.isEmpty || !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static let maxImages = 4
    public static let maxText = 64 * 1024
    public static let maxBytes = 25 * 1024 * 1024
    public let id: UUID
    public let target: Destination
    public let prompt: String
    public let images: [Data]
    // Nil keeps the encoded digest of pre-video submissions stable on retry.
    public let videos: [Data]?

    public static func videoExtension(_ data: Data) -> String? {
        guard data.count >= 16, data.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8) else { return nil }
        let brand = String(decoding: data.dropFirst(8).prefix(4), as: UTF8.self)
        switch brand {
        case "qt  ": return "mov"
        case "isom", "iso2", "mp41", "mp42", "avc1", "M4V ", "iso5", "iso6": return "mp4"
        default: return nil
        }
    }
    public let model: [String: String]?

    public init(
        id: UUID, target: Destination, prompt: String, images: [Data], model: [String: String]?, videos: [Data]? = nil
    ) {
        self.id = id
        self.target = target
        self.prompt = prompt
        self.images = images
        self.videos = videos
        self.model = model
    }
}

public struct PhoneReceipt: Codable {
    public enum State: String, Codable { case pending, sent, failed }
    public let state: State
    public let message: String
    public let appLink: String?

    public init(_ state: State, _ message: String, appLink: String? = nil) {
        self.state = state
        self.message = message
        self.appLink = appLink
    }
}

public enum PhoneRoute: String, CaseIterable {
    case environments = "/v1/environments"
    case projects = "/v1/projects"
    case destinations = "/v1/destinations"
    case models = "/v1/models"
    case send = "/v1/send"
    // Older receivers ignore unknown JSON fields. Never let them confirm a partial send.
    case sendVideo = "/v1/send-video"
    case status = "/v1/status"
}

// Keep page identifiers in explicitly shared links. Drop credentials,
// fragments, tracking and unknown parameters (which can contain secrets).
public func sharedWebLink(_ url: URL) -> String? {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
        ["https", "http"].contains(parts.scheme?.lowercased()),
        let host = parts.host, !host.isEmpty
    else { return nil }
    parts.user = nil
    parts.password = nil
    parts.fragment = nil
    var keys: Set<String> = ["id", "page"]
    if host.lowercased() == "youtube.com" || host.lowercased().hasSuffix(".youtube.com")
        || host.lowercased() == "youtu.be"
    {
        keys.formUnion(["v", "list", "t", "index", "start"])
    }
    let items = parts.queryItems?.filter { keys.contains($0.name) } ?? []
    parts.queryItems = items.isEmpty ? nil : items
    return parts.string
}
