import Foundation
import UniformTypeIdentifiers

enum VaultHubClientError: Error, Equatable {
    /// No route, timeout, refused connection: wait and retry.
    case network(String)
    case http(status: Int, message: String, retryAfter: TimeInterval?)
    case decoding(String)

    var isTransient: Bool {
        switch self {
        case .network: return true
        case .http(let status, _, _): return status == 408 || status == 429 || status >= 500
        case .decoding: return false
        }
    }

    var isAuthFailure: Bool {
        if case .http(401, _, _) = self { return true }
        return false
    }

    /// The setup is wrong (token without the right, bad URL), not the file: blocks the whole
    /// sync instead of freezing every file one by one.
    var isSetupFailure: Bool {
        if case .http(let status, _, _) = self { return [401, 403, 404, 405].contains(status) }
        return false
    }

    var displayMessage: String {
        switch self {
        case .network(let m): return "Hub injoignable : \(m)"
        case .http(_, let m, _): return m
        case .decoding(let m): return "Réponse du hub illisible : \(m)"
        }
    }
}

/// The hub's `/v1/vault/*` endpoints. The Mac always calls; nothing listens here.
///
/// The token is read from the Keychain by the caller and only ever travels in the
/// `Authorization` header: never logged, never in a URL.
struct VaultHubClient {
    let baseURL: URL
    let token: String
    let session: URLSession

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        // Idle timeout per request; a 2 GB upload on the LAN keeps the connection busy, so
        // this never cuts a transfer that is moving.
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 6 * 3600
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = HubSyncQueue.maxConcurrent + 1
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    func config() async throws -> HubVaultConfig {
        try await getJSON("v1/vault/config")
    }

    func manifest() async throws -> HubManifest {
        try await getJSON("v1/vault/manifest")
    }

    /// Streams the file from disk: a 2 GB recording never sits in memory.
    /// Any 2xx is a success; the body is informative only.
    func put(fileURL: URL, path: String, sha256: String, capturedAt: Date?) async throws -> HubPutResponse? {
        var request = makeRequest("v1/vault/files", method: "PUT")
        request.setValue(HubSyncPaths.headerValue(for: path), forHTTPHeaderField: "X-Vault-Path")
        request.setValue(sha256, forHTTPHeaderField: "X-Vault-Sha256")
        if let capturedAt {
            request.setValue(Self.iso8601.string(from: capturedAt), forHTTPHeaderField: "X-Hub-Captured-At")
        }
        request.setValue(Self.contentType(for: path), forHTTPHeaderField: "Content-Type")
        let (data, response) = try await perform { try await session.upload(for: request, fromFile: fileURL) }
        guard let http = response as? HTTPURLResponse else { throw VaultHubClientError.network("réponse non HTTP") }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.httpError(status: http.statusCode, data: data, headers: http)
        }
        return try? JSONDecoder().decode(HubPutResponse.self, from: data)
    }

    /// `PUT /v1/praxis/snapshot`: the whole task list, already encoded. Any 2xx is a success.
    func putSnapshot(body: Data, sha256: String) async throws {
        var request = makeRequest("v1/praxis/snapshot", method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(sha256, forHTTPHeaderField: "X-Snapshot-Sha256")
        request.httpBody = body
        let (data, response) = try await perform { try await session.data(for: request) }
        guard let http = response as? HTTPURLResponse else { throw VaultHubClientError.network("réponse non HTTP") }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.httpError(status: http.statusCode, data: data, headers: http)
        }
    }

    func moves(_ moves: [HubMove]) async throws -> HubMovesResponse {
        try await postJSON("v1/vault/moves", body: ["moves": moves])
    }

    func trash(_ paths: [String]) async throws -> HubTrashResponse {
        try await postJSON("v1/vault/trash", body: ["paths": paths])
    }

    // MARK: - Plumbing

    /// Steelmountain's inbox: proposals and Pierre's own operations from the Todo École page.
    /// `includeClaimed` asks again for everything not yet confirmed (recovery only).
    func inbox(includeClaimed: Bool) async throws -> HubInboxResponse {
        var request = makeRequest("v1/praxis/inbox", method: "GET")
        if includeClaimed, var components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false) {
            components.queryItems = [URLQueryItem(name: "include_claimed", value: "true")]
            request.url = components.url
        }
        let (data, response) = try await perform { try await session.data(for: request) }
        return try decode(data, response)
    }

    private func makeRequest(_ path: String, method: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func getJSON<T: Decodable>(_ path: String) async throws -> T {
        let request = makeRequest(path, method: "GET")
        let (data, response) = try await perform { try await session.data(for: request) }
        return try decode(data, response)
    }

    private func postJSON<T: Decodable, B: Encodable>(_ path: String, body: B) async throws -> T {
        var request = makeRequest(path, method: "POST")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await perform { try await session.data(for: request) }
        return try decode(data, response)
    }

    private func perform(_ call: () async throws -> (Data, URLResponse)) async throws -> (Data, URLResponse) {
        do {
            return try await call()
        } catch let error as URLError {
            throw VaultHubClientError.network(error.localizedDescription)
        }
    }

    private func decode<T: Decodable>(_ data: Data, _ response: URLResponse) throws -> T {
        guard let http = response as? HTTPURLResponse else {
            throw VaultHubClientError.network("réponse non HTTP")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.httpError(status: http.statusCode, data: data, headers: http)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw VaultHubClientError.decoding(String(describing: error))
        }
    }

    static func httpError(status: Int, data: Data, headers: HTTPURLResponse?) -> VaultHubClientError {
        let body = try? JSONDecoder().decode(HubErrorBody.self, from: data)
        let fallback: String
        switch status {
        case 401: fallback = "Jeton invalide."
        case 403: fallback = "Accès refusé par le hub."
        case 413: fallback = "Fichier trop gros pour le hub."
        case 415, 422: fallback = "Fichier refusé par le hub."
        case 429: fallback = "Trop de requêtes, le hub demande d'attendre."
        default: fallback = "Erreur \(status) du hub."
        }
        let message = body?.message ?? body?.detail ?? fallback
        let retryAfter = headers?.value(forHTTPHeaderField: "Retry-After").flatMap(parseRetryAfter)
        return .http(status: status, message: message, retryAfter: retryAfter)
    }

    /// Seconds, or an HTTP date.
    static func parseRetryAfter(_ value: String) -> TimeInterval? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if let seconds = TimeInterval(trimmed) { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: trimmed).map { max(0, $0.timeIntervalSinceNow) }
    }

    static func contentType(for path: String) -> String {
        let ext = HubSyncPaths.fileExtension(of: path)
        switch ext {
        case "md": return "text/markdown; charset=utf-8"
        case "txt": return "text/plain; charset=utf-8"
        default:
            return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        }
    }

    static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
}
