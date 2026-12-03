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

    /// Whole-queue pause after a 429, a 5xx or a network failure: those say « the hub (or
    /// the route to it) is saturated », not « this file is wrong ». Until 0.4.9.1 only the
    /// failing file waited and the next one left at once, so the queue cycled through two
    /// thousand files at the speed of the hub's 429 replies (~40 requests/s).
    private(set) var pausedUntil: Date?
    /// Uploads allowed at once right now: drops to 1 when the hub pushes back, climbs back
    /// one step every `rampUpAfter` successes.
    private(set) var concurrencyLimit = HubSyncQueue.maxConcurrent
    private var consecutiveThrottles = 0
    private var successStreak = 0
    static let rampUpAfter = 10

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
        guard inFlight.count < concurrencyLimit else { return nil }
        if let pausedUntil, pausedUntil > now { return nil }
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
        consecutiveThrottles = 0
        successStreak += 1
        if successStreak >= Self.rampUpAfter, concurrencyLimit < Self.maxConcurrent {
            concurrencyLimit += 1
            successStreak = 0
        }
    }

    /// The hub (or the network) pushed back: the whole queue waits `retryAfter`, or an
    /// exponential delay, then resumes one upload at a time. The job keeps its place.
    mutating func throttle(path: String, now: Date, retryAfter: TimeInterval? = nil) {
        inFlight.remove(path)
        consecutiveThrottles += 1
        successStreak = 0
        concurrencyLimit = 1
        let wait = retryAfter ?? Self.backoff(attempts: consecutiveThrottles)
        let until = now.addingTimeInterval(max(1, wait))
        if let current = pausedUntil, current > until { return }
        pausedUntil = until
    }

    /// Per-file wait (a 5xx that may be this file's fault), on top of `throttle`.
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

    /// At launch: waits and messages left by an earlier run (the 0.4.9.1 429 storm marked
    /// hundreds of files) mean nothing now.
    mutating func clearTransientErrors() {
        for i in jobs.indices {
            jobs[i].attempts = 0
            jobs[i].notBefore = nil
            jobs[i].lastError = nil
        }
    }

    /// Token or URL changed: refusals from the old setup no longer mean anything.
    mutating func clearFrozen() {
        frozen = [:]
    }

    /// The network came back: every waiting job may go now.
    mutating func resetBackoff() {
        for i in jobs.indices { jobs[i].notBefore = nil }
        // A pause the hub asked for (429) is not lifted by the network coming back, but a
        // network failure pause is: both are covered by keeping one upload at a time.
        pausedUntil = nil
        consecutiveThrottles = 0
        concurrencyLimit = 1
    }

    /// When the earliest waiting job becomes eligible; nil if one is eligible now or none waits.
    func nextWake(now: Date) -> Date? {
        var waiting = jobs.filter { !inFlight.contains($0.path) }.compactMap(\.notBefore).filter { $0 > now }
        if let pausedUntil, pausedUntil > now, !jobs.isEmpty { waiting.append(pausedUntil) }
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
