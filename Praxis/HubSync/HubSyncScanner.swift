import Foundation
import CryptoKit

struct HubHashCacheEntry: Codable, Equatable {
    var size: Int64
    var mtime: TimeInterval
    var sha256: String
}

/// One walk of `<vault>/01_IMT`. Read only: the scanner opens files for reading and never
/// creates, moves or deletes anything in the vault.
struct HubSyncScanner {
    struct Result {
        var local: [String: HubLocalFileState]
        var cache: [String: HubHashCacheEntry]
        /// Eligible files larger than the hub accepts: shown as errors, never sent, never trashed.
        var tooLarge: [String]
        /// A file was deferred for being written too recently: another pass is due.
        var hasRecentlyWritten: Bool
        /// Creation dates, for `X-Hub-Captured-At`.
        var creationDates: [String: Date]
        /// False when part of the tree could not be read: absence then proves nothing, so
        /// the pass must neither trash nor move.
        var complete: Bool
    }

    static let quietPeriod: TimeInterval = 30

    let vaultRoot: URL
    let extensions: Set<String>
    let roots: [String]
    let maxUploadBytes: Int64
    /// A transcription is running: `Transcriptions/` files wait for it to end.
    let holdTranscriptions: Bool

    var syncedFolderURL: URL { vaultRoot.appendingPathComponent(HubSyncPaths.syncedFolder, isDirectory: true) }

    func scan(previousCache: [String: HubHashCacheEntry], now: Date = Date()) -> Result {
        var local: [String: HubLocalFileState] = [:]
        var cache: [String: HubHashCacheEntry] = [:]
        var tooLarge: [String] = []
        var recent = false
        var creationDates: [String: Date] = [:]

        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey,
                                      .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        var complete = true
        guard let enumerator = FileManager.default.enumerator(
            at: syncedFolderURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in complete = false; return true }
        ) else {
            return Result(local: [:], cache: previousCache, tooLarge: [], hasRecentlyWritten: false,
                          creationDates: [:], complete: false)
        }

        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { complete = false; continue }
            if values.isPackage == true {
                // `.numbers`, `.pages`…: a directory to the file system, one document to the user.
                enumerator.skipDescendants()
                continue
            }
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            guard let path = HubSyncPaths.relativePath(of: url, vaultRoot: vaultRoot),
                  HubSyncPaths.isEligible(path, extensions: extensions, roots: roots) else { continue }

            let size = Int64(values.fileSize ?? 0)
            let mtime = values.contentModificationDate ?? .distantPast
            if let created = values.creationDate { creationDates[path] = created }

            if size > maxUploadBytes {
                tooLarge.append(path)
                local[path] = .deferred
                continue
            }
            if holdTranscriptions && HubSyncPaths.isTranscriptionArtifact(path) {
                local[path] = .deferred
                if let old = previousCache[path] { cache[path] = old }
                continue
            }
            // A date in the future (clock skew, a copied file) is not « being written ».
            let age = now.timeIntervalSince(mtime)
            if age < Self.quietPeriod && age > -60 {
                local[path] = .deferred
                recent = true
                if let old = previousCache[path] { cache[path] = old }
                continue
            }

            let stamp = mtime.timeIntervalSinceReferenceDate
            if let cached = previousCache[path], cached.size == size, cached.mtime == stamp {
                local[path] = .hashed(sha256: cached.sha256)
                cache[path] = cached
            } else if let sha = Self.sha256(of: url) {
                local[path] = .hashed(sha256: sha)
                cache[path] = HubHashCacheEntry(size: size, mtime: stamp, sha256: sha)
            }
            // Unreadable file: left out entirely, as if absent for this pass; but then it
            // would be trashed. Mark it deferred instead so a permission glitch never deletes.
            else {
                local[path] = .deferred
            }
        }
        return Result(local: local, cache: cache, tooLarge: tooLarge.sorted(),
                      hasRecentlyWritten: recent, creationDates: creationDates, complete: complete)
    }

    /// Streaming SHA-256, 1 MB at a time.
    static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do { chunk = try handle.read(upToCount: 1 << 20) } catch { return nil }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
