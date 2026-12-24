import Foundation
import Security
import CryptoKit

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct Rejection: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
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
              !secret.isEmpty, !secret.contains(where: \.isWhitespace) else {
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
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrAccount as String: "receiver",
         kSecAttrService as String: "ShotPrompt"]
    }

    static func load() -> Receiver? {
        var query = item
        query[kSecReturnData as String] = true
        var data: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &data) == errSecSuccess,
              let value = data as? Data else { return nil }
        return try? JSONDecoder().decode(Self.self, from: value)
    }

    func save() throws {
        let attributes = [kSecValueData as String: try JSONEncoder().encode(self),
                          kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as [String: Any]
        var status = SecItemUpdate(Self.item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.item.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Problem("Keychain access failed (\(status)). Check the signing team.") }
    }

    static func forget() throws {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Problem("Could not remove the saved connection.")
        }
    }

    private struct Failure: Decodable { let message: String }
    struct MissingRoute: LocalizedError {
        var errorDescription: String? { "Update ShotPrompt on the Mac and check that it uses t3-dispatch." }
    }
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    func call<Input: Encodable, Output: Decodable>(_ route: PhoneRoute, _ input: Input) async throws -> Output {
        var request = URLRequest(url: url.appendingPathComponent(route.rawValue), timeoutInterval: route == .environments ? 5 : 25)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data = try JSONEncoder().encode(input)
        guard data.count <= PhoneShot.maxBytes else { throw Rejection(message: "Remove an attachment to fit the 25 MB request limit.") }
        request.httpBody = data
        let (body, response) = try await perform(request)
        guard let http = response as? HTTPURLResponse else { throw Problem("The receiver did not answer.") }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 400 && route == .send {
                throw Rejection(message: (try? JSONDecoder().decode(Failure.self, from: body))?.message
                                ?? "Select the destination again and check your attachments.")
            }
            if http.statusCode == 401 { throw Problem("The Mac rejected the token. Check Settings.") }
            if http.statusCode == 404 && route != .status { throw MissingRoute() }
            throw Problem((try? JSONDecoder().decode(Failure.self, from: body))?.message
                          ?? "Receiver error (\(http.statusCode)).")
        }
        return try JSONDecoder().decode(Output.self, from: body)
    }

    // A share can wake the VPN. Retry once on the same URL with the same
    // bytes and UUID, so a lost acknowledgment cannot start a second turn.
    private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do { return try await Self.session.data(for: request) }
        catch let error as URLError where [.networkConnectionLost, .notConnectedToInternet,
                                           .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code) {
            try await Task.sleep(for: .milliseconds(750))
            return try await Self.session.data(for: request)
        }
    }

    func destinations(_ query: String = "") async throws -> [Destination] {
        try await call(.destinations, query)
    }

    typealias Lookup = @MainActor (Receiver, PhoneRoute) async throws -> [Destination]
    static let lookup: Lookup = { try await $0.call($1, "") }

    // Older Macs only have the combined route. Never retry a rejected token
    // or a failed connection as a compatibility probe.
    func initialDestinations(using load: Lookup = lookup) async throws -> (rows: [Destination], needsThreads: Bool) {
        do { return (try await load(self, .projects), true) }
        catch is MissingRoute { return (try await load(self, .destinations), false) }
    }
}

// The last lists each Mac returned, shared by the app and the Share Extension.
// A new screen shows them at once while the Mac answers. The Mac still checks
// every send, so an outdated entry is rejected, never routed elsewhere.
struct ListCache {
    struct Entry: Codable {
        var credential: Data?
        var rows: [Destination] = []
        var models: [String: ThreadModels] = [:]
    }

    let file: URL

    static var shared: ListCache? {
        (try? Draft.folder).map { ListCache(file: $0.appendingPathComponent("lists.json")) }
    }

    private func read() -> [String: Entry] {
        (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))) ?? [:]
    }

    // The other process can rotate the token while this one is suspended.
    // Never read or merge IDs issued for a different credential.
    private func entry(_ receiver: Receiver, in all: [String: Entry]) -> Entry {
        let credential = Data(SHA256.hash(data: Data(receiver.token.utf8)))
        if let saved = all[receiver.url.absoluteString], saved.credential == credential { return saved }
        return Entry(credential: credential)
    }

    func entry(_ receiver: Receiver) -> Entry { entry(receiver, in: read()) }

    // Titles are private: protect the file like a draft. Losing it costs one wait.
    func update(_ receiver: Receiver, _ change: (inout Entry) -> Void) {
        var all = read()
        var value = entry(receiver, in: all)
        change(&value)
        all[receiver.url.absoluteString] = value
        try? JSONEncoder().encode(all).write(to: file, options: [.atomic, .completeFileProtection])
    }

    func clear() { try? FileManager.default.removeItem(at: file) }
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
              other.query == nil, other.fragment == nil, ["", "/"].contains(other.path) else { return false }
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
