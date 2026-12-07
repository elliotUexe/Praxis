import Foundation
import CryptoKit
import UniformTypeIdentifiers

/// The snapshot of every Praxis task sent to steelmountain (`PUT /v1/praxis/snapshot`).
///
/// This format is a contract with the hub, documented in the README (« steelmountain »).
/// Built as plain JSON dictionaries rather than Codable structs so that an absent value is
/// an explicit `null` — the hub sees every field of the contract on every task — and
/// serialised with sorted keys, so the same state always gives the same bytes.
///
/// Praxis stays the source of truth: the hub only reads this.
enum HubSnapshotExporter {
    static let schemaVersion = 1

    /// Correspondence with Praxis's own flags, first match wins:
    /// `isRejected` → `rejected`, `isDone` → `done`, `needsReview` (« À revoir ») → `review`,
    /// otherwise `todo`. No `doing`: the hub infers « en cours » from the focus sessions.
    static func status(isRejected: Bool, isDone: Bool, needsReview: Bool) -> String {
        if isRejected { return "rejected" }
        if isDone { return "done" }
        if needsReview { return "review" }
        return "todo"
    }

    /// `manual | recording | mcp | import | hub`, from Praxis's free-form `origin`.
    /// `llm_local` (extracted from a transcript) and a hand-typed task captured from the
    /// recording screen (it carries the transcript path) both count as `recording`.
    static func origin(raw: String, sourceTranscriptPath: String?, hubActionId: String?) -> String {
        if hubActionId != nil { return "hub" }
        if raw == "mcp" { return "mcp" }
        if raw.hasPrefix("skill_externe") { return "import" }
        if raw == "llm_local" { return "recording" }
        if sourceTranscriptPath != nil { return "recording" }
        return "manual"
    }

    struct Context {
        /// Vault-relative folder of the course root setting, e.g. `01_IMT`: course and
        /// attachment paths are stored relative to it, the hub wants them relative to the vault.
        var coursesFolder: String
        var appVersion: String
        var generatedAt: Date
        /// What the inbox recorded: results of Pierre's hub operations (`hub_ops`) and
        /// proposals refused as duplicates (part of `rejected_hub_actions`).
        var hubOps: [HubInboxState.OpResult] = []
        var duplicates: [HubInboxState.Duplicate] = []
        var timeZone: TimeZone = .current
        /// File size of a vault-relative path, nil if unreadable. Metadata only: the
        /// contents of an attachment are never read or sent.
        var fileSize: (String) -> Int64? = { _ in nil }
    }

    /// A rejected proposal stays in `rejected_hub_actions` this long.
    static let rejectionRetention = HubInboxState.rejectionRetention

    // MARK: - Snapshot

    static func snapshot(tasks: [PraxisTask], focusSessions: [FocusSession], context: Context) -> [String: Any] {
        let sessionsByTask = Dictionary(grouping: focusSessions.filter { $0.linkedTask != nil }) { $0.linkedTask!.id }
        // A task in the Corbeille is absent: for the hub, that is what deleted means.
        let ordered = tasks.filter { !$0.isInTrash }.sorted { $0.id.uuidString < $1.id.uuidString }
        let oldest = context.generatedAt.addingTimeInterval(-rejectionRetention)
        var rejectedHub: [[String: Any]] = ordered.compactMap { task in
            guard task.isRejected, let actionId = task.hubActionId,
                  (task.rejectedAt ?? task.updatedAt) >= oldest else { return nil }
            return [
                "hub_action_id": actionId,
                "at": nullable(task.rejectedAt.map { iso($0, context) }),
                "reason": nullable(task.rejectionReason),
                "duplicate_of": nullable(task.duplicateOfTaskID),
            ]
        }
        rejectedHub += context.duplicates.filter { $0.at >= oldest }.map {
            ["hub_action_id": $0.hubActionId, "at": iso($0.at, context), "reason": "doublon", "duplicate_of": $0.duplicateOf]
        }
        rejectedHub.sort { ($0["hub_action_id"] as? String ?? "") < ($1["hub_action_id"] as? String ?? "") }
        let hubOps: [[String: Any]] = context.hubOps
            .sorted { ($0.at, $0.id) < ($1.at, $1.id) }
            .map { ["id": $0.id, "status": $0.status, "reason": nullable($0.reason), "task_id": nullable($0.taskId), "at": iso($0.at, context)] }
        return [
            "schema": schemaVersion,
            "generated_at": iso(context.generatedAt, context),
            "app_version": context.appVersion,
            "tasks": ordered.map { task(task: $0, focus: sessionsByTask[$0.id] ?? [], context: context) },
            "rejected_hub_actions": rejectedHub,
            "hub_ops": hubOps,
        ]
    }

    static func task(task: PraxisTask, focus: [FocusSession], context: Context) -> [String: Any] {
        let subtasks = task.subtasks.sorted { ($0.order, $0.id.uuidString) < ($1.order, $1.id.uuidString) }
        let blocks = task.scheduledBlocks.sorted { $0.start < $1.start }
        let sessions = focus.sorted { $0.startedAt < $1.startedAt }
        let comments = task.comments.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        let attachments = task.attachments.sorted { ($0.addedAt, $0.id.uuidString) < ($1.addedAt, $1.id.uuidString) }

        let acceptedAt: Date? = task.acceptedAt
            ?? ((task.origin == "manuel" && task.hubActionId == nil && !task.needsReview) ? task.createdAt : nil)

        let course: Any = task.course.map { course -> [String: Any] in
            [
                "vault_dir": vaultPath(course.resolvedRelativePath, context),
                "name": course.displayName,
            ]
        } ?? NSNull()

        return [
            "id": task.id.uuidString,
            "title": task.title,
            "type": task.type.rawValue,
            "status": status(isRejected: task.isRejected, isDone: task.isDone, needsReview: task.needsReview),
            "course": course,
            "due": nullable(task.dueDate.map { day($0, context) }),
            // Praxis plans by day (the form's picker keeps whatever time it was opened at,
            // which means nothing): an hour exists only when the hub sent one.
            "due_at": nullable(task.dueAt.map { iso($0, context) }),
            "notes": nullable(task.detail),
            "origin": origin(raw: task.origin, sourceTranscriptPath: task.sourceTranscriptPath, hubActionId: task.hubActionId),
            "hub_action_id": nullable(task.hubActionId),
            "hub_revision": nullable(task.hubRevision),
            "hub_op_id": nullable(task.hubOpId),
            "created_at": iso(task.createdAt, context),
            "updated_at": iso(task.updatedAt, context),
            "accepted_at": nullable(acceptedAt.map { iso($0, context) }),
            "completed_at": nullable(task.completedAt.map { iso($0, context) }),
            "subtasks": subtasks.map { subtask -> [String: Any] in
                [
                    "id": subtask.id.uuidString,
                    "title": subtask.title,
                    "duration_min": subtask.estimatedMinutes,
                    "done": subtask.isDone,
                    "order": subtask.order,
                    // Praxis schedules no work sessions in the calendar (the revision agenda
                    // is written by Cowork): always null until it does.
                    "scheduled": NSNull(),
                ]
            },
            "work_sessions": blocks.map { block -> [String: Any] in
                [
                    "start": iso(block.start, context),
                    "end": iso(block.end, context),
                    "calendar_event_id": nullable(block.googleCalendarEventId),
                    "subtask_id": NSNull(),
                ]
            },
            "focus": focusSummary(sessions, context),
            "extra": extra(task, subtasks: subtasks, blocks: blocks, sessions: sessions,
                           comments: comments, attachments: attachments, context: context),
        ]
    }

    /// `sessions`: every run, finished or stopped early; `minutes`: time actually spent
    /// (the planned length for a finished run, the elapsed time for a stopped one).
    private static func focusSummary(_ sessions: [FocusSession], _ context: Context) -> [String: Any] {
        let minutes = sessions.reduce(0.0) { total, s in
            guard let end = s.completedAt else { return total }
            let elapsed = end.timeIntervalSince(s.startedAt) / 60
            return total + (s.wasCompleted ? Double(s.plannedDurationMinutes) : min(elapsed, Double(s.plannedDurationMinutes)))
        }
        let last = sessions.map { $0.completedAt ?? $0.startedAt }.max()
        return [
            "sessions": sessions.count,
            "minutes": Int(minutes.rounded()),
            "last_at": nullable(last.map { iso($0, context) }),
        ]
    }

    /// Everything else Praxis knows about the task, so nothing is lost on the way.
    private static func extra(
        _ task: PraxisTask, subtasks: [Subtask], blocks: [RevisionBlock], sessions: [FocusSession],
        comments: [TaskComment], attachments: [TaskAttachment], context: Context
    ) -> [String: Any] {
        [
            "origin_raw": task.origin,
            "hub_cancel_kept": task.hubCancelKept,
            "hub_cancelled_at": nullable(task.hubCancelledAt.map { iso($0, context) }),
            "hub_subtask_hints": task.hubSubtaskHints,
            "hub_source": nullable(task.hubSourceJSON),
            "is_done": task.isDone,
            "needs_review": task.needsReview,
            "is_rejected": task.isRejected,
            "rejected_at": nullable(task.rejectedAt.map { iso($0, context) }),
            "rejection_reason": nullable(task.rejectionReason),
            "duplicate_of": nullable(task.duplicateOfTaskID),
            "priority": task.priority.rawValue,
            "estimated_minutes": nullable(task.estimatedDurationMinutes),
            "remaining_minutes": nullable(task.remainingMinutes),
            "effective_due": nullable(task.effectiveDueDate.map { day($0, context) }),
            "blocked_reason": nullable(task.blockedReason),
            "waiting_on": nullable(task.waitingOn),
            "source_transcript_path": nullable(task.sourceTranscriptPath),
            "legacy_horizon_date": nullable(task.horizonDate.map { day($0, context) }),
            "course_id": nullable(task.course?.id),
            "course_stable_id": nullable(task.course?.stableID),
            "course_pole": nullable(task.course?.pole),
            "course_year": nullable(task.course?.year),
            "subtasks": subtasks.map { s -> [String: Any] in
                [
                    "id": s.id.uuidString,
                    "due": nullable(s.dueDate.map { day($0, context) }),
                    "priority": s.priority.rawValue,
                    "origin_raw": s.origin,
                ]
            },
            "work_session_ids": blocks.map { $0.id.uuidString },
            "focus_sessions": sessions.map { s -> [String: Any] in
                [
                    "id": s.id.uuidString,
                    "start": iso(s.startedAt, context),
                    "end": nullable(s.completedAt.map { iso($0, context) }),
                    "planned_min": s.plannedDurationMinutes,
                    "completed": s.wasCompleted,
                    "subtask_id": nullable(s.linkedSubtask?.id.uuidString),
                ]
            },
            "comments": comments.map { c -> [String: Any] in
                [
                    "id": c.id.uuidString,
                    "text": c.text,
                    "source": c.source,
                    "created_at": iso(c.createdAt, context),
                ]
            },
            // Metadata only: never the contents (the hub refuses bodies over 5 MB).
            "attachments": attachments.map { a -> [String: Any] in
                let path = vaultPath(a.relativePath, context)
                return [
                    "id": a.id.uuidString,
                    "name": a.displayName,
                    "type": mimeType(for: a.relativePath),
                    "size": nullable(context.fileSize(path).map { Int($0) }),
                    "path": path,
                    "added_at": iso(a.addedAt, context),
                ]
            },
        ]
    }

    // MARK: - Encoding and fingerprint

    /// Sorted keys, no escaped slashes: the same state always gives the same bytes.
    static func encode(_ snapshot: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// SHA-256 hex of some bytes (`X-Snapshot-Sha256` is the one of the body).
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The state's fingerprint: the snapshot without `generated_at`, which changes on every
    /// build. Equal fingerprints mean nothing changed for the hub.
    static func fingerprint(of snapshot: [String: Any]) throws -> String {
        var stable = snapshot
        stable["generated_at"] = nil
        return sha256Hex(try encode(stable))
    }

    // MARK: - Coverage

    /// Every stored field of every model the snapshot reads, and where it goes. The test
    /// « aucun champ oublié » compares this to the SwiftData schema: a field added to a
    /// model without being added here (and to the export) fails it.
    static let coveredFields: [String: Set<String>] = [
        "PraxisTask": [
            "id", "title", "detail", "typeRaw", "course", "sourceTranscriptPath", "origin", "isDone",
            "needsReview", "isRejected", "createdAt", "updatedAt", "completedAt", "dueDate",
            "estimatedDurationMinutes", "priorityRaw", "scheduledBlocks", "blockedReason", "waitingOn",
            "horizonDate", "comments", "subtasks", "attachments", "acceptedAt", "rejectedAt",
            "rejectionReason", "duplicateOfTaskID", "hubActionId", "hubRevision",
            // `deletedAt`: a task in the Corbeille is left out, which is how it is exported.
            "deletedAt", "hubOpId", "hubCancelledAt", "hubCancelKept", "dueAt", "hubSourceJSON",
            "hubSubtaskHintsJSON",
        ],
        "Subtask": ["id", "title", "estimatedMinutes", "dueDate", "isDone", "order", "origin", "parentTask", "priorityRaw"],
        "FocusSession": ["id", "startedAt", "plannedDurationMinutes", "completedAt", "wasCompleted", "linkedTask", "linkedSubtask"],
        "RevisionBlock": ["id", "start", "end", "googleCalendarEventId", "task"],
        "TaskComment": ["id", "text", "source", "createdAt", "task"],
        "TaskAttachment": ["id", "relativePath", "displayName", "addedAt", "task"],
        // `tasks` is the inverse of PraxisTask.course.
        "Course": ["id", "displayName", "pole", "year", "stableID", "relativePath", "tasks"],
    ]

    // MARK: - Formatting

    private static func nullable(_ value: Any?) -> Any { value ?? NSNull() }

    private static func vaultPath(_ relative: String, _ context: Context) -> String {
        let folder = context.coursesFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let rel = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return HubSyncPaths.nfc(folder.isEmpty ? rel : "\(folder)/\(rel)")
    }

    /// ISO 8601 with the offset, `2026-12-06T14:03:00+01:00`.
    static func iso(_ date: Date, _ context: Context) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = context.timeZone
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    /// `AAAA-MM-JJ` in the local calendar: Praxis dates are days.
    static func day(_ date: Date, _ context: Context) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = context.timeZone
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func mimeType(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
    }
}

/// What to do after a failed snapshot send. Pure, tested.
enum SnapshotSendPolicy: Equatable {
    /// Offline, 429, 5xx: try again after this delay. Only the latest state is ever sent.
    case retry(after: TimeInterval)
    /// 401: the token is wrong. Nothing more until it changes in Réglages.
    case waitForTokenChange(message: String)
    /// 403/404: the hub has not enabled tasks for this token yet (scope `tasks:ecole`, route
    /// being deployed). Tried again at launch and at every hourly heartbeat only.
    case waitForHeartbeat(message: String)
    /// Any other refusal (400, 413, 422…): shown, tried again at the next change or heartbeat.
    case waitForChange(message: String)

    static let notEnabledMessage = "Accès aux tâches pas encore activé sur steelmountain."

    static func decide(_ error: VaultHubClientError, attempt: Int) -> SnapshotSendPolicy {
        switch error {
        case .network:
            return .retry(after: HubSyncQueue.backoff(attempts: attempt))
        case .http(401, let message, _):
            return .waitForTokenChange(message: message)
        case .http(403, _, _), .http(404, _, _):
            return .waitForHeartbeat(message: notEnabledMessage)
        case .http(let status, _, let retryAfter) where status == 429 || status == 408 || status >= 500:
            return .retry(after: retryAfter ?? HubSyncQueue.backoff(attempts: attempt))
        case .http(_, let message, _):
            return .waitForChange(message: message)
        case .decoding(let message):
            return .waitForChange(message: message)
        }
    }
}

/// `praxis://task/<uuid>`, the link steelmountain puts on each task.
enum PraxisLink {
    static func taskURL(_ id: UUID) -> URL { URL(string: "praxis://task/\(id.uuidString)")! }

    /// The task id of a `praxis://task/<uuid>` link; nil for anything else.
    static func taskID(from url: URL) -> UUID? {
        guard url.scheme?.lowercased() == "praxis", url.host?.lowercased() == "task" else { return nil }
        let raw = url.pathComponents.first { $0 != "/" } ?? ""
        return UUID(uuidString: raw)
    }
}
