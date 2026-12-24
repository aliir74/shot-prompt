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
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// Per-receiver cache of public destinations and model catalogs in the shared
// App Group. Never stores receiver tokens or draft content.
final class ReceiverCache: @unchecked Sendable {
    static let shared = ReceiverCache(folder: ReceiverCache.defaultFolder())

    private struct Snapshot: Codable {
        var destinations: [Destination] = []
        var models: [String: Data] = [:]
    }

    private let folder: URL?
    private let lock = NSLock()
    private let io = DispatchQueue(label: "shot-prompt.ios.cache", qos: .utility)
    private var memory: [String: Snapshot] = [:]

    init(folder: URL?) {
        self.folder = folder
    }

    private static func defaultFolder() -> URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "ShotGroup") as? String,
              let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            return nil
        }
        return base.appendingPathComponent("Library/Caches/ShotPromptCache", isDirectory: true)
    }

    private static func key(for receiver: Receiver) -> String {
        let origin = receiver.originKey
        return SHA256.hash(data: Data(origin.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func fileURL(for key: String) -> URL? {
        folder?.appendingPathComponent(key + ".plist")
    }

    private func loadSnapshot(for key: String) -> Snapshot? {
        lock.lock()
        if let cached = memory[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard let file = fileURL(for: key),
              let data = try? Data(contentsOf: file),
              let decoded = try? PropertyListDecoder().decode(Snapshot.self, from: data) else {
            return nil
        }
        lock.lock()
        if memory[key] == nil { memory[key] = decoded }
        let current = memory[key]
        lock.unlock()
        return current
    }

    private func persist(_ snapshot: Snapshot, for key: String) {
        guard let folder, let file = fileURL(for: key) else { return }
        io.async {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var excluded = folder
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? excluded.setResourceValues(values)
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                try encoder.encode(snapshot).write(to: file, options: [.atomic, .completeFileProtection])
            } catch {}
        }
    }

    func destinations(for receiver: Receiver) -> [Destination]? {
        let rows = loadSnapshot(for: Self.key(for: receiver))?.destinations
        return rows?.isEmpty == false ? rows : nil
    }

    func saveDestinations(_ rows: [Destination], for receiver: Receiver) {
        let k = Self.key(for: receiver)
        lock.lock()
        var snapshot = memory[k] ?? Snapshot()
        snapshot.destinations = rows
        memory[k] = snapshot
        lock.unlock()
        persist(snapshot, for: k)
    }

    func models(for receiver: Receiver, targetID: String) -> ThreadModels? {
        guard let raw = loadSnapshot(for: Self.key(for: receiver))?.models[targetID] else { return nil }
        return try? JSONDecoder().decode(ThreadModels.self, from: raw)
    }

    func saveModels(_ raw: Data, for receiver: Receiver, targetID: String) {
        let k = Self.key(for: receiver)
        lock.lock()
        var snapshot = memory[k] ?? Snapshot()
        snapshot.models[targetID] = raw
        memory[k] = snapshot
        lock.unlock()
        persist(snapshot, for: k)
    }

    func flush() {
        io.sync {}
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
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 6
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    func callData<Input: Encodable>(_ route: PhoneRoute, _ input: Input) async throws -> Data {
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
            if http.statusCode == 404 && route != .status {
                throw Problem("Update ShotPrompt on the Mac and check that it uses t3-dispatch.")
            }
            throw Problem((try? JSONDecoder().decode(Failure.self, from: body))?.message
                          ?? "Receiver error (\(http.statusCode)).")
        }
        return body
    }

    func call<Input: Encodable, Output: Decodable>(_ route: PhoneRoute, _ input: Input) async throws -> Output {
        let body = try await callData(route, input)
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
}

extension Receiver {
    var originKey: String {
        let scheme = url.scheme?.lowercased() ?? "https"
        let host = url.host?.lowercased() ?? ""
        let defaultPort = scheme == "https" ? 443 : 80
        return "\(scheme)://\(host):\(url.port ?? defaultPort)"
    }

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

extension Destination {
    // Instant local filtering on already-loaded destinations while remote search runs.
    static func localMatches(in rows: [Destination], query: String) -> [Destination] {
        let terms = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return rows }
        return rows.enumerated().compactMap { index, row -> (Int, Int, Destination)? in
            let title = row.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
            let detail = row.detail.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
            let combined = title + "\n" + detail
            let words = combined.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            var score = 0
            for term in terms {
                if title.hasPrefix(term) { score += 120 }
                else if words.contains(where: { $0.hasPrefix(term) }) { score += 100 }
                else if title.contains(term) { score += 80 }
                else if detail.contains(term) { score += 50 }
                else { return nil }
            }
            return (index, score, row)
        }
        .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
        .map(\.2)
    }

    static func mergedSearch(remote: [Destination], local: [Destination]) -> [Destination] {
        var seen = Set<String>()
        return (remote + local).filter { seen.insert($0.id).inserted }
    }
}
