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

/// What one upload attempt came to, as the queue needs to know it.
enum HubUploadOutcome: Equatable {
    /// 2xx: created, updated, restored or unchanged.
    case sent
    /// 429: the hub's quota, for the whole client. `retryAfter` from the header.
    case rateLimited(retryAfter: TimeInterval?)
    /// 5xx, 408, network: may pass on a later try.
    case transient(message: String)
    /// 413, 415, 422…: this content will not be accepted as is.
    case refused(message: String)

    static func from(_ error: VaultHubClientError) -> HubUploadOutcome {
        switch error {
        case .http(429, _, let retryAfter): return .rateLimited(retryAfter: retryAfter)
        case .network(let message): return .transient(message: message)
        case .http(let status, let message, _) where status == 408 || status >= 500:
            return .transient(message: message)
        case .http(_, let message, _): return .refused(message: message)
        case .decoding(let message): return .refused(message: message)
        }
    }
}

/// The upload queue, pure and Codable: persisted as is in Application Support, so an
/// interrupted initial import resumes where it stopped.
///
/// Sending policy, agreed with the hub's side (quota 1 200 requests/min per token,
/// `Retry-After` on every 429):
/// - one upload per path at a time, at most `maxConcurrent` at once, and starts paced to
///   `maxStartsPerMinute` so a normal import stays under the quota;
/// - a 429 suspends the **whole** queue for `Retry-After` (+ 0–1 s jitter), or 2 s, 4 s,
///   8 s… capped at 60 s without the header, then resumes one upload at a time;
/// - a 5xx or a network failure applies the same pause, counts against the file, and after
///   `maxAttempts` the file leaves the queue « à renvoyer » until the next reconciliation;
/// - a refusal (413, 415, 422) freezes that exact content until it changes.
///
/// Until 0.4.9.1 a 429 only held the refused file and the next one left at once: the
/// import cycled through two thousand files at the speed of the refusals (~40 req/s).
struct HubSyncQueue: Codable, Equatable {
    static let maxConcurrent = 3
    static let maxAttempts = 5
    static let maxBackoff: TimeInterval = 60
    /// A wrong token or URL: no point asking again soon.
    static let setupPause: TimeInterval = 600
    static let maxStartsPerMinute = 1000
    static var minStartInterval: TimeInterval { 60 / Double(maxStartsPerMinute) }
    static let rampUpAfter = 10

    private(set) var jobs: [HubUploadJob] = []
    private(set) var frozen: [String: HubFrozenError] = [:]
    /// Files that failed `maxAttempts` times: out of the queue, shown, re-queued by the next
    /// reconciliation (the diff still sees them as missing on the hub).
    private(set) var retryNextCycle: [String: String] = [:]

    // Not persisted: nothing is in flight after a relaunch, and old pauses mean nothing.
    private(set) var inFlight: Set<String> = []
    private(set) var pausedUntil: Date?
    /// Uploads allowed at once right now: 1 after the hub pushed back, one more every
    /// `rampUpAfter` successes, up to `maxConcurrent`.
    private(set) var concurrencyLimit = HubSyncQueue.maxConcurrent
    private var lastStart: Date?
    private var consecutivePushbacks = 0
    private var successStreak = 0
    private var pausedByRateLimit = false

    enum CodingKeys: String, CodingKey { case jobs, frozen, retryNextCycle }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        jobs = try c.decodeIfPresent([HubUploadJob].self, forKey: .jobs) ?? []
        frozen = try c.decodeIfPresent([String: HubFrozenError].self, forKey: .frozen) ?? [:]
        retryNextCycle = try c.decodeIfPresent([String: String].self, forKey: .retryNextCycle) ?? [:]
    }

    var pendingCount: Int { jobs.count }

    /// Adds or refreshes a job. A new content resets the attempts and lifts a freeze; a
    /// file waiting for the next cycle is back in.
    mutating func enqueue(path: String, sha256: String) {
        if let frozenEntry = frozen[path] {
            if frozenEntry.sha256 == sha256 { return }
            frozen[path] = nil
        }
        retryNextCycle[path] = nil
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
        if let pausedUntil, pausedUntil.timeIntervalSince(now) > 0.001 { return nil }
        // The tolerance matters: `nextWake` answers `lastStart + interval`, and a wake at
        // exactly that date must be let through, or the queue stalls on a rounding error.
        if let lastStart, now.timeIntervalSince(lastStart) < Self.minStartInterval - 0.001 { return nil }
        guard let job = jobs.first(where: {
            !inFlight.contains($0.path) && ($0.notBefore ?? .distantPast) <= now && !holding($0.path)
        }) else { return nil }
        inFlight.insert(job.path)
        lastStart = now
        return job
    }

    /// Applies the policy to one finished attempt. `jitter` (0–1 s) is added to every pause
    /// so several clients never come back on the same second; tests pass a fixed value.
    mutating func record(_ outcome: HubUploadOutcome, for job: HubUploadJob, now: Date, jitter: TimeInterval = 0) {
        inFlight.remove(job.path)
        switch outcome {
        case .sent:
            jobs.removeAll { $0.path == job.path && $0.sha256 == job.sha256 }
            consecutivePushbacks = 0
            successStreak += 1
            if successStreak >= Self.rampUpAfter, concurrencyLimit < Self.maxConcurrent {
                concurrencyLimit += 1
                successStreak = 0
            }
        case .rateLimited(let retryAfter):
            // Not the file's fault: it keeps its place and its attempt count.
            pushBack(now: now, wait: retryAfter, jitter: jitter, rateLimited: true)
        case .transient(let message):
            pushBack(now: now, wait: nil, jitter: jitter, rateLimited: false)
            guard let index = jobs.firstIndex(where: { $0.path == job.path }) else { return }
            jobs[index].attempts += 1
            jobs[index].lastError = message
            if jobs[index].attempts >= Self.maxAttempts {
                retryNextCycle[job.path] = message
                jobs.remove(at: index)
            } else {
                jobs[index].notBefore = now.addingTimeInterval(Self.backoff(attempts: jobs[index].attempts) + jitter)
            }
        case .refused(let message):
            jobs.removeAll { $0.path == job.path && $0.sha256 == job.sha256 }
            frozen[job.path] = HubFrozenError(sha256: job.sha256, message: message, date: now)
        }
    }

    /// Suspends every upload until `until` (a 429 met by a reconciliation request, a bad
    /// token), with one upload at a time afterwards.
    mutating func pause(until: Date, rateLimited: Bool = true) {
        consecutivePushbacks += 1
        pausedByRateLimit = rateLimited
        successStreak = 0
        concurrencyLimit = 1
        if let current = pausedUntil, current > until { return }
        pausedUntil = until
    }

    /// The upload went back to the queue without a verdict (sync stopped mid-flight).
    mutating func release(path: String) {
        inFlight.remove(path)
    }

    /// The file is gone or no longer eligible.
    mutating func drop(path: String) {
        inFlight.remove(path)
        jobs.removeAll { $0.path == path }
    }

    /// Lifts freezes and « à renvoyer » marks whose file no longer exists or is no longer eligible.
    mutating func forgetFrozen(keeping paths: Set<String>) {
        frozen = frozen.filter { paths.contains($0.key) }
        retryNextCycle = retryNextCycle.filter { paths.contains($0.key) }
    }

    /// At launch: waits and messages left by an earlier run mean nothing now.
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
        retryNextCycle = [:]
    }

    /// The network came back: waits caused by its absence are over. A pause the hub asked
    /// for stays (it is about the quota, not the route).
    mutating func networkReturned(now: Date) {
        for i in jobs.indices { jobs[i].notBefore = nil }
        if pausedByRateLimit, let pausedUntil, pausedUntil > now { return }
        pausedUntil = nil
        concurrencyLimit = 1
    }

    /// When the earliest waiting job may start; nil if one may start now or none waits.
    func nextWake(now: Date) -> Date? {
        var gate = pausedUntil ?? .distantPast
        if let lastStart { gate = max(gate, lastStart.addingTimeInterval(Self.minStartInterval)) }
        let candidates = jobs.filter { !inFlight.contains($0.path) }
            .map { max($0.notBefore ?? .distantPast, gate) }
        guard let earliest = candidates.min(), earliest.timeIntervalSince(now) > 0.001 else { return nil }
        return earliest
    }

    var frozenPathsToSha: [String: String] { frozen.mapValues(\.sha256) }

    /// 2 s, 4 s, 8 s… capped at 60 s.
    static func backoff(attempts: Int) -> TimeInterval {
        let exponent = min(max(attempts - 1, 0), 16)
        return min(maxBackoff, 2 * pow(2, Double(exponent)))
    }

    private mutating func pushBack(now: Date, wait: TimeInterval?, jitter: TimeInterval, rateLimited: Bool) {
        consecutivePushbacks += 1
        pausedByRateLimit = rateLimited
        successStreak = 0
        concurrencyLimit = 1
        let delay = (wait ?? Self.backoff(attempts: consecutivePushbacks)) + jitter
        let until = now.addingTimeInterval(max(0.5, delay))
        if let current = pausedUntil, current > until { return }
        pausedUntil = until
    }

    private static func orderKey(_ path: String) -> String {
        "\(HubSyncPaths.priority(of: path))|\(path)"
    }
}
