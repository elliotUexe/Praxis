import Foundation
import SwiftData

// MARK: - Wire format (GET /v1/praxis/inbox)

/// The inbox response. Unknown fields are ignored; an element that does not decode is
/// skipped rather than failing the whole response.
struct HubInboxResponse: Decodable {
    var serverTime: String?
    var claimHours: Int?
    var items: [HubInboxItem]
    var ops: [HubInboxOp]
    /// Elements present but unreadable: logged, never applied.
    var skipped: Int

    enum CodingKeys: String, CodingKey {
        case serverTime = "server_time", claimHours = "claim_hours", items, ops
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serverTime = try? c.decodeIfPresent(String.self, forKey: .serverTime)
        claimHours = try? c.decodeIfPresent(Int.self, forKey: .claimHours)
        let items = (try? c.decodeIfPresent(Lossy<HubInboxItem>.self, forKey: .items)) ?? Lossy()
        let ops = (try? c.decodeIfPresent(Lossy<HubInboxOp>.self, forKey: .ops)) ?? Lossy()
        self.items = items.values
        self.ops = ops.values
        skipped = items.skipped + ops.skipped
    }

    var isEmpty: Bool { items.isEmpty && ops.isEmpty }
}

struct HubInboxCourse: Decodable, Equatable {
    var label: String?
    var name: String?
    var vaultDir: String?
    enum CodingKeys: String, CodingKey { case label, name, vaultDir = "vault_dir" }
}

/// A task the hub proposes (from a recording): goes to « À revoir », never accepted alone.
struct HubInboxItem: Decodable, Equatable {
    struct Source: Decodable, Equatable {
        struct Event: Decodable, Equatable {
            var title: String?
            var startsAt: String?
            enum CodingKeys: String, CodingKey { case title, startsAt = "starts_at" }
        }
        var documentId: String?
        var title: String?
        var capturedAt: String?
        var event: Event?
        var evidenceSeconds: Double?
        var quote: String?
        var url: String?
        enum CodingKeys: String, CodingKey {
            case documentId = "document_id", title, capturedAt = "captured_at", event
            case evidenceSeconds = "evidence_s", quote, url
        }
    }

    var id: String
    var rev: Int
    var op: String                 // upsert | cancel
    var title: String?
    var type: String?
    var due: String?
    var dueAt: String?
    var dueText: String?
    var dueSource: String?
    var estimateMin: Int?
    var notes: String?
    var subtaskHints: [String]?
    var course: HubInboxCourse?
    var source: Source?
    var taskId: String?

    enum CodingKeys: String, CodingKey {
        case id, rev, op, title, type, due, dueAt = "due_at", dueText = "due_text", dueSource = "due_source"
        case estimateMin = "estimate_min", notes, subtaskHints = "subtask_hints", course, source, taskId = "task_id"
    }
}

/// A gesture Pierre made himself on the hub's Todo École page: applied without review.
struct HubInboxOp: Decodable, Equatable {
    var id: String
    var op: String                 // create | complete | delete
    var title: String?
    var type: String?
    var due: String?
    var dueAt: String?
    var notes: String?
    var course: HubInboxCourse?
    var status: String?
    var taskId: String?
    var baseUpdatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, op, title, type, due, dueAt = "due_at", notes, course, status
        case taskId = "task_id", baseUpdatedAt = "base_updated_at"
    }
}

/// Decodes what it can of an array.
struct Lossy<Element: Decodable>: Decodable {
    var values: [Element] = []
    var skipped = 0

    init() {}

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        while !c.isAtEnd {
            if let value = try? c.decode(Element.self) {
                values.append(value)
            } else {
                skipped += 1
                _ = try? c.decode(Skip.self)
            }
        }
    }

    /// Reads nothing, so it accepts any value: the container moves past the bad element
    /// (a failed decode leaves it in place, and the loop would never end).
    private struct Skip: Decodable { init(from decoder: Decoder) throws {} }
}

// MARK: - Local state

/// What Praxis remembers between pulls, persisted as JSON next to the vault sync's state.
/// Bounded: operation results 7 days / 500 entries, refused duplicates 90 days.
struct HubInboxState: Codable, Equatable {
    struct OpResult: Codable, Equatable {
        var id: String
        var status: String          // applied | conflict
        var reason: String?
        var taskId: String?
        var at: Date
    }

    struct Duplicate: Codable, Equatable {
        var hubActionId: String
        var at: Date
        var duplicateOf: String
    }

    static let opRetention: TimeInterval = 7 * 86_400
    static let maxOpResults = 500
    static let rejectionRetention: TimeInterval = 90 * 86_400

    var opResults: [OpResult] = []
    var duplicates: [Duplicate] = []
    /// Proposals the hub withdrew: a late re-served upsert must not bring them back.
    var cancelledActionIds: [String: Date] = [:]
    var lastSuccess: Date?
    /// False until the first successful pull: that one asks for `include_claimed`.
    var hasPulledOnce = false

    func result(for opId: String) -> OpResult? { opResults.first { $0.id == opId } }

    mutating func record(_ result: OpResult) {
        opResults.removeAll { $0.id == result.id }
        opResults.append(result)
    }

    mutating func prune(now: Date) {
        opResults = opResults.filter { now.timeIntervalSince($0.at) < Self.opRetention }
        if opResults.count > Self.maxOpResults { opResults = Array(opResults.suffix(Self.maxOpResults)) }
        duplicates = duplicates.filter { now.timeIntervalSince($0.at) < Self.rejectionRetention }
        cancelledActionIds = cancelledActionIds.filter { now.timeIntervalSince($0.value) < Self.rejectionRetention }
    }
}

// MARK: - Duplicate detection

enum HubDuplicateRule {
    static let jaccardThreshold = 0.6
    static let dueToleranceDays = 3
    /// Finished or rejected tasks still count as « already written » this long.
    static let lookbackDays = 60

    /// Lowercased, without accents or punctuation, single spaces.
    static func normalize(_ title: String) -> String {
        let folded = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "fr_FR"))
            .lowercased()
        let cleaned = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(cleaned).split(separator: " ").joined(separator: " ")
    }

    static func jaccard(_ a: String, _ b: String) -> Double {
        let wa = Set(normalize(a).split(separator: " ")), wb = Set(normalize(b).split(separator: " "))
        guard !wa.isEmpty || !wb.isEmpty else { return 1 }
        return Double(wa.intersection(wb).count) / Double(wa.union(wb).count)
    }

    static func titlesMatch(_ a: String, _ b: String) -> Bool {
        normalize(a) == normalize(b) || jaccard(a, b) >= jaccardThreshold
    }

    /// Equal, within ± 3 days, or one of them missing.
    static func datesMatch(_ a: Date?, _ b: Date?, calendar: Calendar) -> Bool {
        guard let a, let b else { return true }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: a), to: calendar.startOfDay(for: b)).day ?? 0
        return abs(days) <= dueToleranceDays
    }
}

// MARK: - Applying a pull

/// Applies one inbox response to the store, idempotently: the hub re-serves anything a
/// snapshot has not confirmed within 24 h, and `include_claimed` serves everything again.
@MainActor
struct HubInboxApplier {
    struct Report: Equatable {
        /// Something changed in the store or in the state (applied, refused, conflict).
        var changed = 0
        /// Tasks moved to the Corbeille by a hub « delete »: the toast offers to undo.
        var trashed: [UUID] = []
        /// Ops and items aimed at a task whose sheet is open: applied when it closes.
        var deferredItems: [HubInboxItem] = []
        var deferredOps: [HubInboxOp] = []
    }

    static let conflictModified = "tâche modifiée dans Praxis entre-temps"
    static let conflictDeleted = "tâche supprimée dans Praxis"
    /// Tolerance on `base_updated_at`: the hub's copy went through a second-precision clock.
    static let modificationTolerance: TimeInterval = 1

    let context: ModelContext
    var state: HubInboxState
    let now: Date
    var calendar: Calendar = .current
    /// Vault-relative `01_IMT/...` → the course, or nil.
    let resolveCourse: (String) -> Course?
    /// The task's form sheet is open: do not touch it now.
    let isBeingEdited: (UUID) -> Bool

    /// `updatedAt` of tasks before an op of this same pull touched them: a « complete » then
    /// a « delete » of one task were both based on the hub's same view of it.
    private var updatedBeforeThisPull: [UUID: Date] = [:]

    init(
        context: ModelContext, state: HubInboxState, now: Date, calendar: Calendar = .current,
        resolveCourse: @escaping (String) -> Course?, isBeingEdited: @escaping (UUID) -> Bool = { _ in false }
    ) {
        self.context = context
        self.state = state
        self.now = now
        self.calendar = calendar
        self.resolveCourse = resolveCourse
        self.isBeingEdited = isBeingEdited
    }

    /// Anything served, applied or refused: the snapshot leaves at once, it is the receipt
    /// (an element left unconfirmed is served again after 24 h).
    nonisolated static func needsAcknowledgement(response: HubInboxResponse, report: Report) -> Bool {
        report.changed > 0 || !response.isEmpty
    }

    mutating func apply(items: [HubInboxItem], ops: [HubInboxOp]) -> Report {
        var report = Report()
        for item in items { apply(item, into: &report) }
        for op in ops { apply(op, into: &report) }
        state.prune(now: now)
        return report
    }

    // MARK: Proposals

    private mutating func apply(_ item: HubInboxItem, into report: inout Report) {
        let actionId = item.id
        let existing = tasks(where: #Predicate<PraxisTask> { $0.hubActionId == actionId }).first
        if let existing, isBeingEdited(existing.id) {
            report.deferredItems.append(item)
            return
        }
        switch item.op {
        case "cancel":
            cancel(item, task: existing, into: &report)
        case "upsert":
            if let existing {
                guard !existing.isInTrash, isInReview(existing), (existing.hubRevision ?? 0) < item.rev else { return }
                fill(existing, from: item)
                existing.hubRevision = item.rev
                existing.updatedAt = now
                report.changed += 1
                return
            }
            guard state.cancelledActionIds[item.id] == nil,
                  !state.duplicates.contains(where: { $0.hubActionId == item.id }) else { return }
            if let duplicate = findDuplicate(of: item) {
                state.duplicates.append(.init(hubActionId: item.id, at: now, duplicateOf: duplicate.id.uuidString))
                report.changed += 1
                return
            }
            let task = PraxisTask(title: item.title ?? "Sans titre", type: TaskType(rawValue: item.type ?? "") ?? .rendu, origin: "hub")
            context.insert(task)
            task.needsReview = true
            task.hubActionId = item.id
            task.hubRevision = item.rev
            task.createdAt = now
            fill(task, from: item)
            task.updatedAt = now
            if let quote = item.source?.quote, !quote.isEmpty {
                context.insert(TaskComment(text: "Proposée par steelmountain : « \(quote) »", source: "hub", task: task))
            }
            report.changed += 1
        default:
            return
        }
    }

    private mutating func cancel(_ item: HubInboxItem, task: PraxisTask?, into report: inout Report) {
        if state.cancelledActionIds[item.id] == nil {
            state.cancelledActionIds[item.id] = now
            report.changed += 1
        }
        guard let task, !task.isInTrash else { return }
        if isInReview(task) {
            // Never accepted: withdrawn without a trace, not a rejection.
            context.delete(task)
            report.changed += 1
        } else if !task.isRejected, task.hubCancelledAt == nil, !task.hubCancelKept {
            task.hubCancelledAt = now
            report.changed += 1
        }
    }

    private func isInReview(_ task: PraxisTask) -> Bool {
        task.needsReview && !task.isDone && !task.isRejected
    }

    private func fill(_ task: PraxisTask, from item: HubInboxItem) {
        if let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { task.title = title }
        if let type = item.type.flatMap(TaskType.init(rawValue:)) { task.type = type }
        task.dueDate = item.due.flatMap(day)
        task.dueAt = item.dueAt.flatMap(Self.instant)
        if task.dueDate == nil, let dueAt = task.dueAt { task.dueDate = calendar.startOfDay(for: dueAt) }
        task.detail = item.notes.flatMap { $0.isEmpty ? nil : $0 }
        if let minutes = item.estimateMin, minutes > 0 { task.estimatedDurationMinutes = minutes }
        task.course = item.course?.vaultDir.flatMap(resolveCourse)
        task.hubSubtaskHints = item.subtaskHints ?? []
        task.hubSource = item.source.map {
            HubTaskSource(
                documentId: $0.documentId, title: $0.title, capturedAt: $0.capturedAt,
                eventTitle: $0.event?.title, eventStartsAt: $0.event?.startsAt,
                evidenceSeconds: $0.evidenceSeconds, quote: $0.quote, url: $0.url,
                dueText: item.dueText, dueSource: item.dueSource
            )
        } ?? (item.dueText == nil ? nil : HubTaskSource(dueText: item.dueText, dueSource: item.dueSource))
    }

    /// A task already written for the same thing: same course, open or recently closed,
    /// whatever its origin.
    private func findDuplicate(of item: HubInboxItem) -> PraxisTask? {
        guard let title = item.title else { return nil }
        let course = item.course?.vaultDir.flatMap(resolveCourse)
        let due = item.due.flatMap(day) ?? item.dueAt.flatMap(Self.instant)
        let horizon = now.addingTimeInterval(-Double(HubDuplicateRule.lookbackDays) * 86_400)
        return tasks(where: #Predicate<PraxisTask> { $0.deletedAt == nil }).first { task in
            guard task.course?.id == course?.id, task.hubActionId != item.id else { return false }
            if task.isDone || task.isRejected {
                let closed = task.completedAt ?? task.rejectedAt ?? task.updatedAt
                guard closed >= horizon else { return false }
            }
            return HubDuplicateRule.titlesMatch(task.title, title)
                && HubDuplicateRule.datesMatch(task.dueDate, due, calendar: calendar)
        }
    }

    // MARK: Pierre's operations

    private mutating func apply(_ op: HubInboxOp, into report: inout Report) {
        guard state.result(for: op.id) == nil else { return }
        switch op.op {
        case "create": create(op, into: &report)
        case "complete", "delete": modify(op, into: &report)
        default: return
        }
    }

    private mutating func create(_ op: HubInboxOp, into report: inout Report) {
        let opId = op.id
        if let existing = tasks(where: #Predicate<PraxisTask> { $0.hubOpId == opId }).first {
            record(op, "applied", nil, existing.id, into: &report)
            return
        }
        let task = PraxisTask(title: op.title ?? "Sans titre", type: TaskType(rawValue: op.type ?? "") ?? .rendu, origin: "hub_todo")
        context.insert(task)
        // Written by the student himself: straight to « À faire » when dated, no duplicate check.
        task.needsReview = false
        task.acceptedAt = now
        task.createdAt = now
        task.hubOpId = op.id
        task.dueDate = op.due.flatMap(day)
        task.dueAt = op.dueAt.flatMap(Self.instant)
        if task.dueDate == nil, let dueAt = task.dueAt { task.dueDate = calendar.startOfDay(for: dueAt) }
        task.detail = op.notes.flatMap { $0.isEmpty ? nil : $0 }
        task.course = op.course?.vaultDir.flatMap(resolveCourse)
        task.updatedAt = now
        // Accepted only with a date (Pierre's rule): undated, it waits in « À revoir ».
        if task.canBeAccepted { task.acceptedAt = now } else { task.acceptedAt = nil; task.needsReview = true }
        if op.status == "done" { task.markDone(at: now) }
        record(op, "applied", nil, task.id, into: &report)
    }

    private mutating func modify(_ op: HubInboxOp, into report: inout Report) {
        let isDelete = op.op == "delete"
        guard let id = op.taskId.flatMap(UUID.init(uuidString:)),
              let task = tasks(where: #Predicate<PraxisTask> { $0.id == id }).first, !task.isInTrash else {
            // Already gone: a delete has nothing left to do, a complete cannot be honoured.
            record(op, isDelete ? "applied" : "conflict", isDelete ? nil : Self.conflictDeleted,
                   op.taskId, into: &report)
            return
        }
        if isBeingEdited(task.id) {
            report.deferredOps.append(op)
            return
        }
        if !isDelete, task.isDone {
            record(op, "applied", nil, task.id, into: &report)
            return
        }
        if let base = op.baseUpdatedAt.flatMap(Self.instant) {
            let local = updatedBeforeThisPull[task.id] ?? task.updatedAt
            if local.timeIntervalSince(base) > Self.modificationTolerance {
                record(op, "conflict", Self.conflictModified, task.id, into: &report)
                return
            }
        }
        if updatedBeforeThisPull[task.id] == nil { updatedBeforeThisPull[task.id] = task.updatedAt }
        if isDelete {
            task.moveToTrash(at: now)
            report.trashed.append(task.id)
        } else {
            task.markDone(at: now)
        }
        record(op, "applied", nil, task.id, into: &report)
    }

    private mutating func record(_ op: HubInboxOp, _ status: String, _ reason: String?, _ taskId: UUID, into report: inout Report) {
        record(op, status, reason, taskId.uuidString, into: &report)
    }

    private mutating func record(_ op: HubInboxOp, _ status: String, _ reason: String?, _ taskId: String?, into report: inout Report) {
        state.record(.init(id: op.id, status: status, reason: reason, taskId: taskId, at: now))
        report.changed += 1
    }

    // MARK: Helpers

    private func tasks(where predicate: Predicate<PraxisTask>) -> [PraxisTask] {
        (try? context.fetch(FetchDescriptor<PraxisTask>(predicate: predicate))) ?? []
    }

    /// `AAAA-MM-JJ` as local midnight, like every other day in Praxis.
    private func day(_ raw: String) -> Date? {
        let parts = raw.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// ISO 8601 with offset, fractional seconds or not.
    static func instant(_ raw: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: raw) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: raw)
    }
}
