import Foundation

/// What the disk looks like for one eligible file at reconciliation time.
enum HubLocalFileState: Equatable, Codable {
    /// Stable, hashed.
    case hashed(sha256: String)
    /// Present but not to be judged yet: written less than 30 s ago, or a transcript whose
    /// transcription is still running. It is neither sent nor considered gone.
    case deferred
}

struct HubSyncPlan: Equatable {
    var puts: [String] = []
    var moves: [HubMove] = []
    var trashes: [String] = []

    var isEmpty: Bool { puts.isEmpty && moves.isEmpty && trashes.isEmpty }
}

/// Disk vs manifest, pure. Every path is NFC on both sides before comparison.
enum HubSyncDiff {
    /// - Parameters:
    ///   - local: every eligible file on disk, keyed by vault-relative NFC path.
    ///   - manifest: what the hub holds, trash included.
    ///   - owns: whether a manifest path is within what this Mac syncs. A path outside it
    ///     (another root, a type no longer accepted) is never trashed.
    ///   - frozen: path → sha of a version the hub refused with a final 4xx; not resent
    ///     until the content changes.
    static func plan(
        local: [String: HubLocalFileState],
        manifest: [HubManifestEntry],
        owns: (String) -> Bool,
        frozen: [String: String] = [:]
    ) -> HubSyncPlan {
        // One entry per path; an active entry wins over a trashed one.
        var remote: [String: HubManifestEntry] = [:]
        for entry in manifest where entry.sha256 != nil {
            let path = HubSyncPaths.nfc(entry.path)
            if let existing = remote[path], !existing.isDeleted, entry.isDeleted { continue }
            remote[path] = entry
        }

        var localNFC: [String: HubLocalFileState] = [:]
        for (path, state) in local { localNFC[HubSyncPaths.nfc(path)] = state }

        var puts: [String] = []
        // New paths the hub has never seen, grouped by content: move candidates.
        var newBySha: [String: [String]] = [:]

        for (path, state) in localNFC {
            guard case .hashed(let sha) = state else { continue }
            if frozen[path] == sha { continue }
            if let entry = remote[path] {
                if entry.isDeleted || entry.sha256?.lowercased() != sha.lowercased() {
                    puts.append(path)
                }
            } else {
                newBySha[sha.lowercased(), default: []].append(path)
            }
        }

        // Active on the hub, gone from disk.
        var goneBySha: [String: [String]] = [:]
        for (path, entry) in remote where !entry.isDeleted && localNFC[path] == nil && owns(path) {
            goneBySha[(entry.sha256 ?? "").lowercased(), default: []].append(path)
        }

        var moves: [HubMove] = []
        var trashes: [String] = []

        // A move only when the pairing is unambiguous: exactly one file left with this
        // content and exactly one appeared. Anything else is sent and trashed, never guessed.
        for (sha, gone) in goneBySha {
            if gone.count == 1, let appeared = newBySha[sha], appeared.count == 1 {
                moves.append(HubMove(from: gone[0], to: appeared[0]))
                newBySha[sha] = nil
            } else {
                trashes.append(contentsOf: gone)
            }
        }
        for (_, paths) in newBySha { puts.append(contentsOf: paths) }

        return HubSyncPlan(
            puts: sortedForUpload(puts),
            moves: moves.sorted { $0.from < $1.from },
            trashes: trashes.sorted()
        )
    }

    /// Notes first, audio last, then by path for a stable order.
    static func sortedForUpload(_ paths: [String]) -> [String] {
        paths.sorted {
            let (a, b) = (HubSyncPaths.priority(of: $0), HubSyncPaths.priority(of: $1))
            return a != b ? a < b : $0 < $1
        }
    }

    /// A file just written (or a transcript on hold) that the hub has never seen may be the
    /// other half of a move: trashing its old path now would turn the move into trash + a
    /// fresh upload. Trashing waits until no such file remains.
    static func shouldPostponeTrash(local: [String: HubLocalFileState], manifest: [HubManifestEntry],
                                    ignoring: Set<String> = []) -> Bool {
        let known = Set(manifest.map { HubSyncPaths.nfc($0.path) })
        return local.contains { path, state in
            state == .deferred && !ignoring.contains(path) && !known.contains(HubSyncPaths.nfc(path))
        }
    }

    /// A trash that would empty most of what the hub holds is far more likely a vault that
    /// failed to mount or a wrong setting than a real decision. Refused, with an error.
    static func isSuspiciousMassTrash(trashCount: Int, activeOwnedCount: Int) -> Bool {
        trashCount > 20 && trashCount * 2 > activeOwnedCount
    }
}
