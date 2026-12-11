import SwiftUI
import SwiftData
import AppKit

/// Keyboard-driven review queue for auto-extracted tasks (`needsReview == true`) — "A"
/// accepts (keeps the task, clears the review flag), "R" rejects (archives via
/// `isRejected` rather than deleting — see `RejectedTasksView` for restore/permanent
/// delete, per Pierre's explicit "archiver, pas supprimer" call), "Entrée" opens the full
/// edit sheet, arrow keys move the selection.
struct TaskTriageView: View {
    @EnvironmentObject private var taskStore: TaskStoreCoordinator
    @EnvironmentObject private var localLLM: LocalLLMCoordinator
    @EnvironmentObject private var focusTimer: FocusTimerCoordinator
    @Environment(\.dismiss) private var dismiss

    @Query(
        filter: #Predicate<PraxisTask> { $0.needsReview && !$0.isDone && !$0.isRejected && $0.deletedAt == nil },
        sort: \PraxisTask.createdAt
    )
    private var queue: [PraxisTask]

    @State private var selectedIndex = 0
    @State private var editingTask: PraxisTask?
    /// Accepted without a date: its sheet opens to ask for one, and accepts on save.
    @State private var taskToDate: PraxisTask?
    @State private var taskBeingRejected: PraxisTask?
    @State private var rejectionReasonDraft = ""
    /// « Venues du hub »: only steelmountain's proposals.
    @State private var hubOnly = false

    private var shown: [PraxisTask] { hubOnly ? queue.filter { $0.hubActionId != nil } : queue }
    // Fully qualified: this app also declares its own `FocusState` enum
    // (FocusTimerCoordinator.swift, for the concentration timer) which shadows SwiftUI's
    // `@FocusState` property wrapper within this module.
    @SwiftUI.FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Trier les tâches").font(.title3)
                Spacer()
                if queue.contains(where: { $0.hubActionId != nil }) {
                    Toggle("Venues du hub", isOn: $hubOnly)
                        .toggleStyle(.button)
                        .controlSize(.small)
                        .onChange(of: hubOnly) { selectedIndex = 0 }
                }
                Text("A accepter · R rejeter · Entrée modifier · ↑↓ naviguer")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Button("Fermer") { dismiss() }
            }

            if shown.isEmpty {
                Text("Rien à trier.")
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { index, task in
                            triageCard(task, isSelected: index == selectedIndex)
                                .onTapGesture { selectedIndex = index }
                        }
                    }
                }
            }
        }
        .padding()
        .frame(width: 520, height: 560)
        .focusable()
        .focused($isFocused)
        .onAppear {
            isFocused = true
            selectedIndex = 0
        }
        .onKeyPress(action: handleKeyPress)
        .sheet(item: $editingTask) { task in
            TaskFormSheet(existingTask: task)
                .environmentObject(taskStore)
                .environmentObject(localLLM)
                .environmentObject(focusTimer)
        }
        .sheet(item: $taskToDate, onDismiss: { isFocused = true }) { task in
            TaskFormSheet(existingTask: task, acceptOnSave: true)
                .environmentObject(taskStore)
                .environmentObject(localLLM)
                .environmentObject(focusTimer)
        }
        .alert(
            "Rejeter « \(taskBeingRejected?.title ?? "") » ?",
            isPresented: Binding(
                get: { taskBeingRejected != nil },
                set: { if !$0 { taskBeingRejected = nil; isFocused = true } }
            )
        ) {
            TextField("Motif (facultatif)", text: $rejectionReasonDraft)
            Button("Rejeter", role: .destructive) {
                if let task = taskBeingRejected { confirmReject(task, reason: rejectionReasonDraft) }
            }
            Button("Annuler", role: .cancel) { taskBeingRejected = nil }
        } message: {
            Text("La tâche est archivée, récupérable depuis « Tâches rejetées ».")
        }
    }

    private func triageCard(_ task: PraxisTask, isSelected: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: task.type.iconName)
                .foregroundStyle(task.type.color)
                .frame(width: 22, height: 22)
                .background(task.type.color.opacity(0.15))
                .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(task.title).font(.callout)
                    if task.hubActionId != nil {
                        Text("hub")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.praxisAccent.opacity(0.18))
                            .clipShape(Capsule())
                    }
                }
                if let courseName = task.course?.displayName {
                    Text(courseName).font(.caption2).foregroundStyle(.tertiary)
                } else if task.hubActionId != nil {
                    Text("UE à choisir (Entrée pour modifier)").font(.caption2).foregroundStyle(.orange)
                }
                if let source = task.hubSource {
                    hubEvidence(source)
                }
                if !task.hubSubtaskHints.isEmpty {
                    hubHints(task)
                }
            }
            Spacer()

            Button { accept(task) } label: {
                Image(systemName: task.canBeAccepted ? "checkmark" : "calendar.badge.plus")
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .background(Color.green.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .help(task.canBeAccepted ? "Accepter (A)" : "Accepter (A) : une date sera demandée")

            Button { reject(task) } label: {
                Image(systemName: "xmark")
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .background(Color.red.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .help("Rejeter (R)")
        }
        .padding(8)
        .background(isSelected ? Color.praxisAccent.opacity(0.12) : Color.gray.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// What the hub heard, where, and a way to listen to it.
    @ViewBuilder
    private func hubEvidence(_ source: HubTaskSource) -> some View {
        if let quote = source.quote, !quote.isEmpty {
            Text("« \(quote) »")
                .font(.caption)
                .italic()
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
        HStack(spacing: 6) {
            if let session = source.eventTitle ?? source.title {
                Text(session).font(.caption2).foregroundStyle(.tertiary)
            }
            if let dueText = source.dueText, !dueText.isEmpty {
                Text("échéance dite : « \(dueText) »").font(.caption2).foregroundStyle(.tertiary)
            }
            if let raw = source.url, let url = URL(string: raw), url.scheme == "http" || url.scheme == "https" {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Label("Écouter", systemImage: "play.circle")
                }
                .buttonStyle(.link)
                .font(.caption2)
            }
        }
    }

    /// Subtasks the hub suggests: nothing is written until « Ajouter ».
    private func hubHints(_ task: PraxisTask) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Sous-tâches suggérées").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Button("Tout ajouter") { addHints(task.hubSubtaskHints, to: task) }
                    .buttonStyle(.link)
                    .font(.caption2)
            }
            ForEach(task.hubSubtaskHints, id: \.self) { hint in
                HStack(spacing: 4) {
                    Text("· \(hint)").font(.caption2)
                    Button("Ajouter") { addHints([hint], to: task) }
                        .buttonStyle(.link)
                        .font(.caption2)
                }
            }
        }
    }

    private func addHints(_ hints: [String], to task: PraxisTask) {
        var order = task.subtasks.count
        for hint in hints {
            let subtask = Subtask(title: hint, estimatedMinutes: 30, order: order, origin: "hub", parentTask: task)
            taskStore.modelContext.insert(subtask)
            order += 1
        }
        task.hubSubtaskHints = task.hubSubtaskHints.filter { !hints.contains($0) }
        task.updatedAt = Date()
        taskStore.save()
    }

    private func handleKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        guard !shown.isEmpty else { return .ignored }
        switch keyPress.key {
        case .upArrow:
            selectedIndex = max(0, selectedIndex - 1)
            return .handled
        case .downArrow:
            selectedIndex = min(shown.count - 1, selectedIndex + 1)
            return .handled
        case .return:
            if shown.indices.contains(selectedIndex) { editingTask = shown[selectedIndex] }
            return .handled
        default:
            break
        }
        switch keyPress.characters.lowercased() {
        case "a":
            if shown.indices.contains(selectedIndex) { accept(shown[selectedIndex]) }
            return .handled
        case "r":
            if shown.indices.contains(selectedIndex) { reject(shown[selectedIndex]) }
            return .handled
        default:
            return .ignored
        }
    }

    private func accept(_ task: PraxisTask) {
        // No date, no acceptance: the sheet asks for it and accepts once it is given.
        guard task.canBeAccepted else {
            taskToDate = task
            return
        }
        withAnimation(.easeOut(duration: 0.3)) {
            task.accept()
        }
        taskStore.save()
        selectedIndex = min(selectedIndex, max(0, shown.count - 1))
    }

    /// Asks for an optional reason first: it travels with the task to steelmountain, which
    /// uses it to stop proposing the same thing.
    private func reject(_ task: PraxisTask) {
        rejectionReasonDraft = ""
        taskBeingRejected = task
    }

    private func confirmReject(_ task: PraxisTask, reason: String) {
        withAnimation(.easeOut(duration: 0.3)) {
            task.reject(reason: reason)
        }
        taskStore.save()
        taskBeingRejected = nil
        selectedIndex = min(selectedIndex, max(0, shown.count - 1))
    }
}

/// Rejected tasks are archived, not deleted — this is the only place they're visible
/// again, with a way back (restore) or a real delete for tasks that truly don't matter.
struct RejectedTasksView: View {
    @EnvironmentObject private var taskStore: TaskStoreCoordinator
    @Environment(\.dismiss) private var dismiss
    let rejectedTasks: [PraxisTask]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tâches rejetées").font(.title3)
                Spacer()
                Button("Fermer") { dismiss() }
            }

            if rejectedTasks.isEmpty {
                Text("Aucune tâche rejetée.")
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
            } else {
                List {
                    ForEach(rejectedTasks) { task in
                        HStack(spacing: 8) {
                            Image(systemName: task.type.iconName)
                                .foregroundStyle(task.type.color)
                            Text(task.title)
                                .strikethrough()
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Restaurer") { restore(task) }
                                .font(.caption)
                            Button {
                                delete(task)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.red)
                        }
                    }
                }
            }
        }
        .padding()
        .frame(width: 420, height: 420)
    }

    private func restore(_ task: PraxisTask) {
        task.restoreFromRejection()
        taskStore.save()
    }

    /// Into the Corbeille, like every « Supprimer » in Praxis.
    private func delete(_ task: PraxisTask) {
        taskStore.moveToTrash(task)
    }
}
