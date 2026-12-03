import XCTest

final class HubSyncPathsTests: XCTestCase {
    private let exts: Set<String> = ["md", "txt", "pdf", "m4a", "png"]
    private let roots = ["01_IMT"]

    func testNFDBecomesNFC() {
        let nfd = "01_IMT/2A/INP/E\u{0301}lectronique/Cours.md"
        let nfc = "01_IMT/2A/INP/\u{00C9}lectronique/Cours.md"
        XCTAssertNotEqual(Array(nfd.utf8), Array(nfc.utf8))
        XCTAssertEqual(Array(HubSyncPaths.nfc(nfd).utf8), Array(nfc.utf8))
    }

    func testHeaderEncodesNFCBytesAndKeepsSlashes() {
        let nfd = "01_IMT/E\u{0301}co/a b#c+d%e.md"
        XCTAssertEqual(HubSyncPaths.headerValue(for: nfd), "01_IMT/%C3%89co/a%20b%23c%2Bd%25e.md")
    }

    func testHeaderRoundTrip() {
        let path = "01_IMT/2A/GEM/Stratégie & Marché/Séance 3 (révision).pdf"
        let encoded = HubSyncPaths.headerValue(for: path)
        XCTAssertTrue(encoded.allSatisfy { $0.isASCII })
        XCTAssertEqual(encoded.removingPercentEncoding, HubSyncPaths.nfc(path))
    }

    func testRelativePathFromNFDURL() {
        let root = URL(fileURLWithPath: "/Users/x/Obsidian")
        let url = URL(fileURLWithPath: "/Users/x/Obsidian/01_IMT/E\u{0301}co/n.md")
        XCTAssertEqual(HubSyncPaths.relativePath(of: url, vaultRoot: root), "01_IMT/\u{00C9}co/n.md")
        XCTAssertNil(HubSyncPaths.relativePath(of: URL(fileURLWithPath: "/Users/x/Other/a.md"), vaultRoot: root))
        XCTAssertNil(HubSyncPaths.relativePath(of: URL(fileURLWithPath: "/Users/x/ObsidianBis/a.md"), vaultRoot: root))
    }

    func testEligibility() {
        XCTAssertTrue(HubSyncPaths.isEligible("01_IMT/2A/a.md", extensions: exts, roots: roots))
        XCTAssertTrue(HubSyncPaths.isEligible("01_IMT/2A/scan.PNG", extensions: exts, roots: roots))
        XCTAssertFalse(HubSyncPaths.isEligible("02_Soitec/a.md", extensions: exts, roots: [""]))
        XCTAssertFalse(HubSyncPaths.isEligible("01_IMT/.obsidian/a.md", extensions: exts, roots: roots))
        XCTAssertFalse(HubSyncPaths.isEligible("01_IMT/2A/.DS_Store", extensions: exts, roots: roots))
        XCTAssertFalse(HubSyncPaths.isEligible("01_IMT/2A/a.py", extensions: exts, roots: roots))
        XCTAssertFalse(HubSyncPaths.isEligible("01_IMT/2A/a.md", extensions: exts, roots: ["01_IMT/1A"]))
        XCTAssertFalse(HubSyncPaths.isEligible("01_IMTX/a.md", extensions: exts, roots: [""]))
    }

    func testConfigNormalisesExtensionsAndRoots() {
        let config = HubVaultConfig(roots: ["/01_IMT/"], zone: nil, extensions: [".MD", "pdf"], maxUploadBytes: 10, trashDays: 30)
        XCTAssertEqual(config.normalizedExtensions, ["md", "pdf"])
        XCTAssertEqual(config.normalizedRoots, ["01_IMT"])
    }

    func testTranscriptionArtifactAndPriority() {
        XCTAssertTrue(HubSyncPaths.isTranscriptionArtifact("01_IMT/2A/INP/Auto/Transcriptions/x.txt"))
        XCTAssertFalse(HubSyncPaths.isTranscriptionArtifact("01_IMT/2A/INP/Auto/Transcriptions.md"))
        XCTAssertLessThan(HubSyncPaths.priority(of: "a.md"), HubSyncPaths.priority(of: "a.pdf"))
        XCTAssertLessThan(HubSyncPaths.priority(of: "a.pdf"), HubSyncPaths.priority(of: "a.m4a"))
    }
}

final class HubSyncDiffTests: XCTestCase {
    private func entry(_ path: String, _ sha: String, deleted: Bool = false) -> HubManifestEntry {
        HubManifestEntry(path: path, sha256: sha, sizeBytes: 1, deletedAt: deleted ? "2026-12-01T00:00:00Z" : nil,
                         status: nil, updatedAt: nil, documentId: nil)
    }
    private let ownsAll: (String) -> Bool = { _ in true }

    func testCreation() {
        let plan = HubSyncDiff.plan(local: ["01_IMT/a.md": .hashed(sha256: "aa")], manifest: [], owns: ownsAll)
        XCTAssertEqual(plan, HubSyncPlan(puts: ["01_IMT/a.md"]))
    }

    func testUnchangedIsNothing() {
        let plan = HubSyncDiff.plan(local: ["01_IMT/a.md": .hashed(sha256: "aa")],
                                    manifest: [entry("01_IMT/a.md", "AA")], owns: ownsAll)
        XCTAssertTrue(plan.isEmpty)
    }

    func testModification() {
        let plan = HubSyncDiff.plan(local: ["01_IMT/a.md": .hashed(sha256: "bb")],
                                    manifest: [entry("01_IMT/a.md", "aa")], owns: ownsAll)
        XCTAssertEqual(plan.puts, ["01_IMT/a.md"])
        XCTAssertTrue(plan.trashes.isEmpty)
    }

    func testRestoredFromTrash() {
        let plan = HubSyncDiff.plan(local: ["01_IMT/a.md": .hashed(sha256: "aa")],
                                    manifest: [entry("01_IMT/a.md", "aa", deleted: true)], owns: ownsAll)
        XCTAssertEqual(plan.puts, ["01_IMT/a.md"])
    }

    func testDeletion() {
        let plan = HubSyncDiff.plan(local: [:], manifest: [entry("01_IMT/a.md", "aa")], owns: ownsAll)
        XCTAssertEqual(plan.trashes, ["01_IMT/a.md"])
    }

    func testAlreadyTrashedIsNotTrashedAgain() {
        let plan = HubSyncDiff.plan(local: [:], manifest: [entry("01_IMT/a.md", "aa", deleted: true)], owns: ownsAll)
        XCTAssertTrue(plan.isEmpty)
    }

    func testMoveToAnotherCourse() {
        let plan = HubSyncDiff.plan(
            local: ["01_IMT/2A/INP/Auto/n.md": .hashed(sha256: "aa")],
            manifest: [entry("01_IMT/2A/INP/Elec/n.md", "aa")],
            owns: ownsAll
        )
        XCTAssertEqual(plan.moves, [HubMove(from: "01_IMT/2A/INP/Elec/n.md", to: "01_IMT/2A/INP/Auto/n.md")])
        XCTAssertTrue(plan.puts.isEmpty)
        XCTAssertTrue(plan.trashes.isEmpty)
    }

    func testAmbiguousMoveIsSentAndTrashed() {
        let plan = HubSyncDiff.plan(
            local: ["01_IMT/x/1.md": .hashed(sha256: "aa"), "01_IMT/x/2.md": .hashed(sha256: "aa")],
            manifest: [entry("01_IMT/y/1.md", "aa")],
            owns: ownsAll
        )
        XCTAssertTrue(plan.moves.isEmpty)
        XCTAssertEqual(Set(plan.puts), ["01_IMT/x/1.md", "01_IMT/x/2.md"])
        XCTAssertEqual(plan.trashes, ["01_IMT/y/1.md"])
    }

    func testMoveOntoTrashedPathIsARestorePlusTrash() {
        let plan = HubSyncDiff.plan(
            local: ["01_IMT/b.md": .hashed(sha256: "aa")],
            manifest: [entry("01_IMT/a.md", "aa"), entry("01_IMT/b.md", "aa", deleted: true)],
            owns: ownsAll
        )
        XCTAssertEqual(plan.puts, ["01_IMT/b.md"])
        XCTAssertEqual(plan.trashes, ["01_IMT/a.md"])
    }

    func testNFDLocalMatchesNFCManifest() {
        let plan = HubSyncDiff.plan(
            local: ["01_IMT/E\u{0301}co/n.md": .hashed(sha256: "aa")],
            manifest: [entry("01_IMT/\u{00C9}co/n.md", "aa")],
            owns: ownsAll
        )
        XCTAssertTrue(plan.isEmpty)
    }

    func testDeferredIsNeitherSentNorTrashed() {
        let plan = HubSyncDiff.plan(
            local: ["01_IMT/T/Transcriptions/x.txt": .deferred, "01_IMT/new.md": .deferred],
            manifest: [entry("01_IMT/T/Transcriptions/x.txt", "aa")],
            owns: ownsAll
        )
        XCTAssertTrue(plan.isEmpty)
    }

    func testNotOwnedIsNeverTrashed() {
        let plan = HubSyncDiff.plan(local: [:], manifest: [entry("02_Soitec/a.md", "aa")],
                                    owns: { $0.hasPrefix("01_IMT/") })
        XCTAssertTrue(plan.isEmpty)
    }

    func testFrozenContentIsNotResent() {
        let local: [String: HubLocalFileState] = ["01_IMT/a.md": .hashed(sha256: "aa")]
        XCTAssertTrue(HubSyncDiff.plan(local: local, manifest: [], owns: ownsAll, frozen: ["01_IMT/a.md": "aa"]).isEmpty)
        XCTAssertEqual(HubSyncDiff.plan(local: local, manifest: [], owns: ownsAll, frozen: ["01_IMT/a.md": "zz"]).puts,
                       ["01_IMT/a.md"])
    }

    func testUploadOrderNotesThenDocsThenAudio() {
        let local: [String: HubLocalFileState] = [
            "01_IMT/z.m4a": .hashed(sha256: "1"), "01_IMT/b.pdf": .hashed(sha256: "2"),
            "01_IMT/c.md": .hashed(sha256: "3"), "01_IMT/a.txt": .hashed(sha256: "4"),
        ]
        let plan = HubSyncDiff.plan(local: local, manifest: [], owns: ownsAll)
        XCTAssertEqual(plan.puts, ["01_IMT/a.txt", "01_IMT/c.md", "01_IMT/b.pdf", "01_IMT/z.m4a"])
    }

    func testTrashWaitsForAnUnsettledNewFile() {
        let manifest = [entry("01_IMT/old/n.md", "aa")]
        XCTAssertTrue(HubSyncDiff.shouldPostponeTrash(local: ["01_IMT/new/n.md": .deferred], manifest: manifest))
        XCTAssertFalse(HubSyncDiff.shouldPostponeTrash(local: ["01_IMT/old/n.md": .deferred], manifest: manifest))
        XCTAssertFalse(HubSyncDiff.shouldPostponeTrash(local: ["01_IMT/big.m4a": .deferred], manifest: manifest,
                                                        ignoring: ["01_IMT/big.m4a"]))
    }

    func testManifestEntryStillProcessingIsIgnored() throws {
        let json = Data(#"{"files":[{"path":"01_IMT/a.md","sha256":null,"deleted_at":null}]}"#.utf8)
        let manifest = try JSONDecoder().decode(HubManifest.self, from: json)
        let plan = HubSyncDiff.plan(local: [:], manifest: manifest.files, owns: ownsAll)
        XCTAssertTrue(plan.isEmpty)
    }

    func testMassTrashGuard() {
        XCTAssertTrue(HubSyncDiff.isSuspiciousMassTrash(trashCount: 600, activeOwnedCount: 1000))
        XCTAssertFalse(HubSyncDiff.isSuspiciousMassTrash(trashCount: 30, activeOwnedCount: 1000))
        XCTAssertFalse(HubSyncDiff.isSuspiciousMassTrash(trashCount: 5, activeOwnedCount: 6))
    }
}


final class HubSyncQueueTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 0)
    private let step = HubSyncQueue.minStartInterval

    func testPriorityOrderAndNoDuplicates() {
        var q = HubSyncQueue()
        q.enqueue(path: "01_IMT/a.m4a", sha256: "1")
        q.enqueue(path: "01_IMT/b.pdf", sha256: "2")
        q.enqueue(path: "01_IMT/c.md", sha256: "3")
        q.enqueue(path: "01_IMT/c.md", sha256: "3")
        XCTAssertEqual(q.jobs.map(\.path), ["01_IMT/c.md", "01_IMT/b.pdf", "01_IMT/a.m4a"])
    }

    func testConcurrencyLimitPacingAndOnePerPath() {
        var q = HubSyncQueue()
        for i in 0..<5 { q.enqueue(path: "01_IMT/\(i).md", sha256: "\(i)") }
        // Paced: a second start in the same instant is refused.
        let first = q.takeNext(now: t0)!
        XCTAssertNil(q.takeNext(now: t0))
        XCTAssertEqual(q.nextWake(now: t0), t0.addingTimeInterval(step))
        var taken = [first]
        var now = t0
        while taken.count < 5 {
            now = now.addingTimeInterval(step)
            guard let job = q.takeNext(now: now) else { break }
            taken.append(job)
        }
        XCTAssertEqual(taken.count, HubSyncQueue.maxConcurrent)
        // Same path re-enqueued with new content while in flight: not started twice.
        q.enqueue(path: taken[0].path, sha256: "new")
        q.record(.sent, for: taken[1], now: now)
        let next = q.takeNext(now: now.addingTimeInterval(step))
        XCTAssertEqual(next?.path, "01_IMT/3.md")
    }

    func testSentKeepsJobWhenContentChangedInFlight() {
        var q = HubSyncQueue()
        q.enqueue(path: "01_IMT/a.md", sha256: "1")
        let job = q.takeNext(now: t0)!
        q.enqueue(path: "01_IMT/a.md", sha256: "2")
        q.record(.sent, for: job, now: t0)
        XCTAssertEqual(q.jobs.map(\.sha256), ["2"])
    }

    func testRateLimitSuspendsTheWholeQueueForRetryAfterPlusJitter() {
        var q = HubSyncQueue()
        for i in 0..<30 { q.enqueue(path: "01_IMT/\(i).md", sha256: "\(i)") }
        let first = q.takeNext(now: t0)!
        q.record(.rateLimited(retryAfter: 20), for: first, now: t0, jitter: 0.4)
        XCTAssertNil(q.takeNext(now: t0.addingTimeInterval(20.3)))
        XCTAssertEqual(q.nextWake(now: t0), t0.addingTimeInterval(20.4))
        // Resumes one at a time, the limited file first (kept its place, no attempt counted).
        let resumed = q.takeNext(now: t0.addingTimeInterval(20.4))
        XCTAssertEqual(resumed?.path, first.path)
        XCTAssertEqual(resumed?.attempts, 0)
        XCTAssertNil(q.takeNext(now: t0.addingTimeInterval(21)))
        XCTAssertEqual(q.concurrencyLimit, 1)
        var now = t0.addingTimeInterval(21)
        q.record(.sent, for: resumed!, now: now)
        for _ in 1..<HubSyncQueue.rampUpAfter {
            now = now.addingTimeInterval(1)
            let job = q.takeNext(now: now)!
            q.record(.sent, for: job, now: now)
        }
        XCTAssertEqual(q.concurrencyLimit, 2)
    }

    func testBackoffWithoutRetryAfterIs2_4_8CappedAt60() {
        XCTAssertEqual((1...7).map { HubSyncQueue.backoff(attempts: $0) }, [2, 4, 8, 16, 32, 60, 60])
        var q = HubSyncQueue()
        q.enqueue(path: "01_IMT/a.md", sha256: "1")
        var job = q.takeNext(now: t0)!
        q.record(.rateLimited(retryAfter: nil), for: job, now: t0)
        XCTAssertEqual(q.pausedUntil, t0.addingTimeInterval(2))
        job = q.takeNext(now: t0.addingTimeInterval(2))!
        q.record(.rateLimited(retryAfter: nil), for: job, now: t0.addingTimeInterval(2))
        XCTAssertEqual(q.pausedUntil, t0.addingTimeInterval(6))
    }

    func testTransientFailuresStopAfterFiveAndWaitForNextCycle() {
        var q = HubSyncQueue()
        q.enqueue(path: "01_IMT/a.md", sha256: "1")
        var now = t0
        for attempt in 1...HubSyncQueue.maxAttempts {
            now = max(now, q.nextWake(now: now) ?? now)
            let job = q.takeNext(now: now)
            XCTAssertNotNil(job, "attempt \(attempt)")
            q.record(.transient(message: "Erreur 503"), for: job!, now: now)
        }
        XCTAssertEqual(q.pendingCount, 0)
        XCTAssertEqual(q.retryNextCycle["01_IMT/a.md"], "Erreur 503")
        // Not abandoned: the next reconciliation re-queues it.
        q.enqueue(path: "01_IMT/a.md", sha256: "1")
        XCTAssertEqual(q.pendingCount, 1)
        XCTAssertTrue(q.retryNextCycle.isEmpty)
    }

    func testNetworkReturnLiftsANetworkPauseButNotAHubOne() {
        var q = HubSyncQueue()
        q.enqueue(path: "01_IMT/a.md", sha256: "1")
        var job = q.takeNext(now: t0)!
        q.record(.transient(message: "offline"), for: job, now: t0)
        q.networkReturned(now: t0)
        job = q.takeNext(now: t0.addingTimeInterval(0.1))!
        q.record(.rateLimited(retryAfter: 30), for: job, now: t0.addingTimeInterval(0.1))
        q.networkReturned(now: t0.addingTimeInterval(0.2))
        XCTAssertNil(q.takeNext(now: t0.addingTimeInterval(1)))
    }

    func testRefusalFreezesUntilContentChanges() {
        var q = HubSyncQueue()
        q.enqueue(path: "01_IMT/a.md", sha256: "1")
        let job = q.takeNext(now: t0)!
        q.record(.refused(message: "Type refusé"), for: job, now: t0)
        XCTAssertEqual(q.pendingCount, 0)
        q.enqueue(path: "01_IMT/a.md", sha256: "1")
        XCTAssertEqual(q.pendingCount, 0)
        q.enqueue(path: "01_IMT/a.md", sha256: "2")
        XCTAssertEqual(q.pendingCount, 1)
        XCTAssertTrue(q.frozen.isEmpty)
    }

    func testOutcomeMapping() {
        XCTAssertEqual(HubUploadOutcome.from(.http(status: 429, message: "x", retryAfter: 3)), .rateLimited(retryAfter: 3))
        XCTAssertEqual(HubUploadOutcome.from(.http(status: 503, message: "x", retryAfter: nil)), .transient(message: "x"))
        XCTAssertEqual(HubUploadOutcome.from(.network("down")), .transient(message: "down"))
        XCTAssertEqual(HubUploadOutcome.from(.http(status: 415, message: "x", retryAfter: nil)), .refused(message: "x"))
    }

    func testPersistenceRoundTripDropsInFlightAndPauses() throws {
        var q = HubSyncQueue()
        q.enqueue(path: "01_IMT/a.md", sha256: "1")
        q.enqueue(path: "01_IMT/b.md", sha256: "2")
        let a = q.takeNext(now: t0)!
        q.record(.rateLimited(retryAfter: 30), for: a, now: t0)
        let decoded = try JSONDecoder().decode(HubSyncQueue.self, from: JSONEncoder().encode(q))
        XCTAssertEqual(decoded.jobs.map(\.path), ["01_IMT/a.md", "01_IMT/b.md"])
        XCTAssertTrue(decoded.inFlight.isEmpty)
        XCTAssertNil(decoded.pausedUntil)
    }

    func testRetryAfterParsingAndErrorClassification() {
        XCTAssertEqual(VaultHubClient.parseRetryAfter("12"), 12)
        XCTAssertNil(VaultHubClient.parseRetryAfter("bientôt"))
        let body = Data(#"{"detail":"x","message":"Erreur 422 : chemin hors périmètre."}"#.utf8)
        let error = VaultHubClient.httpError(status: 422, data: body, headers: nil)
        XCTAssertEqual(error.displayMessage, "Erreur 422 : chemin hors périmètre.")
        XCTAssertFalse(error.isTransient)
        XCTAssertTrue(VaultHubClient.httpError(status: 503, data: Data(), headers: nil).isTransient)
        XCTAssertTrue(VaultHubClient.httpError(status: 401, data: Data(), headers: nil).isAuthFailure)
        XCTAssertTrue(VaultHubClient.httpError(status: 403, data: Data(), headers: nil).isSetupFailure)
        XCTAssertFalse(VaultHubClient.httpError(status: 413, data: Data(), headers: nil).isSetupFailure)
    }
}
