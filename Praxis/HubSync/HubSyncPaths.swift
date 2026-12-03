import Foundation

/// Path rules for the hub sync, pure.
///
/// macOS hands out file names in NFD (`é` = `e` + U+0301); the hub stores NFC. Every path
/// is normalised to NFC the moment it enters the sync, so the diff never sees the same
/// file twice under two spellings.
enum HubSyncPaths {
    /// The only vault folder ever sent. Hard limit on the Mac side, whatever the hub's
    /// `roots` say.
    static let syncedFolder = "01_IMT"

    static func nfc(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping
    }

    /// Vault-relative path with `/` separators, NFC; nil when `url` is not under `vaultRoot`.
    static func relativePath(of url: URL, vaultRoot: URL) -> String? {
        let root = nfc(vaultRoot.standardizedFileURL.path)
        let candidate = nfc(url.standardizedFileURL.path)
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard candidate.hasPrefix(prefix) else { return nil }
        let rel = String(candidate.dropFirst(prefix.count))
        return rel.isEmpty ? nil : rel
    }

    /// `X-Vault-Path`: UTF-8 percent-encoding of the NFC path, `/` kept literal.
    static func headerValue(for path: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        allowed.insert("/")
        return nfc(path).addingPercentEncoding(withAllowedCharacters: allowed) ?? nfc(path)
    }

    static func fileExtension(of path: String) -> String {
        (path as NSString).pathExtension.lowercased()
    }

    /// Hidden component anywhere (`.obsidian`, `.trash`, `.DS_Store`, `.praxis`).
    static func hasHiddenComponent(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    static func isUnderSyncedFolder(_ path: String) -> Bool {
        path.hasPrefix(syncedFolder + "/")
    }

    /// Inside one of the hub's roots (an empty root means the whole vault).
    static func isUnderRoots(_ path: String, roots: [String]) -> Bool {
        roots.contains { root in
            root.isEmpty || path == root || path.hasPrefix(root + "/")
        }
    }

    /// Whether a vault-relative path may be sent at all. Packages (`.numbers`…) are
    /// excluded by the scanner, which sees them as directories.
    static func isEligible(_ path: String, extensions: Set<String>, roots: [String]) -> Bool {
        let p = nfc(path)
        return isUnderSyncedFolder(p)
            && isUnderRoots(p, roots: roots)
            && !hasHiddenComponent(p)
            && extensions.contains(fileExtension(of: p))
    }

    /// A file inside a `Transcriptions/` folder: held while a transcription is running,
    /// since the transcript is only final when it ends.
    static func isTranscriptionArtifact(_ path: String) -> Bool {
        path.split(separator: "/").dropLast().contains("Transcriptions")
    }

    /// Upload order for the initial import: notes, then documents and images, audio last
    /// (its transcription on the hub is long).
    static func priority(of path: String) -> Int {
        switch fileExtension(of: path) {
        case "md", "txt": return 0
        case "m4a", "wav", "mp3", "aac", "flac", "ogg", "opus", "aiff", "aif", "caf", "mp4", "mov", "webm":
            return 2
        default: return 1
        }
    }
}
