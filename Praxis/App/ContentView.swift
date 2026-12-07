import SwiftUI
import SwiftData

/// Phase 2 (Praxis MVP): sidebar sections of the integrated app shell. Replaces the old
/// fixed-size two-column `HStack` (recording + AI notes side by side) with a resizable,
/// full-screen-capable `NavigationSplitView` — "intègre-le totalement, pas un truc à part"
/// per Pierre's review: one window, one visual identity, not a bolted-on Tâches window.
enum AppSection: String, CaseIterable, Identifiable {
    case accueil = "Accueil"
    case recording = "Enregistrement"
    case tasks = "Tâches"
    case trash = "Corbeille"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .accueil: return "house"
        case .recording: return "waveform"
        case .tasks: return "checklist"
        case .trash: return "trash"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var session: AppSessionStore
    @EnvironmentObject private var transcription: LiveTranscriptionCoordinator
    @EnvironmentObject private var importCoordinator: ImportTranscriptionCoordinator
    @EnvironmentObject private var updateChecker: UpdateCheckCoordinator
    @EnvironmentObject private var aiSummary: AISummaryCoordinator
    @EnvironmentObject private var taskStore: TaskStoreCoordinator
    @EnvironmentObject private var hubSync: HubSyncCoordinator
    @EnvironmentObject private var taskSnapshot: TaskSnapshotCoordinator
    @EnvironmentObject private var hubInbox: HubInboxCoordinator
    @Query(filter: #Predicate<PraxisTask> { $0.deletedAt != nil })
    private var trashedTasks: [PraxisTask]
    @Query(filter: #Predicate<PraxisTask> { $0.needsReview && !$0.isDone && !$0.isRejected && $0.deletedAt == nil })
    private var needsReviewTasks: [PraxisTask]

    @State private var selectedSection: AppSection? = .accueil
    @State private var isSettingsPresented = false
    @State private var isVaultSetupPresented = false
    @State private var isUnresolvedPresented = false
    /// Vault path of the course the Tâches list is filtered on, or nil for "toutes les
    /// matières". Lives here rather than inside `TasksSectionView` so Accueil can set it
    /// while navigating (tap a course card → Tâches, already filtered on that course).
    @State private var taskCourseFilter: String?

    @AppStorage("appAppearance") private var appearanceRaw = AppAppearance.auto.rawValue

    var body: some View {
        VStack(spacing: 0) {
            vaultBanner
            splitView
        }
        .sheet(isPresented: $isVaultSetupPresented) {
            VaultSetupView(isInitialSetup: !VaultSettings.isRootReachable) {
                session.reloadCourses()
                taskStore.migrateCourses()
            }
        }
        .sheet(isPresented: $isUnresolvedPresented) {
            UnresolvedCoursesView().environmentObject(taskStore)
        }
    }

    /// Shown rather than blocking. A folder that moved is no reason to stop someone reading
    /// their task list, and a modal on launch would be the first thing they meet.
    @ViewBuilder
    private var vaultBanner: some View {
        if !VaultSettings.isRootReachable {
            banner(
                text: "Dossier de cours introuvable.",
                action: "Le choisir",
                color: .orange
            ) { isVaultSetupPresented = true }
        } else if !taskStore.unresolvedCourses.isEmpty {
            let count = taskStore.unresolvedCourses.count
            banner(
                text: "\(count) matière\(count > 1 ? "s" : "") introuvable\(count > 1 ? "s" : "") : dossier déplacé ou supprimé.",
                action: "Corriger",
                color: .orange
            ) { isUnresolvedPresented = true }
        }
    }

    private func banner(text: String, action: String, color: Color, perform: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(color)
            Text(text).font(.caption)
            Spacer()
            Button(action, action: perform)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(color.opacity(0.12))
    }

    private var splitView: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(AppSection.allCases, selection: $selectedSection) { section in
                    HStack {
                        Label(section.rawValue, systemImage: section.icon)
                        if section == .tasks, !needsReviewTasks.isEmpty {
                            Spacer()
                            Text("\(needsReviewTasks.count)")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.25))
                                .clipShape(Capsule())
                        }
                        if section == .trash, !trashedTasks.isEmpty {
                            Spacer()
                            Text("\(trashedTasks.count)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tag(section)
                }
                // Attached to the list rather than stacked under it: on macOS 26+ the
                // sidebar is an inset panel, and a footer laid out below the list sat
                // partly under the window's bottom edge whenever the detail column ran
                // taller than the window.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        Divider()
                        sidebarStatusRow
                    }
                }
            }
            .navigationTitle("Praxis")
        } detail: {
            switch selectedSection ?? .accueil {
            case .accueil:
                AccueilSectionView(
                    selectedSection: $selectedSection,
                    taskCourseFilter: $taskCourseFilter
                )
            case .recording:
                RecordingSectionView()
            case .tasks:
                TasksSectionView(courseFilter: $taskCourseFilter)
            case .trash:
                TrashView()
            }
        }
        .frame(minWidth: 760, minHeight: 520)
        .preferredColorScheme((AppAppearance(rawValue: appearanceRaw) ?? .auto).colorScheme)
        .task {
            await transcription.prepare()
            await importCoordinator.prepare()
            await updateChecker.checkForUpdates()
            // Auto-install without asking, per Pierre's request — but never while an
            // enregistrement is actually in progress, since installing quits the app.
            if updateChecker.updateAvailable, session.recordingState == .idle {
                await updateChecker.downloadAndInstallUpdate()
            }
        }
        .sheet(isPresented: $isSettingsPresented) {
            SettingsView()
                .environmentObject(aiSummary)
                .environmentObject(transcription)
                .environmentObject(importCoordinator)
                .environmentObject(hubSync)
                .environmentObject(taskSnapshot)
                .environmentObject(hubInbox)
        }
        .overlay(alignment: .bottom) { hubTrashToast }
        .handlesExternalEvents(preferring: ["praxis"], allowing: ["praxis"])
        .onOpenURL { url in
            // praxis://task/<id>: the Tâches section, then the task's own sheet.
            guard let id = PraxisLink.taskID(from: url) else { return }
            selectedSection = .tasks
            taskStore.taskToOpen = id
            NSApp.activate(ignoringOtherApps: true)
        }
        .onAppear {
            // Only asked for when there is nothing usable to fall back on: an upgrade from a
            // previous version keeps working without ever seeing this.
            if !VaultSettings.isRootReachable { isVaultSetupPresented = true }
        }
    }

    /// « Supprimée depuis le hub — Annuler », 10 s after a hub « delete ».
    @ViewBuilder
    private var hubTrashToast: some View {
        if !hubInbox.recentlyTrashed.isEmpty {
            let count = hubInbox.recentlyTrashed.count
            HStack(spacing: 10) {
                Image(systemName: "trash")
                Text(count > 1 ? "\(count) tâches supprimées depuis le hub" : "Supprimée depuis le hub")
                    .font(.callout)
                Button("Annuler") { hubInbox.undoRecentTrash() }
                    .controlSize(.small)
                Button { hubInbox.dismissToast() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .shadow(radius: 4)
            .padding(.bottom, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// "Réglages accessibles depuis un bouton ⚙ à côté du statut" per the design handoff —
    /// bottom-left footer of the sidebar (below the section list), matching the reference
    /// design exactly (a first attempt placed this above the list instead, which read as
    /// competing with the native "Praxis" sidebar title for the same top real estate).
    private var sidebarStatusRow: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(statusLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            HubSyncStatusBadge()
            Button {
                isSettingsPresented = true
            } label: {
                Image(systemName: "gearshape")
                    .overlay(alignment: .topTrailing) {
                        if updateChecker.updateAvailable {
                            Circle()
                                .fill(Color.praxisAccent)
                                .frame(width: 6, height: 6)
                                .offset(x: 4, y: -2)
                        }
                    }
            }
            .buttonStyle(.plain)
            .help(updateChecker.updateAvailable ? "Mise à jour disponible (\(updateChecker.latestVersion ?? ""))" : "Réglages")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var statusLabel: String {
        switch session.recordingState {
        case .idle: return "Prêt"
        case .recording: return "Enregistrement"
        case .paused: return "En pause"
        case .transcribing: return "Transcription…"
        }
    }

    private var statusColor: Color {
        switch session.recordingState {
        case .idle: return .secondary
        case .recording: return .red
        case .paused: return .orange
        case .transcribing: return .praxisAccent
        }
    }
}
