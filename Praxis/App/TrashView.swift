import SwiftUI
import SwiftData

/// The Corbeille: every « Supprimer » of Praxis and every « delete » from steelmountain's
/// Todo École page lands here. Restorable; purged for good after 30 days, or by
/// « Vider la corbeille ». A task in here is out of every list and of the snapshot.
struct TrashView: View {
    @EnvironmentObject private var taskStore: TaskStoreCoordinator
    @Query(filter: #Predicate<PraxisTask> { $0.deletedAt != nil }, sort: \PraxisTask.deletedAt, order: .reverse)
    private var trashed: [PraxisTask]
    @State private var isEmptyConfirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Corbeille").font(.title3)
                Spacer()
                if !trashed.isEmpty {
                    Button("Vider la corbeille", role: .destructive) { isEmptyConfirming = true }
                }
            }
            Text("Les tâches supprimées restent ici 30 jours, puis disparaissent définitivement.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()

            if trashed.isEmpty {
                Text("La corbeille est vide.")
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
            } else {
                List {
                    ForEach(trashed) { task in
                        HStack(spacing: 8) {
                            Image(systemName: task.type.iconName)
                                .foregroundStyle(task.type.color)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(task.title)
                                Text(caption(for: task))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Button("Restaurer") {
                                task.restoreFromTrash()
                                taskStore.save()
                            }
                            .font(.caption)
                        }
                    }
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .confirmationDialog(
            "Supprimer définitivement \(trashed.count) tâche\(trashed.count > 1 ? "s" : "") ?",
            isPresented: $isEmptyConfirming
        ) {
            Button("Vider la corbeille", role: .destructive) {
                trashed.forEach(taskStore.modelContext.delete)
                taskStore.save()
            }
        } message: {
            Text("Elles ne pourront plus être restaurées.")
        }
    }

    private func caption(for task: PraxisTask) -> String {
        var parts: [String] = []
        if let name = task.course?.displayName { parts.append(name) }
        if let deleted = task.deletedAt {
            parts.append("supprimée le \(deleted.formatted(.dateTime.day().month(.abbreviated).hour().minute()))")
        }
        return parts.joined(separator: " · ")
    }
}
