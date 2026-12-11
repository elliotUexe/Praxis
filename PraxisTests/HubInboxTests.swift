import XCTest
import SwiftData

@MainActor
final class HubInboxTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var state = HubInboxState()
    private var editing: Set<UUID> = []
    private let now = Date(timeIntervalSince1970: 1_796_000_000)
    private let paris = TimeZone(identifier: "Europe/Paris")!
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = paris
        return c
    }
    private var automatique: Course!

    override func setUp() async throws {
        let schema = Schema([Course.self, PraxisTask.self, RevisionBlock.self, TaskComment.self,
                             Subtask.self, FocusSession.self, TaskAttachment.self])
        container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        context = container.mainContext
        automatique = Course(id: "2A/INP/Automatique", displayName: "Automatique", relativePath: "2A/INP/Automatique")
        context.insert(automatique)
        state = HubInboxState()
        editing = []
    }

    // MARK: - Helpers

    @discardableResult
    private func pull(items: [HubInboxItem] = [], ops: [HubInboxOp] = [], at date: Date? = nil) -> HubInboxApplier.Report {
        let courses = (try? context.fetch(FetchDescriptor<Course>())) ?? []
        let editing = self.editing
        var applier = HubInboxApplier(
            context: context, state: state, now: date ?? now, calendar: calendar,
            resolveCourse: { dir in courses.first { "01_IMT/\($0.resolvedRelativePath)" == dir } },
            isBeingEdited: { editing.contains($0) }
        )
        let report = applier.apply(items: items, ops: ops)
        state = applier.state
        try? context.save()
        return report
    }

    private func allTasks() -> [PraxisTask] { (try? context.fetch(FetchDescriptor<PraxisTask>())) ?? [] }

    private func day(_ raw: String) -> Date {
        let p = raw.split(separator: "-").map { Int($0)! }
        return calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))!
    }

    private func item(_ id: String = "item-1", rev: Int = 1, op: String = "upsert",
                      title: String = "Rendre le compte rendu du TP 3", due: String? = "2026-12-12") -> HubInboxItem {
        HubInboxItem(
            id: id, rev: rev, op: op, title: title, type: "rendu", due: due, dueAt: nil,
            dueText: "pour vendredi prochain", dueSource: "said", estimateMin: nil, notes: "Format PDF",
            subtaskHints: ["Ex. 3 p. 52"],
            course: HubInboxCourse(label: "cours/2A/INP/Automatique", name: "Automatique", vaultDir: "01_IMT/2A/INP/Automatique"),
            source: .init(documentId: "doc", title: "Automatique — TP 3", capturedAt: nil, event: nil,
                          evidenceSeconds: 3125.4, quote: "le compte rendu est à rendre vendredi prochain",
                          url: "http://fsociety:8130/#lecteur?id=doc&t=3125"),
            taskId: nil
        )
    }

    private func op(_ id: String, _ kind: String, task: PraxisTask? = nil, base: Date? = nil, title: String = "Préparer l'oral") -> HubInboxOp {
        HubInboxOp(
            id: id, op: kind, title: title, type: "revisionDS", due: "2026-12-15", dueAt: "2026-12-15T07:30:00+00:00",
            notes: "Slides",
            course: HubInboxCourse(label: nil, name: "Automatique", vaultDir: "01_IMT/2A/INP/Automatique"),
            status: "todo", taskId: task?.id.uuidString,
            baseUpdatedAt: base.map { ISO8601DateFormatter().string(from: $0) }
        )
    }

    private func localTask(_ title: String, updatedAt: Date? = nil) -> PraxisTask {
        let task = PraxisTask(title: title, type: .rendu, course: automatique)
        context.insert(task)
        task.updatedAt = updatedAt ?? now.addingTimeInterval(-3600)
        try? context.save()
        return task
    }

    private func snapshot() -> [String: Any] {
        HubSnapshotExporter.snapshot(
            tasks: allTasks(), focusSessions: [],
            context: .init(coursesFolder: "01_IMT", appVersion: "0.4.11", generatedAt: now,
                           hubOps: state.opResults, duplicates: state.duplicates, timeZone: paris)
        )
    }

    private func snapshotTask(_ id: UUID) -> [String: Any]? {
        (snapshot()["tasks"] as? [[String: Any]])?.first { $0["id"] as? String == id.uuidString }
    }

    // MARK: - Decoding

    func testDecodesAFullResponseIgnoringUnknownFieldsAndBadElements() throws {
        let json = """
        {"server_time": "2026-12-07T11:40:00+01:00", "claim_hours": 24, "new_field": {"x": 1},
         "items": [
           {"id": "6f1c", "rev": 1, "op": "upsert", "title": "Rendre le CR", "type": "rendu",
            "due": "2026-12-12", "due_at": null, "due_text": "vendredi", "due_source": "said",
            "estimate_min": null, "notes": null, "subtask_hints": ["Ex. 3"], "course": null,
            "source": {"document_id": "a2b9", "title": "TP 3", "captured_at": "2026-12-05T10:00:00+01:00",
                       "event": {"title": "Automatique TP", "starts_at": "2026-12-05T08:00:00+01:00"},
                       "evidence_s": 3125.4, "quote": "à rendre", "url": "http://x/#t=3", "speaker": "A"},
            "proposed_at": "2026-12-06T10:00:00+01:00", "confidence": 0.9},
           {"id": "6f1d", "rev": 3, "op": "cancel", "title": "Ancienne", "task_id": null},
           {"rev": "pas un nombre"}
         ],
         "ops": [
           {"id": "c41e", "op": "create", "title": "Préparer l'oral", "type": "revisionDS", "due": null,
            "due_at": null, "notes": null, "course": null, "status": "todo", "requested_at": "…"},
           {"id": "9a0b", "op": "complete", "task_id": "T1", "title": "CR", "base_updated_at": "2026-12-06T10:00:00+00:00"},
           {"id": "77d2", "op": "delete", "task_id": "T2", "title": "Lire", "base_updated_at": null},
           42
         ]}
        """
        let response = try JSONDecoder().decode(HubInboxResponse.self, from: Data(json.utf8))
        XCTAssertEqual(response.claimHours, 24)
        XCTAssertEqual(response.items.map(\.op), ["upsert", "cancel"])
        XCTAssertEqual(response.items[0].source?.event?.title, "Automatique TP")
        XCTAssertEqual(response.items[0].subtaskHints, ["Ex. 3"])
        XCTAssertNil(response.items[0].course)
        XCTAssertEqual(response.ops.map(\.op), ["create", "complete", "delete"])
        XCTAssertEqual(response.ops[1].baseUpdatedAt, "2026-12-06T10:00:00+00:00")
        XCTAssertNil(response.ops[2].baseUpdatedAt)
        XCTAssertEqual(response.skipped, 2)

        let empty = try JSONDecoder().decode(HubInboxResponse.self, from: Data(#"{"items": [], "ops": []}"#.utf8))
        XCTAssertTrue(empty.isEmpty)
        let bare = try JSONDecoder().decode(HubInboxResponse.self, from: Data("{}".utf8))
        XCTAssertTrue(bare.isEmpty)
    }

    // MARK: - Proposals

    func testSameItemThreeTimesGivesOneReviewTask() throws {
        for _ in 0..<3 { pull(items: [item()]) }
        let tasks = allTasks()
        XCTAssertEqual(tasks.count, 1)
        let task = try XCTUnwrap(tasks.first)
        XCTAssertTrue(task.needsReview)
        XCTAssertEqual(task.origin, "hub")
        XCTAssertEqual(task.hubActionId, "item-1")
        XCTAssertEqual(task.course?.id, automatique.id)
        XCTAssertEqual(task.dueDate, day("2026-12-12"))
        XCTAssertEqual(task.hubSubtaskHints, ["Ex. 3 p. 52"])
        XCTAssertEqual(task.hubSource?.quote, "le compte rendu est à rendre vendredi prochain")
        XCTAssertTrue(task.subtasks.isEmpty, "hints are suggestions, never written alone")
        XCTAssertEqual(snapshotTask(task.id)?["origin"] as? String, "hub")
        XCTAssertEqual(snapshotTask(task.id)?["status"] as? String, "review")
    }

    func testHigherRevisionUpdatesOnlyWhileInReview() throws {
        pull(items: [item()])
        pull(items: [item(rev: 2, title: "Rendre le CR du TP 3 en PDF")])
        let task = try XCTUnwrap(allTasks().first)
        XCTAssertEqual(task.title, "Rendre le CR du TP 3 en PDF")
        XCTAssertEqual(task.hubRevision, 2)

        pull(items: [item(rev: 2, title: "Même révision")])
        XCTAssertEqual(task.title, "Rendre le CR du TP 3 en PDF")

        task.accept()
        pull(items: [item(rev: 5, title: "Après acceptation")])
        XCTAssertEqual(task.title, "Rendre le CR du TP 3 en PDF")
        XCTAssertEqual(task.hubRevision, 2)
    }

    func testDuplicateOfALocalTaskIsNotCreatedAndIsReported() throws {
        let local = PraxisTask(title: "Rendre le compte rendu TP 3", type: .rendu, course: automatique)
        context.insert(local)
        local.dueDate = day("2026-12-13")
        try context.save()

        pull(items: [item(due: "2026-12-12")])
        XCTAssertEqual(allTasks().count, 1)
        let rejected = try XCTUnwrap((snapshot()["rejected_hub_actions"] as? [[String: Any]])?.first)
        XCTAssertEqual(rejected["hub_action_id"] as? String, "item-1")
        XCTAssertEqual(rejected["reason"] as? String, "doublon")
        XCTAssertEqual(rejected["duplicate_of"] as? String, local.id.uuidString)

        // Served again: still nothing created, still one entry.
        pull(items: [item(due: "2026-12-12")])
        XCTAssertEqual(allTasks().count, 1)
        XCTAssertEqual(state.duplicates.count, 1)
    }

    func testDuplicateRuleNeedsCloseDatesAndSimilarTitles() {
        XCTAssertTrue(HubDuplicateRule.titlesMatch("Rendre le compte rendu TP 3", "Rendre le compte rendu du TP 3"))
        XCTAssertTrue(HubDuplicateRule.titlesMatch("Réviser l'Électronique !", "reviser l electronique"))
        XCTAssertFalse(HubDuplicateRule.titlesMatch("Rendre le TP 3", "Lire le poly de mécanique"))
        XCTAssertTrue(HubDuplicateRule.datesMatch(day("2026-12-12"), day("2026-12-15"), calendar: calendar))
        XCTAssertFalse(HubDuplicateRule.datesMatch(day("2026-12-12"), day("2026-12-16"), calendar: calendar))
        XCTAssertTrue(HubDuplicateRule.datesMatch(nil, day("2026-12-16"), calendar: calendar))

        // Same title but another course, or a far date: not a duplicate.
        let other = PraxisTask(title: "Rendre le compte rendu du TP 3", type: .rendu)
        context.insert(other)
        pull(items: [item()])
        XCTAssertEqual(allTasks().count, 2)
    }

    func testCancelRemovesAReviewTaskAndFlagsAnAcceptedOne() throws {
        pull(items: [item("a")])
        pull(items: [item("a", rev: 2, op: "cancel")])
        XCTAssertTrue(allTasks().isEmpty)
        XCTAssertTrue((snapshot()["rejected_hub_actions"] as? [[String: Any]])?.isEmpty ?? false, "not a rejection")
        pull(items: [item("a")])
        XCTAssertTrue(allTasks().isEmpty, "a withdrawn proposal never comes back")

        pull(items: [item("b", title: "Autre chose")])
        let accepted = try XCTUnwrap(allTasks().first)
        accepted.accept()
        pull(items: [item("b", rev: 2, op: "cancel")])
        XCTAssertNotNil(accepted.hubCancelledAt)
        XCTAssertEqual(allTasks().count, 1)

        accepted.hubCancelKept = true
        let extra = snapshotTask(accepted.id)?["extra"] as? [String: Any]
        XCTAssertEqual(extra?["hub_cancel_kept"] as? Bool, true)

        pull(items: [item("unknown", op: "cancel")])
        XCTAssertEqual(allTasks().count, 1)
    }

    // MARK: - Pierre's operations

    func testCreateGoesStraightToTodoAndIsNotDuplicated() throws {
        pull(ops: [op("c1", "create")])
        let task = try XCTUnwrap(allTasks().first)
        XCTAssertFalse(task.needsReview)
        XCTAssertEqual(task.hubOpId, "c1")
        XCTAssertEqual(task.course?.id, automatique.id)
        XCTAssertNotNil(task.dueAt)
        let json = try XCTUnwrap(snapshotTask(task.id))
        XCTAssertEqual(json["status"] as? String, "todo")
        XCTAssertEqual(json["hub_op_id"] as? String, "c1")
        XCTAssertEqual(json["origin"] as? String, "manual")
        XCTAssertEqual(json["due_at"] as? String, "2026-12-15T08:30:00+01:00")
        let result = try XCTUnwrap((snapshot()["hub_ops"] as? [[String: Any]])?.first)
        XCTAssertEqual(result["status"] as? String, "applied")
        XCTAssertEqual(result["task_id"] as? String, task.id.uuidString)

        pull(ops: [op("c1", "create")])
        state = HubInboxState()  // even with the local record lost, hubOpId is enough
        pull(ops: [op("c1", "create")])
        XCTAssertEqual(allTasks().count, 1)

        // Re-served after the task was finished or trashed: still nothing.
        task.moveToTrash(at: now)
        state = HubInboxState()
        pull(ops: [op("c1", "create")])
        XCTAssertEqual(allTasks().count, 1)
    }

    /// Pierre's rule: no accepted task without its own date.
    func testUndatedCreateWaitsInReview() throws {
        var undated = op("c2", "create", title: "Sans date")
        undated.due = nil
        undated.dueAt = nil
        pull(ops: [undated])
        let task = try XCTUnwrap(allTasks().first { $0.hubOpId == "c2" })
        XCTAssertTrue(task.needsReview)
        XCTAssertNil(task.acceptedAt)
        XCTAssertEqual(snapshotTask(task.id)?["status"] as? String, "review")
        XCTAssertEqual(state.result(for: "c2")?.status, "applied")
    }

    func testOnlyADatedTaskCanBeAccepted() {
        let task = PraxisTask(title: "Capture rapide", type: .rendu)
        XCTAssertFalse(task.needsReview, "typed by hand")
        task.reviewIfUndated()
        XCTAssertTrue(task.needsReview)
        XCTAssertFalse(task.canBeAccepted)

        // A dated milestone is not enough: the task needs its own date.
        let milestone = Subtask(title: "Brouillon", estimatedMinutes: 30, order: 0, dueDate: day("2026-12-20"), parentTask: task)
        context.insert(task)
        context.insert(milestone)
        XCTAssertNotNil(task.effectiveDueDate)
        XCTAssertFalse(task.canBeAccepted)

        task.dueDate = day("2026-12-22")
        XCTAssertTrue(task.canBeAccepted)
        let dated = PraxisTask(title: "Datée", type: .rendu)
        dated.dueDate = day("2026-12-22")
        dated.reviewIfUndated()
        XCTAssertFalse(dated.needsReview)
    }

    func testComplete() throws {
        let task = localTask("Rendre CR TP3")
        pull(ops: [op("k1", "complete", task: task, base: task.updatedAt)])
        XCTAssertTrue(task.isDone)
        XCTAssertNotNil(task.completedAt)
        XCTAssertEqual(state.result(for: "k1")?.status, "applied")

        // Already done (another op, Praxis did it first): applied.
        pull(ops: [op("k2", "complete", task: task, base: now.addingTimeInterval(-7200))])
        XCTAssertEqual(state.result(for: "k2")?.status, "applied")

        // A review task can be completed from the hub.
        pull(items: [item()])
        let review = try XCTUnwrap(allTasks().first { $0.hubActionId != nil })
        pull(ops: [op("k3", "complete", task: review, base: review.updatedAt)])
        XCTAssertTrue(review.isDone)
    }

    func testCompleteRefusedWhenPraxisChangedTheTaskOrLostIt() throws {
        let base = now.addingTimeInterval(-3600)
        let task = localTask("Rendre CR TP3", updatedAt: base.addingTimeInterval(120))
        pull(ops: [op("k1", "complete", task: task, base: base)])
        XCTAssertFalse(task.isDone)
        let result = try XCTUnwrap(state.result(for: "k1"))
        XCTAssertEqual(result.status, "conflict")
        XCTAssertEqual(result.reason, HubInboxApplier.conflictModified)
        let reported = try XCTUnwrap((snapshot()["hub_ops"] as? [[String: Any]])?.first)
        XCTAssertEqual(reported["reason"] as? String, "tâche modifiée dans Praxis entre-temps")

        // Within the 1 s tolerance: applied.
        let close = localTask("Lire le poly", updatedAt: base.addingTimeInterval(0.5))
        pull(ops: [op("k2", "complete", task: close, base: base)])
        XCTAssertTrue(close.isDone)

        var ghost = op("k3", "complete")
        ghost.taskId = UUID().uuidString
        pull(ops: [ghost])
        XCTAssertEqual(state.result(for: "k3")?.status, "conflict")
        XCTAssertEqual(state.result(for: "k3")?.reason, HubInboxApplier.conflictDeleted)
    }

    func testDeleteGoesToTheTrashAndOutOfTheSnapshot() throws {
        let task = localTask("Lire le poly")
        let report = pull(ops: [op("d1", "delete", task: task, base: task.updatedAt)])
        XCTAssertNotNil(task.deletedAt)
        XCTAssertEqual(report.trashed, [task.id])
        XCTAssertNil(snapshotTask(task.id), "absent means deleted for the hub")
        XCTAssertEqual(allTasks().count, 1, "recoverable, not destroyed")

        task.restoreFromTrash(at: now.addingTimeInterval(60))
        XCTAssertEqual(snapshotTask(task.id)?["updated_at"] as? String, "2026-11-30T01:54:20+01:00")

        // Served again later: the op was recorded, nothing happens.
        pull(ops: [op("d1", "delete", task: task, base: task.updatedAt)])
        XCTAssertNil(task.deletedAt)
    }

    func testDeleteConflictAndMissingTask() throws {
        let base = now.addingTimeInterval(-3600)
        let task = localTask("Lire le poly", updatedAt: base.addingTimeInterval(30))
        pull(ops: [op("d1", "delete", task: task, base: base)])
        XCTAssertNil(task.deletedAt)
        XCTAssertEqual(state.result(for: "d1")?.status, "conflict")

        var ghost = op("d2", "delete")
        ghost.taskId = UUID().uuidString
        pull(ops: [ghost])
        XCTAssertEqual(state.result(for: "d2")?.status, "applied")
    }

    func testDeletedHubProposalIsNotARejection() throws {
        pull(items: [item()])
        let task = try XCTUnwrap(allTasks().first)
        task.accept()
        pull(ops: [op("d1", "delete", task: task, base: task.updatedAt)])
        XCTAssertNotNil(task.deletedAt)
        XCTAssertTrue((snapshot()["rejected_hub_actions"] as? [[String: Any]])?.isEmpty ?? false)
    }

    func testCompleteThenDeleteInOnePullShareTheirBase() throws {
        let task = localTask("Lire le poly")
        let base = task.updatedAt
        pull(ops: [op("k1", "complete", task: task, base: base), op("d1", "delete", task: task, base: base)])
        XCTAssertTrue(task.isDone)
        XCTAssertNotNil(task.deletedAt)
        XCTAssertEqual(state.result(for: "d1")?.status, "applied")
    }

    func testOperationsOnATaskBeingEditedWait() throws {
        let task = localTask("Lire le poly")
        editing = [task.id]
        let report = pull(ops: [op("k1", "complete", task: task, base: task.updatedAt)])
        XCTAssertFalse(task.isDone)
        XCTAssertNil(state.result(for: "k1"), "not answered: applied once the sheet closes")
        XCTAssertEqual(report.deferredOps.map(\.id), ["k1"])

        editing = []
        pull(ops: report.deferredOps)
        XCTAssertTrue(task.isDone)
    }

    func testAcknowledgementLeavesAfterAnythingServed() throws {
        let empty = try JSONDecoder().decode(HubInboxResponse.self, from: Data("{}".utf8))
        XCTAssertFalse(HubInboxApplier.needsAcknowledgement(response: empty, report: .init()))
        let served = try JSONDecoder().decode(
            HubInboxResponse.self,
            from: Data(#"{"items": [], "ops": [{"id": "x", "op": "delete", "task_id": null}]}"#.utf8))
        XCTAssertTrue(HubInboxApplier.needsAcknowledgement(response: served, report: .init()))
        XCTAssertTrue(HubInboxApplier.needsAcknowledgement(response: empty, report: .init(changed: 1)))
    }

    /// Every list of tasks in the app leaves the Corbeille out. A new `@Query` or fetch of
    /// tasks without `deletedAt` fails here, unless it is one of the few that must see it.
    func testEveryTaskQueryExcludesTheTrash() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Praxis")
        // Reads that need trashed tasks on purpose.
        let allowed = [
            "PendingImportScanner.swift",   // de-duplicates imports, trashed ones included
            "TaskStoreCoordinator.swift",   // launch migrations and the purge itself
            "TaskSnapshotCoordinator.swift", // the exporter leaves them out
            "HubInbox.swift",               // idempotence needs to see them
            "HubInboxCoordinator.swift",    // undo of the toast
            "TasksSectionView.swift:open",  // praxis://task/<id> opens whatever it names
        ]
        var offenders: [String] = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertGreaterThan(files.count, 20)
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                let window = lines[index..<min(lines.count, index + 3)].joined(separator: " ")
                let readsTasks = (line.contains("@Query") && window.contains("PraxisTask"))
                    || line.contains("FetchDescriptor<PraxisTask>")
                guard readsTasks, !window.contains("deletedAt") else { continue }
                let name = file.lastPathComponent
                if allowed.contains(name) { continue }
                if name == "TasksSectionView.swift", window.contains("$0.id == id") { continue }
                offenders.append("\(name):\(index + 1)")
            }
        }
        XCTAssertEqual(offenders, [], "task queries that would show the Corbeille")
    }

    func testStateIsBounded() {
        var s = HubInboxState()
        for i in 0..<600 { s.record(.init(id: "op\(i)", status: "applied", reason: nil, taskId: nil, at: now)) }
        s.record(.init(id: "old", status: "applied", reason: nil, taskId: nil, at: now.addingTimeInterval(-8 * 86_400)))
        s.duplicates = [.init(hubActionId: "d", at: now.addingTimeInterval(-91 * 86_400), duplicateOf: "x")]
        s.prune(now: now)
        XCTAssertEqual(s.opResults.count, 500)
        XCTAssertNil(s.result(for: "old"))
        XCTAssertTrue(s.duplicates.isEmpty)
    }
}
