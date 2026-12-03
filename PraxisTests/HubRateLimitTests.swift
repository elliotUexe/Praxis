import XCTest

/// A hub with a per-token quota over a sliding 60 s window, like steelmountain's
/// (1 200 requests/min, `Retry-After` on every 429).
private struct SimulatedHub {
    let quotaPerMinute: Int
    let sendsRetryAfter: Bool
    private(set) var accepted: [Date] = []

    init(quotaPerMinute: Int, sendsRetryAfter: Bool) {
        self.quotaPerMinute = quotaPerMinute
        self.sendsRetryAfter = sendsRetryAfter
    }

    mutating func request(at now: Date) -> HubUploadOutcome {
        accepted.removeAll { now.timeIntervalSince($0) >= 60 }
        guard accepted.count < quotaPerMinute else {
            let wait = ceil(accepted[0].addingTimeInterval(60).timeIntervalSince(now))
            return .rateLimited(retryAfter: sendsRetryAfter ? max(1, wait) : nil)
        }
        accepted.append(now)
        return .sent
    }
}

/// Virtual-time import of thousands of files through the real queue policy.
final class HubRateLimitSimulationTests: XCTestCase {
    struct Report {
        var completed = 0
        var rateLimited = 0
        var maxInFlight = 0
        var maxStartsPerSecond = 0
        var startsDuringPause = 0
        var duration: TimeInterval = 0
    }

    private func simulate(files: Int, quota: Int, retryAfter: Bool, latency: TimeInterval = 0.05) -> Report {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var queue = HubSyncQueue()
        for i in 0..<files { queue.enqueue(path: String(format: "01_IMT/f%05d.md", i), sha256: "\(i)") }
        var hub = SimulatedHub(quotaPerMinute: quota, sendsRetryAfter: retryAfter)
        var now = t0
        var inFlight: [(done: Date, job: HubUploadJob, outcome: HubUploadOutcome)] = []
        var starts: [Date] = []
        var pauseEnd = Date.distantPast
        var report = Report()

        for _ in 0..<2_000_000 {
            while let job = queue.takeNext(now: now) {
                if now < pauseEnd { report.startsDuringPause += 1 }
                starts.append(now)
                inFlight.append((now.addingTimeInterval(latency), job, hub.request(at: now)))
            }
            report.maxInFlight = max(report.maxInFlight, inFlight.count)
            if queue.pendingCount == 0 && inFlight.isEmpty { break }
            let nextDone = inFlight.map(\.done).min()
            let wake = queue.nextWake(now: now)
            guard let next = [nextDone, wake].compactMap({ $0 }).min() else { break }
            now = max(now, next)
            let finished = inFlight.filter { $0.done <= now }
            inFlight.removeAll { $0.done <= now }
            for item in finished {
                queue.record(item.outcome, for: item.job, now: now, jitter: 0.5)
                switch item.outcome {
                case .sent: report.completed += 1
                case .rateLimited:
                    report.rateLimited += 1
                    pauseEnd = max(pauseEnd, queue.pausedUntil ?? pauseEnd)
                default: break
                }
            }
        }
        // Densest second of starts.
        var lo = 0
        for hi in starts.indices {
            while starts[hi].timeIntervalSince(starts[lo]) >= 1 { lo += 1 }
            report.maxStartsPerSecond = max(report.maxStartsPerSecond, hi - lo + 1)
        }
        report.duration = now.timeIntervalSince(t0)
        print("SIMULATION files=\(files) quota=\(quota)/min retryAfter=\(retryAfter) → \(report)")
        return report
    }

    /// The real quota: a 3 000-file import never meets a single 429.
    func testThreeThousandFilesUnderTheRealQuotaWithoutAny429() {
        let r = simulate(files: 3000, quota: 1200, retryAfter: true)
        XCTAssertEqual(r.completed, 3000)
        XCTAssertEqual(r.rateLimited, 0)
        XCTAssertLessThanOrEqual(r.maxInFlight, HubSyncQueue.maxConcurrent)
        XCTAssertLessThanOrEqual(r.maxStartsPerSecond, 17) // 1 000/min pacing
    }

    /// A much stricter hub: 429s happen, but only a handful per minute, and nothing leaves
    /// while Retry-After runs.
    func testStrictQuotaWithRetryAfterIsRespected() {
        let r = simulate(files: 3000, quota: 300, retryAfter: true)
        XCTAssertEqual(r.completed, 3000)
        XCTAssertEqual(r.startsDuringPause, 0)
        XCTAssertLessThan(r.rateLimited, 60, "≈ one push-back per quota window, not a storm")
        XCTAssertLessThanOrEqual(r.maxInFlight, HubSyncQueue.maxConcurrent)
    }

    /// Without the header: exponential back-off capped at 60 s, still no storm.
    func testStrictQuotaWithoutRetryAfterBacksOff() {
        let r = simulate(files: 2000, quota: 300, retryAfter: false)
        XCTAssertEqual(r.completed, 2000)
        XCTAssertEqual(r.startsDuringPause, 0)
        XCTAssertLessThan(r.rateLimited, 150)
    }
}

// MARK: - Mock hub over URLProtocol

final class MockHubProtocol: URLProtocol {
    struct Reply { var status: Int; var headers: [String: String] = [:]; var body = Data("{}".utf8) }
    static var handler: ((URLRequest) -> Reply)?
    static var log: [(Date, URLRequest)] = []
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.log.append((Date(), request))
        let reply = Self.handler?(request) ?? Reply(status: 500)
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: reply.headers.merging(["Content-Type": "application/json"]) { a, _ in a })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class HubMockServerTests: XCTestCase {
    private var client: VaultHubClient!
    private var folder: URL!

    override func setUp() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockHubProtocol.self]
        client = VaultHubClient(baseURL: URL(string: "http://fsociety:8130")!, token: "test-token",
                                session: URLSession(configuration: config))
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        MockHubProtocol.log = []
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        MockHubProtocol.handler = nil
    }

    private func file(_ name: String) -> URL {
        let url = folder.appendingPathComponent(name)
        try? Data("note \(name)".utf8).write(to: url)
        return url
    }

    func testPutSendsHeadersAndReads429RetryAfter() async {
        MockHubProtocol.handler = { _ in .init(status: 429, headers: ["Retry-After": "7"],
                                                body: Data(#"{"message":"Erreur 429 : Trop de requêtes."}"#.utf8)) }
        do {
            _ = try await client.put(fileURL: file("a.md"), path: "01_IMT/E\u{0301}co/a b.md", sha256: "abc", capturedAt: nil)
            XCTFail("429 expected")
        } catch let error as VaultHubClientError {
            XCTAssertEqual(HubUploadOutcome.from(error), .rateLimited(retryAfter: 7))
        } catch {
            XCTFail("\(error)")
        }
        let request = MockHubProtocol.log.first?.1
        XCTAssertEqual(request?.httpMethod, "PUT")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "X-Vault-Path"), "01_IMT/%C3%89co/a%20b.md")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "X-Vault-Sha256"), "abc")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
    }

    /// Real time, real client, real queue: the hub answers 429 + Retry-After: 1 on the 6th
    /// request; nothing reaches it during that second, and every file arrives exactly once.
    func testQueueAndClientHonourRetryAfterAgainstMockHub() async throws {
        var count = 0
        var refusedAt: Date?
        MockHubProtocol.handler = { request in
            count += 1
            if count == 6 {
                refusedAt = Date()
                return .init(status: 429, headers: ["Retry-After": "1"])
            }
            let path = request.value(forHTTPHeaderField: "X-Vault-Path") ?? ""
            return .init(status: 200, body: Data(#"{"path":"\#(path)","action":"created"}"#.utf8))
        }
        var queue = HubSyncQueue()
        var urls: [String: URL] = [:]
        for i in 0..<12 {
            let path = "01_IMT/n\(i).md"
            urls[path] = file("n\(i).md")
            queue.enqueue(path: path, sha256: "\(i)")
        }
        let deadline = Date().addingTimeInterval(20)
        while queue.pendingCount > 0, Date() < deadline {
            if let job = queue.takeNext(now: Date()) {
                do {
                    _ = try await client.put(fileURL: urls[job.path]!, path: job.path, sha256: job.sha256, capturedAt: nil)
                    queue.record(.sent, for: job, now: Date())
                } catch let error as VaultHubClientError {
                    queue.record(.from(error), for: job, now: Date(), jitter: 0.2)
                }
            } else if let wake = queue.nextWake(now: Date()) {
                try await Task.sleep(nanoseconds: UInt64(max(0.01, wake.timeIntervalSinceNow) * 1_000_000_000))
            }
        }
        XCTAssertEqual(queue.pendingCount, 0)
        let refused = try XCTUnwrap(refusedAt)
        let duringPause = MockHubProtocol.log.filter { $0.0 > refused && $0.0 < refused.addingTimeInterval(1.0) }
        XCTAssertTrue(duringPause.isEmpty, "a request left during Retry-After")
        let sentPaths = MockHubProtocol.log.compactMap { $0.1.value(forHTTPHeaderField: "X-Vault-Path") }
        XCTAssertEqual(Set(sentPaths).count, 12)
        XCTAssertEqual(sentPaths.count, 13) // 12 files + the one retried after the 429
    }
}
