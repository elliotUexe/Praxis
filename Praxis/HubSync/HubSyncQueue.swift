import Foundation

struct HubUploadJob: Codable, Equatable {
    var path: String
    var sha256: String
    var attempts: Int = 0
    var notBefore: Date?
    var lastError: String?
}

struct HubFrozenError: Codable, Equatable {
    var sha256: String
    var message: String
    var date: Date
}

/// The upload queue, pure and Codable: persisted as is in Application Support, so an
/// interrupted initial import resumes where it stopped.
///
/// Rules: one upload per path at a time, at most `maxConcurrent` at once, notes before
/// documents before audio, exponential wait after a transient failure, and a final 4xx
/// freezes that exact content until it changes.
struct HubSyncQueue: Codable, Equatable {
    static let maxConcurrent = 3
    static let maxBackoff: TimeInterval = 600

    private(set) var jobs: [HubUploadJob] = []
    private(set) var frozen: [String: HubFrozenError] = [:]
    /// Not persisted: nothing is in flight after a relaunch.
    private(set) var inFlight: Set<String> = []

    enum CodingKeys: String, CodingKey { case jobs, frozen }

    var pendingCount: Int { jobs.count }

    /// Adds or refreshes a job. A new content resets the attempts and lifts a freeze.
    mutating func enqueue(path: String, sha256: String) {
        if let frozenEntry = frozen[path] {
            if frozenEntry.sha256 == sha256 { return }
            frozen[path] = nil
        }
        if let index = jobs.firstIndex(where: { $0.path == path }) {
            if jobs[index].sha256 != sha256 {
                jobs[index].sha256 = sha256
                jobs[index].attempts = 0
                jobs[index].notBefore = nil
                jobs[index].lastError = nil
            }
            return
        }
        let job = HubUploadJob(path: path, sha256: sha256)
        let key = Self.orderKey(path)
        let insertAt = jobs.firstIndex { Self.orderKey($0.path) > key } ?? jobs.count
        jobs.insert(job, at: insertAt)
    }

    /// The next job allowed to start now, marked in flight; nil if none.
    mutating func takeNext(now: Date, holding: (String) -> Bool = { _ in false }) -> HubUploadJob? {
        guard inFlight.count < Self.maxConcurrent else { return nil }
        guard let job = jobs.first(where: {
            !inFlight.contains($0.path) && ($0.notBefore ?? .distantPast) <= now && !holding($0.path)
        }) else { return nil }
        inFlight.insert(job.path)
        return job
    }

    /// Sent. The job stays if its content changed while it was in flight.
    mutating func complete(path: String, sha256: String) {
        inFlight.remove(path)
        jobs.removeAll { $0.path == path && $0.sha256 == sha256 }
    }

    /// Transient failure (network, 429, 5xx): wait, then try again.
    mutating func retryLater(path: String, now: Date, retryAfter: TimeInterval? = nil, message: String? = nil) {
        inFlight.remove(path)
        guard let index = jobs.firstIndex(where: { $0.path == path }) else { return }
        jobs[index].attempts += 1
        jobs[index].lastError = message
        let wait = retryAfter ?? Self.backoff(attempts: jobs[index].attempts)
        jobs[index].notBefore = now.addingTimeInterval(wait)
    }

    /// Final refusal: shown, not retried until the file changes.
    mutating func freeze(path: String, sha256: String, message: String, now: Date) {
        inFlight.remove(path)
        jobs.removeAll { $0.path == path && $0.sha256 == sha256 }
        frozen[path] = HubFrozenError(sha256: sha256, message: message, date: now)
    }

    /// The file is gone or no longer eligible.
    mutating func drop(path: String) {
        inFlight.remove(path)
        jobs.removeAll { $0.path == path }
    }

    /// Lifts a freeze whose file no longer exists or is no longer eligible.
    mutating func forgetFrozen(keeping paths: Set<String>) {
        frozen = frozen.filter { paths.contains($0.key) }
    }

    /// Token or URL changed: refusals from the old setup no longer mean anything.
    mutating func clearFrozen() {
        frozen = [:]
    }

    /// The network came back: every waiting job may go now.
    mutating func resetBackoff() {
        for i in jobs.indices { jobs[i].notBefore = nil }
    }

    /// When the earliest waiting job becomes eligible; nil if one is eligible now or none waits.
    func nextWake(now: Date) -> Date? {
        let waiting = jobs.filter { !inFlight.contains($0.path) }.compactMap(\.notBefore).filter { $0 > now }
        return waiting.min()
    }

    var frozenPathsToSha: [String: String] { frozen.mapValues(\.sha256) }

    static func backoff(attempts: Int) -> TimeInterval {
        let exponent = min(max(attempts - 1, 0), 16)
        return min(maxBackoff, 5 * pow(2, Double(exponent)))
    }

    private static func orderKey(_ path: String) -> String {
        "\(HubSyncPaths.priority(of: path))|\(path)"
    }
}
