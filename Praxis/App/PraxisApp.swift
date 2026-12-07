import SwiftUI
import SwiftData

@main
struct PraxisApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var session: AppSessionStore
    @StateObject private var transcription = LiveTranscriptionCoordinator()
    @StateObject private var importCoordinator: ImportTranscriptionCoordinator
    @StateObject private var aiSummary = AISummaryCoordinator()
    @StateObject private var taskStore: TaskStoreCoordinator
    @StateObject private var localLLM = LocalLLMCoordinator()
    @StateObject private var focusTimer = FocusTimerCoordinator()
    @StateObject private var updateChecker = UpdateCheckCoordinator()
    @StateObject private var mcpServer = MCPServerCoordinator()
    @StateObject private var hubSync: HubSyncCoordinator
    @StateObject private var taskSnapshot: TaskSnapshotCoordinator
    @StateObject private var hubInbox: HubInboxCoordinator

    /// The hub sync starts with the app, not with a window: a recording launched from the
    /// menu bar with the window closed must still hold its transcript back.
    init() {
        let session = AppSessionStore()
        let importer = ImportTranscriptionCoordinator()
        let hub = HubSyncCoordinator()
        hub.bind(session: session, importer: importer)
        hub.start()
        _session = StateObject(wrappedValue: session)
        _importCoordinator = StateObject(wrappedValue: importer)
        _hubSync = StateObject(wrappedValue: hub)

        // Like the vault sync, the task snapshot lives with the app, not with a window.
        let store = TaskStoreCoordinator()
        let snapshot = TaskSnapshotCoordinator(taskStore: store)
        snapshot.start()
        // And the way back: steelmountain's inbox, acknowledged by that same snapshot.
        let inbox = HubInboxCoordinator(taskStore: store, snapshot: snapshot)
        inbox.start()
        _taskStore = StateObject(wrappedValue: store)
        _taskSnapshot = StateObject(wrappedValue: snapshot)
        _hubInbox = StateObject(wrappedValue: inbox)
    }

    var body: some Scene {
        WindowGroup("Praxis", id: "main") {
            ContentView()
                .environmentObject(session)
                .environmentObject(transcription)
                .environmentObject(importCoordinator)
                .environmentObject(aiSummary)
                .environmentObject(taskStore)
                .environmentObject(localLLM)
                .environmentObject(focusTimer)
                .environmentObject(updateChecker)
                .environmentObject(mcpServer)
                .environmentObject(hubSync)
                .environmentObject(taskSnapshot)
                .environmentObject(hubInbox)
                .modelContainer(taskStore.modelContainer)
                .tint(.praxisAccent)
                .task {
                    // Started with the window rather than in `init`: it needs the store,
                    // and the store's own launch-time migration has to be done first.
                    await mcpServer.start(taskStore: taskStore)
                }
        }
        // `praxis://task/<id>` lands in the existing window instead of opening a second one.
        .handlesExternalEvents(matching: ["praxis"])

        MenuBarExtra {
            MenuBarContentView()
                .environmentObject(session)
                .environmentObject(transcription)
                .environmentObject(taskStore)
                .modelContainer(taskStore.modelContainer)
        } label: {
            MenuBarIconLabel(recordingState: session.recordingState)
        }
        .menuBarExtraStyle(.window)
    }
}

/// The Praxis "P" mark (template image, auto-tints for light/dark menu bar) with a small
/// status dot layered on top — keeps the brand glyph constant instead of swapping it out
/// for a different SF Symbol per state, while still surfacing recording status at a glance.
private struct MenuBarIconLabel: View {
    let recordingState: RecordingState

    var body: some View {
        Image("MenuBarIcon")
            .renderingMode(.template)
            .overlay(alignment: .bottomTrailing) {
                if let color = statusColor {
                    Circle()
                        .fill(color)
                        .frame(width: 6, height: 6)
                        .offset(x: 2, y: 2)
                }
            }
    }

    private var statusColor: Color? {
        switch recordingState {
        case .idle: return nil
        case .recording: return .red
        case .paused: return .orange
        case .transcribing: return .praxisAccent
        }
    }
}
