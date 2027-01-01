import CryptoKit
import Foundation
import Security

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct Rejection: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct Receiver: Codable, Equatable {
    let url: URL
    let token: String
    // Cached with the credential, so an unavailable directory does not
    // silently change the destination. Nil on pre-discovery installations.
    var peers: [String]?

    init(address: String, token: String) throws {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw.contains("://") ? raw : "https://" + raw),
            let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
            url.query == nil, url.fragment == nil, ["", "/"].contains(url.path),
            !secret.isEmpty, !secret.contains(where: \.isWhitespace)
        else {
            throw Problem("Enter the Mac’s HTTPS address and receiver token.")
        }
        var secure = url.scheme == "https"
        #if DEBUG && targetEnvironment(simulator)
            secure = secure || (url.scheme == "http" && host == "127.0.0.1")
        #endif
        guard secure else { throw Problem("Use HTTPS to protect your token and captures.") }
        self.url = url
        self.token = secret
    }

    // The app and extension share a single Keychain item. Do not keep a
    // second copy in the app group, clipboard, draft files or diagnostics.
    // Both targets use the same first keychain-access-groups entitlement.
    // Let Security resolve its signed prefix, which Info.plist cannot supply.
    private static var item: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "receiver",
            kSecAttrService as String: "ShotPrompt",
        ]
    }

    static func load() -> Receiver? { load(copy: SecItemCopyMatching) }

    static func load(copy: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus) -> Receiver? {
        var query = item
        query[kSecReturnData as String] = true
        var data: CFTypeRef?
        guard copy(query as CFDictionary, &data) == errSecSuccess,
            let value = data as? Data
        else { return nil }
        return try? JSONDecoder().decode(Self.self, from: value)
    }

    func save(
        update: (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate,
        add: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd
    ) throws {
        let attributes =
            [
                kSecValueData as String: try JSONEncoder().encode(self),
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ] as [String: Any]
        var status = update(Self.item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = Self.item
            for (key, value) in attributes { item[key] = value }
            status = add(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw Problem("Keychain access failed (\(status)). Check the signing team.")
        }
    }

    static func forget(remove: (CFDictionary) -> OSStatus = SecItemDelete) throws {
        let status = remove(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Problem("Could not remove the saved connection.")
        }
    }

    private struct Failure: Decodable { let message: String }
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)

    static func liveTransport(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }

    func call<Input: Encodable, Output: Decodable>(
        _ route: PhoneRoute, _ input: Input,
        transport: Transport = Receiver.liveTransport
    ) async throws -> Output {
        // PhoneRoute already includes the leading slash. Set the whole path so
        // Foundation versions agree when the saved origin also ends in a slash.
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.path = route.rawValue
        guard let endpoint = parts?.url else { throw Problem("Invalid receiver address.") }
        var request = URLRequest(url: endpoint, timeoutInterval: route == .environments ? 5 : 25)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(input)
        guard data.count <= PhoneShot.maxBytes else {
            throw Rejection(
                message: route == .sendVideo
                    ? "Trim the video or turn it off to fit the 25 MB request limit."
                    : "Remove an attachment to fit the 25 MB request limit.")
        }
        request.httpBody = data
        let (body, response) = try await perform(request, transport: transport)
        guard let http = response as? HTTPURLResponse else { throw Problem("The receiver did not answer.") }
        guard (200...299).contains(http.statusCode) else {
            if route == .projects && http.statusCode == 404 {
                // Earlier Macs return projects and recent threads together.
                return try await call(.destinations, "", transport: transport)
            }
            if route == .sendVideo && http.statusCode == 404 {
                throw Rejection(message: "Update ShotPrompt on the Mac or turn off video to send still frames.")
            }
            if http.statusCode == 400 && (route == .send || route == .sendVideo) {
                throw Rejection(
                    message: (try? JSONDecoder().decode(Failure.self, from: body))?.message
                        ?? "Select the destination again and check your attachments.")
            }
            if http.statusCode == 401 { throw Problem("The Mac rejected the token. Check Settings.") }
            if http.statusCode == 404 && route != .status {
                throw Problem("Update ShotPrompt on the Mac and check that it uses t3-dispatch.")
            }
            throw Problem(
                (try? JSONDecoder().decode(Failure.self, from: body))?.message
                    ?? "Receiver error (\(http.statusCode)).")
        }
        return try JSONDecoder().decode(Output.self, from: body)
    }

    // A share can wake the VPN. Retry once on the same URL with the same
    // bytes and UUID, so a lost acknowledgment cannot start a second turn.
    private func perform(_ request: URLRequest, transport: Transport) async throws -> (Data, URLResponse) {
        do { return try await transport(request) } catch let error as URLError
            where [
                .networkConnectionLost, .notConnectedToInternet,
                .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
            ].contains(error.code)
        {
            try await Task.sleep(for: .milliseconds(750))
            return try await transport(request)
        }
    }

    func destinations(_ query: String, transport: Transport) async throws -> [Destination] {
        try await call(.destinations, query, transport: transport)
    }
}

extension Receiver {
    private var machine: String { url.host?.lowercased().components(separatedBy: ".").first ?? "" }

    var name: String {
        if machine.hasSuffix("personal-mac") { return "Home Mac" }
        if machine.hasSuffix("office-mac") { return "Office Mac" }
        return machine.replacingOccurrences(of: "-", with: " ").capitalized
    }

    // Compare only receiver origins. Keep the stored URL intact for old drafts.
    func matches(_ other: URL?) -> Bool {
        guard let other, other.scheme == url.scheme, other.user == nil, other.password == nil,
            other.query == nil, other.fragment == nil, ["", "/"].contains(other.path)
        else { return false }
        let defaultPort = url.scheme == "https" ? 443 : 80
        return url.host?.lowercased() == other.host?.lowercased()
            && (url.port ?? defaultPort) == (other.port ?? defaultPort)
    }

    // Share the token only with HTTPS peers advertised by the configured
    // receiver on its own Tailscale network. A draft URL is never authority.
    func environments(_ addresses: [String]) -> [Receiver] {
        var result = [self]
        let domain = url.host?.lowercased().split(separator: ".").dropFirst() ?? []
        guard domain.count == 3, domain.suffix(2) == ["ts", "net"] else { return result }
        for address in addresses {
            guard let peer = try? Receiver(address: address, token: token),
                peer.url.scheme == "https",
                peer.url.host?.lowercased().split(separator: ".").dropFirst() == domain,
                !result.contains(where: { $0.matches(peer.url) })
            else { continue }
            result.append(peer)
        }
        return result
    }

    func preferred(in choices: [Receiver], saved: String?) -> Receiver {
        let endpoint = saved.flatMap { URL(string: $0) }
        return choices.first { $0.matches(endpoint) } ?? choices.first { $0.machine == "work-mac" } ?? self
    }
}

// The app and Share Extension use the same protected, backup-excluded folder.
// Each Mac has its own snapshot. A missed or concurrent write costs one refresh.
struct PickerCache {
    struct Snapshot: Codable {
        let credential: Data
        var projects: [Destination] = []
        var models: [String: ThreadModels] = [:]
    }

    let folder: URL

    private func file(_ receiver: Receiver) -> URL {
        let name = SHA256.hash(data: Data(receiver.url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent("picker-" + name + ".json")
    }

    func read(_ receiver: Receiver) -> Snapshot {
        let credential = Data(SHA256.hash(data: Data(receiver.token.utf8)))
        if let saved = try? JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file(receiver))),
            saved.credential == credential
        {
            return saved
        }
        return Snapshot(credential: credential)
    }

    func update(_ receiver: Receiver, _ edit: (inout Snapshot) -> Void) {
        var snapshot = read(receiver)
        edit(&snapshot)
        try? JSONEncoder().encode(snapshot).write(to: file(receiver), options: [.atomic, .completeFileProtection])
    }

    func clear(_ receiver: Receiver) {
        try? FileManager.default.removeItem(at: file(receiver))
    }
}
