import Foundation
import SwiftData
import AppKit
import Combine

/// Where the inbox state lives: Application Support, next to the vault sync's own state.
enum HubInboxStore {
    static var file: URL { HubSyncCoordinator.stateFolder.appendingPathComponent("inbox.json") }

    static func load() -> HubInboxState {
        guard let data = try? Data(contentsOf: file),
              let state = try? JSONDecoder().decode(HubInboxState.self, from: data) else { return HubInboxState() }
        return state
    }

    static func save(_ state: HubInboxState) {
        try? FileManager.default.createDirectory(at: HubSyncCoordinator.stateFolder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: file, options: .atomic) }
    }
}

/// Pulls steelmountain's inbox (« Recevoir les tâches du hub »): at launch, every 90 s while
/// the app is open (not while the Mac sleeps, one pull at a time), and before the snapshot
/// on « Synchroniser maintenant ». Whatever a pull applies or refuses is saved, then the
/// snapshot leaves at once: that snapshot is the hub's acknowledgement.
@MainActor
final class HubInboxCoordinator: ObservableObject {
    static let enabledKey = "hubInboxEnabled"
    static let interval: TimeInterval = 90
    static let maxBackoff: TimeInterval = 900
    static let toastDuration: TimeInterval = 10
    static let notEnabledMessage = "Accès aux tâches pas encore activé sur steelmountain."

    /// On by default, but only ever runs with « Envoyer mes tâches »: without snapshots,
    /// nothing would confirm what was received.
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var isPulling = false
    @Published private(set) var lastSuccess: Date?
    @Published private(set) var lastError: String?
    /// Tasks a hub « delete » just put in the Corbeille: the toast offers « Annuler ».
    @Published private(set) var recentlyTrashed: [UUID] = []

    private let taskStore: TaskStoreCoordinator
    private let snapshot: TaskSnapshotCoordinator
    private var client: VaultHubClient?
    private var state: HubInboxState
    private var timer: Timer?
    private var hourlyTimer: Timer?
    private var toastTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var editingObserver: AnyCancellable?
    private var failures = 0
    private var notBefore: Date?
    private var blockedUntilTokenChange = false
    private var waitingForHeartbeat = false
    private var pendingItems: [HubInboxItem] = []
    private var pendingOps: [HubInboxOp] = []
    private var generation = 0

    init(taskStore: TaskStoreCoordinator, snapshot: TaskSnapshotCoordinator) {
        self.taskStore = taskStore
        self.snapshot = snapshot
        self.state = HubInboxStore.load()
        self.lastSuccess = state.lastSuccess
    }

    func start() {
        guard !isRunning else { return }
        guard Self.isEnabled, TaskSnapshotCoordinator.isEnabled else { return }
        guard let token = KeychainStore.get(HubSyncCoordinator.tokenKeychainKey), !token.isEmpty else {
            lastError = "Aucun jeton : colle-le dans Réglages > steelmountain."
            return
        }
        guard let base = URL(string: HubSyncCoordinator.hubURLString.trimmingCharacters(in: .whitespaces)),
              base.scheme == "http" || base.scheme == "https" else {
            lastError = "URL du hub invalide."
            return
        }
        generation += 1
        client = VaultHubClient(baseURL: base, token: token, session: VaultHubClient.makeSession())
        isRunning = true
        lastError = nil
        failures = 0
        notBefore = nil
        blockedUntilTokenChange = false
        waitingForHeartbeat = false

        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.timer?.invalidate(); self?.timer = nil }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleTimer(); self?.tick() }
        })
        // A sheet closing releases what was held for its task.
        editingObserver = taskStore.$editingTaskIDs.dropFirst().sink { [weak self] _ in
            Task { @MainActor in self?.applyPending() }
        }
        hourlyTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.heartbeat() }
        }
        scheduleTimer()
        heartbeat()
    }

    func stop() {
        generation += 1
        timer?.invalidate(); timer = nil
        hourlyTimer?.invalidate(); hourlyTimer = nil
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers = []
        editingObserver = nil
        client?.session.invalidateAndCancel()
        client = nil
        isRunning = false
        isPulling = false
    }

    /// Token, URL or toggles changed in Réglages.
    func restart() {
        stop()
        lastError = nil
        start()
    }

    /// « Synchroniser maintenant »: the inbox first, then the snapshot.
    func syncNow(includeClaimed: Bool = false) {
        guard isRunning else { start(); snapshot.syncNow(); return }
        blockedUntilTokenChange = false
        waitingForHeartbeat = false
        notBefore = nil
        Task { @MainActor in
            await pull(includeClaimed: includeClaimed)
            snapshot.syncNow()
        }
    }

    // MARK: - Toast

    func undoRecentTrash() {
        let ids = recentlyTrashed
        dismissToast()
        guard !ids.isEmpty else { return }
        let descriptor = FetchDescriptor<PraxisTask>(predicate: #Predicate { $0.deletedAt != nil })
        for task in (try? taskStore.modelContext.fetch(descriptor)) ?? [] where ids.contains(task.id) {
            task.restoreFromTrash()
        }
        taskStore.save()
    }

    func dismissToast() {
        toastTimer?.invalidate(); toastTimer = nil
        recentlyTrashed = []
    }

    private func showToast(_ ids: [UUID]) {
        recentlyTrashed += ids
        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: Self.toastDuration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissToast() }
        }
    }

    // MARK: - Triggers

    private func scheduleTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        guard isRunning, !blockedUntilTokenChange, !waitingForHeartbeat else { return }
        if let notBefore, Date() < notBefore { return }
        Task { @MainActor in await pull(includeClaimed: false) }
    }

    /// Launch and every hour: the only moments a 403/404 is asked again.
    private func heartbeat() {
        guard isRunning, !blockedUntilTokenChange else { return }
        waitingForHeartbeat = false
        notBefore = nil
        Task { @MainActor in await pull(includeClaimed: false) }
    }

    // MARK: - Pull

    private func pull(includeClaimed: Bool) async {
        guard isRunning, let client, !isPulling else { return }
        isPulling = true
        let gen = generation
        defer { if gen == generation { isPulling = false } }
        do {
            // The very first pull of an install asks for everything still unconfirmed.
            let response = try await client.inbox(includeClaimed: includeClaimed || !state.hasPulledOnce)
            guard gen == generation else { return }
            failures = 0
            notBefore = nil
            lastError = nil
            if response.skipped > 0 {
                hubSyncLog.error("inbox: \(response.skipped, privacy: .public) unreadable elements skipped")
            }
            let report = apply(items: response.items, ops: response.ops)
            state.lastSuccess = Date()
            state.hasPulledOnce = true
            lastSuccess = state.lastSuccess
            HubInboxStore.save(state)
            if HubInboxApplier.needsAcknowledgement(response: response, report: report) {
                hubSyncLog.notice("inbox: \(response.items.count, privacy: .public) items, \(response.ops.count, privacy: .public) ops, \(report.changed, privacy: .public) changes")
                snapshot.sendNow()
            }
        } catch let error as VaultHubClientError {
            guard gen == generation else { return }
            handleFailure(error)
        } catch {
            guard gen == generation else { return }
            handleFailure(.network(error.localizedDescription))
        }
    }

    /// Applies, saves, keeps what waits on an open sheet.
    private func apply(items: [HubInboxItem], ops: [HubInboxOp]) -> HubInboxApplier.Report {
        let store = taskStore
        var applier = HubInboxApplier(
            context: store.modelContext, state: state, now: Date(),
            resolveCourse: { store.course(forVaultDir: $0) },
            isBeingEdited: { store.editingTaskIDs.contains($0) }
        )
        let report = applier.apply(items: items, ops: ops)
        state = applier.state
        taskStore.save()
        for item in report.deferredItems where !pendingItems.contains(where: { $0.id == item.id && $0.rev == item.rev }) {
            pendingItems.append(item)
        }
        for op in report.deferredOps where !pendingOps.contains(where: { $0.id == op.id }) {
            pendingOps.append(op)
        }
        if !report.trashed.isEmpty { showToast(report.trashed) }
        return report
    }

    private func applyPending() {
        guard isRunning, !pendingItems.isEmpty || !pendingOps.isEmpty else { return }
        let items = pendingItems, ops = pendingOps
        pendingItems = []
        pendingOps = []
        let report = apply(items: items, ops: ops)
        HubInboxStore.save(state)
        if report.changed > 0 { snapshot.sendNow() }
    }

    private func handleFailure(_ error: VaultHubClientError) {
        switch error {
        case .http(401, let message, _):
            blockedUntilTokenChange = true
            lastError = "\(message) Change le jeton dans Réglages > steelmountain."
        case .http(403, _, _), .http(404, _, _):
            waitingForHeartbeat = true
            lastError = Self.notEnabledMessage
        default:
            // Network, 429, 5xx, unreadable body: quiet, the next pull just comes later.
            failures += 1
            var wait = min(Self.maxBackoff, Self.interval * pow(2, Double(failures - 1)))
            if case .http(429, _, let retryAfter?) = error { wait = max(wait, retryAfter) }
            notBefore = failures > 1 || wait > Self.interval ? Date().addingTimeInterval(wait) : nil
            lastError = error.displayMessage
        }
        hubSyncLog.error("inbox failed: \(error.displayMessage, privacy: .public)")
    }
}
