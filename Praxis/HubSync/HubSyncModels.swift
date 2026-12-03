import Foundation

/// Wire types of the hub's `/v1/vault/*` API. Pure Codable values, no I/O: shared by the
/// client, the diff and the tests.

struct HubVaultConfig: Codable, Equatable {
    var roots: [String]
    var zone: String?
    var extensions: [String]
    var maxUploadBytes: Int64
    var trashDays: Int?

    enum CodingKeys: String, CodingKey {
        case roots, zone, extensions
        case maxUploadBytes = "max_upload_bytes"
        case trashDays = "trash_days"
    }

    /// Lowercased, without the leading dot: the hub may send either `md` or `.md`.
    var normalizedExtensions: Set<String> {
        Set(extensions.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) })
    }

    /// Roots without surrounding slashes, NFC. An empty string means the whole vault.
    var normalizedRoots: [String] {
        roots.map { HubSyncPaths.nfc($0).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
    }
}

struct HubManifestEntry: Codable, Equatable {
    var path: String
    /// Null while the hub is still processing the file.
    var sha256: String?
    var sizeBytes: Int64?
    var deletedAt: String?
    var status: String?
    var updatedAt: String?
    var documentId: String?

    enum CodingKeys: String, CodingKey {
        case path, sha256, status
        case sizeBytes = "size_bytes"
        case deletedAt = "deleted_at"
        case updatedAt = "updated_at"
        case documentId = "document_id"
    }

    var isDeleted: Bool { deletedAt != nil }
}

struct HubManifest: Codable {
    var files: [HubManifestEntry]
}

struct HubPutResponse: Codable {
    var id: String?
    var path: String
    var action: String
    var sha256: String?
    var course: String?
    var docType: String?

    enum CodingKeys: String, CodingKey {
        case id, path, action, sha256, course
        case docType = "doc_type"
    }
}

struct HubMove: Codable, Equatable, Hashable {
    var from: String
    var to: String
}

struct HubMoveResult: Codable {
    var from: String?
    var to: String?
    var status: String
}

struct HubMovesResponse: Codable {
    var results: [HubMoveResult]
}

struct HubTrashResponse: Codable {
    var trashed: [String]?
    var unknown: [String]?

    // The hub may answer counts instead of lists; either decodes.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        trashed = try? c.decodeIfPresent([String].self, forKey: .trashed)
        unknown = try? c.decodeIfPresent([String].self, forKey: .unknown)
    }

    enum CodingKeys: String, CodingKey { case trashed, unknown }
}

/// The body of a hub error: `{"detail": "...", "message": "Erreur 401 : ..."}`.
struct HubErrorBody: Codable {
    var detail: String?
    var message: String?
}
