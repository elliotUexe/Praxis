import XCTest
import SwiftData

@MainActor
final class TaskSnapshotTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private let paris = TimeZone(identifier: "Europe/Paris")!
    private let t0 = Date(timeIntervalSince1970: 1_796_000_000) // 2026-11-30T00:53:20Z

    override func setUp() async throws {
        let schema = Schema([Course.self, PraxisTask.self, RevisionBlock.self, TaskComment.self,
                             Subtask.self, FocusSession.self, TaskAttachment.self])
        container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        context = container.mainContext
    }

    private func exportContext(generatedAt: Date? = nil) -> HubSnapshotExporter.Context {
        HubSnapshotExporter.Context(
            coursesFolder: "01_IMT", appVersion: "0.4.10", generatedAt: generatedAt ?? t0,
            timeZone: paris, fileSize: { $0.hasSuffix(".pdf") ? 123_456 : nil }
        )
    }

    /// A task with every field filled, every relationship populated.
    @discardableResult
    private func makeFullTask() -> (PraxisTask, [FocusSession]) {
        let course = Course(id: "2A/INP/Automatique", displayName: "Automatique", pole: "INP", year: "2A",
                            stableID: "COURSE-STABLE", relativePath: "2A/INP/Automatique")
        context.insert(course)
        let task = PraxisTask(title: "TITLE-MARK", type: .rendu, course: course, detail: "NOTES-MARK", origin: "mcp")
        context.insert(task)
        task.sourceTranscriptPath = "/TRANSCRIPT-MARK.txt"
        task.createdAt = t0
        task.updatedAt = t0.addingTimeInterval(60)
        task.completedAt = t0.addingTimeInterval(120)
        task.dueDate = t0.addingTimeInterval(86_400 * 3)
        task.estimatedDurationMinutes = 777
        task.priority = .high
        task.blockedReason = "BLOCKED-MARK"
        task.waitingOn = "WAITING-MARK"
        task.horizonDate = t0.addingTimeInterval(86_400 * 30)
        task.acceptedAt = t0.addingTimeInterval(30)
        task.hubActionId = "HUB-ACTION-MARK"
        task.hubRevision = 4242
        task.isDone = true
        task.reject(reason: "REASON-MARK", duplicateOf: "DUP-MARK", at: t0.addingTimeInterval(180))
        task.updatedAt = t0.addingTimeInterval(200)

        let s2 = Subtask(title: "SUB2-MARK", estimatedMinutes: 45, order: 2, origin: "llm_local", parentTask: task)
        let s1 = Subtask(title: "SUB1-MARK", estimatedMinutes: 30, order: 1, dueDate: t0.addingTimeInterval(86_400), parentTask: task)
        s1.isDone = true
        s2.priority = .low
        [s1, s2].forEach(context.insert)

        let comment = TaskComment(text: "COMMENT-MARK", source: "mcp", task: task)
        comment.createdAt = t0
        let attachment = TaskAttachment(relativePath: "2A/INP/Automatique/03 - TD-TP/sujet.pdf", displayName: "ATTACH-MARK", task: task)
        attachment.addedAt = t0
        let block = RevisionBlock(start: t0, end: t0.addingTimeInterval(3600), task: task)
        block.googleCalendarEventId = "EVENT-MARK"
        context.insert(comment)
        context.insert(attachment)
        context.insert(block)

        let done = FocusSession(plannedDurationMinutes: 25, linkedTask: task, linkedSubtask: s1)
        done.startedAt = t0
        done.completedAt = t0.addingTimeInterval(25 * 60)
        done.wasCompleted = true
        let stopped = FocusSession(plannedDurationMinutes: 25, linkedTask: task)
        stopped.startedAt = t0.addingTimeInterval(3600)
        stopped.completedAt = t0.addingTimeInterval(3600 + 10 * 60)
        [done, stopped].forEach(context.insert)
        try? context.save()
        return (task, [done, stopped])
    }

    func testFullTaskEncoding() throws {
        let (task, sessions) = makeFullTask()
        let snapshot = HubSnapshotExporter.snapshot(tasks: [task], focusSessions: sessions, context: exportContext())
        XCTAssertEqual(snapshot["schema"] as? Int, 1)
        XCTAssertEqual(snapshot["app_version"] as? String, "0.4.10")
        XCTAssertEqual(snapshot["generated_at"] as? String, "2026-11-30T01:53:20+01:00")
        let json = try XCTUnwrap((snapshot["tasks"] as? [[String: Any]])?.first)

        XCTAssertEqual(json["id"] as? String, task.id.uuidString)
        XCTAssertEqual(json["status"] as? String, "rejected")
        XCTAssertEqual(json["origin"] as? String, "hub")
        XCTAssertEqual(json["type"] as? String, "rendu")
        XCTAssertEqual((json["course"] as? [String: Any])?["vault_dir"] as? String, "01_IMT/2A/INP/Automatique")
        XCTAssertEqual(json["due"] as? String, "2026-12-03")
        XCTAssertTrue(json["due_at"] is NSNull)
        XCTAssertEqual(json["hub_revision"] as? Int, 4242)
        XCTAssertEqual(json["accepted_at"] as? String, "2026-11-30T01:53:50+01:00")

        let subtasks = try XCTUnwrap(json["subtasks"] as? [[String: Any]])
        XCTAssertEqual(subtasks.map { $0["title"] as? String }, ["SUB1-MARK", "SUB2-MARK"])
        XCTAssertEqual(subtasks[0]["duration_min"] as? Int, 30)
        XCTAssertEqual(subtasks[0]["done"] as? Bool, true)
        XCTAssertTrue(subtasks[0]["scheduled"] is NSNull)

        let sessionsJSON = try XCTUnwrap(json["work_sessions"] as? [[String: Any]])
        XCTAssertEqual(sessionsJSON.first?["calendar_event_id"] as? String, "EVENT-MARK")

        let focus = try XCTUnwrap(json["focus"] as? [String: Any])
        XCTAssertEqual(focus["sessions"] as? Int, 2)
        XCTAssertEqual(focus["minutes"] as? Int, 35) // 25 finished + 10 stopped early
        XCTAssertEqual(focus["last_at"] as? String, "2026-11-30T03:03:20+01:00")

        let extra = try XCTUnwrap(json["extra"] as? [String: Any])
        let attachment = try XCTUnwrap((extra["attachments"] as? [[String: Any]])?.first)
        XCTAssertEqual(attachment["path"] as? String, "01_IMT/2A/INP/Automatique/03 - TD-TP/sujet.pdf")
        XCTAssertEqual(attachment["type"] as? String, "application/pdf")
        XCTAssertEqual(attachment["size"] as? Int, 123_456)
        XCTAssertEqual(Set(attachment.keys), ["id", "name", "type", "size", "path", "added_at"], "metadata only")

        let rejected = try XCTUnwrap((snapshot["rejected_hub_actions"] as? [[String: Any]])?.first)
        XCTAssertEqual(rejected["hub_action_id"] as? String, "HUB-ACTION-MARK")
        XCTAssertEqual(rejected["reason"] as? String, "REASON-MARK")
        XCTAssertEqual(rejected["duplicate_of"] as? String, "DUP-MARK")
        XCTAssertEqual(rejected["at"] as? String, "2026-11-30T01:56:20+01:00")
    }

    /// Every value put in the model comes out somewhere in the JSON.
    func testNoValueLostBetweenModelAndJSON() throws {
        let (task, sessions) = makeFullTask()
        let data = try HubSnapshotExporter.encode(
            HubSnapshotExporter.snapshot(tasks: [task], focusSessions: sessions, context: exportContext()))
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        for marker in ["TITLE-MARK", "NOTES-MARK", "/TRANSCRIPT-MARK.txt", "BLOCKED-MARK", "WAITING-MARK",
                       "HUB-ACTION-MARK", "REASON-MARK", "DUP-MARK", "SUB1-MARK", "SUB2-MARK", "COMMENT-MARK",
                       "ATTACH-MARK", "EVENT-MARK", "COURSE-STABLE", "\"origin_raw\":\"mcp\"", "\"origin_raw\":\"llm_local\"",
                       "777", "4242", "\"priority\":\"high\"", "\"priority\":\"low\"", "2026-12-30", "2026-12-01",
                       "\"planned_min\":25", task.subtasks.first { $0.order == 1 }!.id.uuidString] {
            XCTAssertTrue(text.contains(marker), "missing \(marker)")
        }
    }

    /// The SwiftData schema against the exporter's coverage list: a stored field added to a
    /// model without being exported fails here.
    func testNoModelFieldForgotten() {
        let schema = Schema([Course.self, PraxisTask.self, RevisionBlock.self, TaskComment.self,
                             Subtask.self, FocusSession.self, TaskAttachment.self])
        for entity in schema.entities {
            let stored = Set(entity.attributes.map(\.name)).union(entity.relationships.map(\.name))
            let covered = HubSnapshotExporter.coveredFields[entity.name] ?? []
            XCTAssertEqual(stored.subtracting(covered), [], "\(entity.name): fields not in the snapshot")
        }
    }

    func testFingerprintIsStableForTheSameState() throws {
        let (task, sessions) = makeFullTask()
        let a = HubSnapshotExporter.snapshot(tasks: [task], focusSessions: sessions, context: exportContext())
        let b = HubSnapshotExporter.snapshot(tasks: [task], focusSessions: sessions.reversed(),
                                             context: exportContext(generatedAt: t0.addingTimeInterval(999)))
        XCTAssertEqual(try HubSnapshotExporter.fingerprint(of: a), try HubSnapshotExporter.fingerprint(of: b))
        XCTAssertEqual(try HubSnapshotExporter.encode(a), try HubSnapshotExporter.encode(
            HubSnapshotExporter.snapshot(tasks: [task], focusSessions: sessions, context: exportContext())))
        task.title = "changed"
        let c = HubSnapshotExporter.snapshot(tasks: [task], focusSessions: sessions, context: exportContext())
        XCTAssertNotEqual(try HubSnapshotExporter.fingerprint(of: a), try HubSnapshotExporter.fingerprint(of: c))
    }

    func testTaskOrderDoesNotChangeTheBytes() throws {
        let one = PraxisTask(title: "a", type: .rendu)
        let two = PraxisTask(title: "b", type: .revisionDS)
        [one, two].forEach { $0.createdAt = t0; $0.updatedAt = t0; context.insert($0) }
        let a = try HubSnapshotExporter.encode(HubSnapshotExporter.snapshot(tasks: [one, two], focusSessions: [], context: exportContext()))
        let b = try HubSnapshotExporter.encode(HubSnapshotExporter.snapshot(tasks: [two, one], focusSessions: [], context: exportContext()))
        XCTAssertEqual(a, b)
    }

    func testStatusAndOriginCorrespondence() {
        XCTAssertEqual(HubSnapshotExporter.status(isRejected: true, isDone: true, needsReview: true), "rejected")
        XCTAssertEqual(HubSnapshotExporter.status(isRejected: false, isDone: true, needsReview: true), "done")
        XCTAssertEqual(HubSnapshotExporter.status(isRejected: false, isDone: false, needsReview: true), "review")
        XCTAssertEqual(HubSnapshotExporter.status(isRejected: false, isDone: false, needsReview: false), "todo")
        XCTAssertEqual(HubSnapshotExporter.origin(raw: "manuel", sourceTranscriptPath: nil, hubActionId: nil), "manual")
        XCTAssertEqual(HubSnapshotExporter.origin(raw: "manuel", sourceTranscriptPath: "/x.txt", hubActionId: nil), "recording")
        XCTAssertEqual(HubSnapshotExporter.origin(raw: "llm_local", sourceTranscriptPath: nil, hubActionId: nil), "recording")
        XCTAssertEqual(HubSnapshotExporter.origin(raw: "mcp", sourceTranscriptPath: nil, hubActionId: nil), "mcp")
        XCTAssertEqual(HubSnapshotExporter.origin(raw: "skill_externe:mail", sourceTranscriptPath: nil, hubActionId: nil), "import")
        XCTAssertEqual(HubSnapshotExporter.origin(raw: "mcp", sourceTranscriptPath: nil, hubActionId: "h1"), "hub")
    }

    func testManualTaskIsAcceptedAtCreationAndEmptyFieldsAreNull() throws {
        let task = PraxisTask(title: "à la main", type: .anticipation)
        task.createdAt = t0; task.updatedAt = t0
        context.insert(task)
        let json = HubSnapshotExporter.task(task: task, focus: [], context: exportContext())
        XCTAssertEqual(json["accepted_at"] as? String, "2026-11-30T01:53:20+01:00")
        XCTAssertEqual(json["status"] as? String, "todo")
        for key in ["course", "due", "due_at", "notes", "hub_action_id", "hub_revision", "completed_at"] {
            XCTAssertTrue(json[key] is NSNull, "\(key) should be an explicit null")
        }
        XCTAssertTrue((json["focus"] as? [String: Any])?["last_at"] is NSNull)
    }

    func testSendPolicy() {
        XCTAssertEqual(SnapshotSendPolicy.decide(.http(status: 401, message: "Jeton", retryAfter: nil), attempt: 1),
                       .waitForTokenChange(message: "Jeton"))
        XCTAssertEqual(SnapshotSendPolicy.decide(.http(status: 403, message: "x", retryAfter: nil), attempt: 1),
                       .waitForHeartbeat(message: SnapshotSendPolicy.notEnabledMessage))
        XCTAssertEqual(SnapshotSendPolicy.decide(.http(status: 404, message: "x", retryAfter: nil), attempt: 1),
                       .waitForHeartbeat(message: SnapshotSendPolicy.notEnabledMessage))
        XCTAssertEqual(SnapshotSendPolicy.decide(.http(status: 429, message: "x", retryAfter: 9), attempt: 1), .retry(after: 9))
        XCTAssertEqual(SnapshotSendPolicy.decide(.http(status: 503, message: "x", retryAfter: nil), attempt: 3), .retry(after: 8))
        XCTAssertEqual(SnapshotSendPolicy.decide(.network("off"), attempt: 10), .retry(after: 60))
        XCTAssertEqual(SnapshotSendPolicy.decide(.http(status: 413, message: "Trop gros", retryAfter: nil), attempt: 1),
                       .waitForChange(message: "Trop gros"))
    }

    func testPraxisLink() {
        let id = UUID()
        XCTAssertEqual(PraxisLink.taskID(from: PraxisLink.taskURL(id)), id)
        XCTAssertNil(PraxisLink.taskID(from: URL(string: "praxis://course/\(id.uuidString)")!))
        XCTAssertNil(PraxisLink.taskID(from: URL(string: "https://task/\(id.uuidString)")!))
        XCTAssertNil(PraxisLink.taskID(from: URL(string: "praxis://task/pas-un-uuid")!))
    }
}
