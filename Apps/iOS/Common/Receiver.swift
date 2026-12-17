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
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct Receiver: Codable, Equatable {
    let url: URL
    let token: String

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
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    func call<Input: Encodable, Output: Decodable>(_ route: PhoneRoute, _ input: Input) async throws -> Output {
        var request = URLRequest(url: url.appendingPathComponent(route.rawValue), timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data = try JSONEncoder().encode(input)
        guard data.count <= PhoneShot.maxBytes else { throw Rejection(message: "Remove an attachment to fit the 25 MB request limit.") }
        request.httpBody = data
        let (body, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Problem("The receiver did not answer.") }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 400 && route == .send {
                throw Rejection(message: (try? JSONDecoder().decode(Failure.self, from: body))?.message
                                ?? "Select the destination again and check your attachments.")
            }
            if http.statusCode == 401 { throw Problem("The Mac rejected the token. Check Connection.") }
            if http.statusCode == 404 && route != .status {
                throw Problem("Update ShotPrompt on the Mac and check that it uses t3-dispatch.")
            }
            throw Problem((try? JSONDecoder().decode(Failure.self, from: body))?.message
                          ?? "Receiver error (\(http.statusCode)).")
        }
        return try JSONDecoder().decode(Output.self, from: body)
    }

    func destinations(_ query: String = "") async throws -> [Destination] {
        try await call(.destinations, query)
    }
}
