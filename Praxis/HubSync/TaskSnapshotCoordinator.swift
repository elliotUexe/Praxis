import Foundation
import SwiftData
import Network
import AppKit

/// Sends the snapshot of every task to steelmountain (« Envoyer mes tâches »).
///
/// Triggers: 10 s after a save of any `ModelContext` (the app's views, the MCP server, the
/// triage — deletions included), at launch, every hour, and on « Synchroniser maintenant ».
/// There is no queue: a send always builds the current state from the app's main context,
/// so only the latest snapshot ever travels. Same hub URL and Keychain token as the vault sync.
@MainActor
final class TaskSnapshotCoordinator: ObservableObject {
    static let enabledKey = "hubTasksEnabled"
    static let lastSuccessKey = "hubTasksLastSuccess"
    static let saveDebounce: TimeInterval = 10

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var isSending = false
    @Published private(set) var lastSuccess: Date? = UserDefaults.standard.object(forKey: lastSuccessKey) as? Date
    @Published private(set) var lastError: String?
    @Published private(set) var lastTaskCount: Int?

    private let taskStore: TaskStoreCoordinator
    private var client: VaultHubClient?
    private var saveObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private var networkWasSatisfied = true
    private var debounceTimer: Timer?
    private var retryTimer: Timer?
    private var hourlyTimer: Timer?
    private var attempt = 0
    /// Fingerprint the hub last answered 2xx to: an identical state is not sent again
    /// (except by the hourly heartbeat).
    private var acceptedFingerprint: String?
    /// 401: nothing until the token changes. 403/404: only heartbeat and launch.
    private var blockedUntilTokenChange = false
    private var waitingForHeartbeat = false
    private var sendRequestedWhileSending = false
    private var generation = 0

    init(taskStore: TaskStoreCoordinator) {
        self.taskStore = taskStore
    }

    func start() {
        guard Self.isEnabled, !isRunning else { return }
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
        blockedUntilTokenChange = false
        waitingForHeartbeat = false
        attempt = 0

        // Every context of the process, not just the main one: the MCP tools and the views
        // both save, and a deletion is a save too.
        saveObserver = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.contextDidSave() }
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(satisfied: satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "praxis.hubtasks.network"))
        pathMonitor = monitor

        hourlyTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.heartbeat() }
        }
        // Launch counts as a heartbeat: a 403 from yesterday is worth asking again.
        heartbeat()
    }

    func stop() {
        generation += 1
        if let saveObserver { NotificationCenter.default.removeObserver(saveObserver) }
        saveObserver = nil
        pathMonitor?.cancel(); pathMonitor = nil
        debounceTimer?.invalidate(); debounceTimer = nil
        retryTimer?.invalidate(); retryTimer = nil
        hourlyTimer?.invalidate(); hourlyTimer = nil
        client?.session.invalidateAndCancel()
        client = nil
        isRunning = false
        isSending = false
    }

    /// Token or URL changed in Réglages: a 401 no longer holds.
    func restart() {
        stop()
        acceptedFingerprint = nil
        lastError = nil
        start()
    }

    func syncNow() {
        if !isRunning { start(); return }
        blockedUntilTokenChange = false
        waitingForHeartbeat = false
        send(force: true)
    }

    /// The inbox applied something: the snapshot is its acknowledgement, so it leaves now
    /// rather than after the 10 s debounce. A wait the hub imposed (429) still holds.
    func sendNow() {
        guard isRunning, !blockedUntilTokenChange, !waitingForHeartbeat, retryTimer == nil else { return }
        debounceTimer?.invalidate(); debounceTimer = nil
        send(force: true)
    }

    // MARK: - Triggers

    private func contextDidSave() {
        guard isRunning, !blockedUntilTokenChange, !waitingForHeartbeat else { return }
        // A retry is already scheduled (429 Retry-After, backoff): it builds the snapshot
        // when it fires, so it carries this change too without cutting the hub's wait short.
        guard retryTimer == nil else { return }
        // At most 10 s after the first save of a burst: later saves do not push it back,
        // so a busy session still reaches the hub within the 15 s the hub expects.
        guard debounceTimer == nil else { return }
        debounceTimer = Timer.scheduledTimer(withTimeInterval: Self.saveDebounce, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.debounceTimer = nil
                self?.send(force: false)
            }
        }
    }

    private func heartbeat() {
        guard isRunning, !blockedUntilTokenChange else { return }
        waitingForHeartbeat = false
        send(force: true)
    }

    private func networkChanged(satisfied: Bool) {
        defer { networkWasSatisfied = satisfied }
        guard satisfied, !networkWasSatisfied, isRunning else { return }
        guard !blockedUntilTokenChange, !waitingForHeartbeat else { return }
        // Back online: whatever failed or changed meanwhile goes now.
        retryTimer?.invalidate(); retryTimer = nil
        attempt = 0
        send(force: false)
    }

    // MARK: - Send

    private func send(force: Bool) {
        guard isRunning, let client else { return }
        if isSending { sendRequestedWhileSending = true; return }

        let snapshot: [String: Any]
        let body: Data
        let fingerprint: String
        do {
            snapshot = try buildSnapshot()
            fingerprint = try HubSnapshotExporter.fingerprint(of: snapshot)
            if !force, fingerprint == acceptedFingerprint { return }
            body = try HubSnapshotExporter.encode(snapshot)
        } catch {
            lastError = "Instantané impossible à construire : \(error.localizedDescription)"
            return
        }
        let count = (snapshot["tasks"] as? [Any])?.count ?? 0
        let sha = HubSnapshotExporter.sha256Hex(body)
        let gen = generation
        isSending = true
        retryTimer?.invalidate(); retryTimer = nil

        Task {
            do {
                try await client.putSnapshot(body: body, sha256: sha)
                guard gen == generation else { return }
                acceptedFingerprint = fingerprint
                attempt = 0
                lastError = nil
                lastTaskCount = count
                let now = Date()
                lastSuccess = now
                UserDefaults.standard.set(now, forKey: Self.lastSuccessKey)
                hubSyncLog.notice("snapshot: \(count, privacy: .public) tasks sent (\(body.count, privacy: .public) bytes)")
            } catch let error as VaultHubClientError {
                guard gen == generation else { return }
                handleFailure(error)
            } catch {
                guard gen == generation else { return }
                handleFailure(.network(error.localizedDescription))
            }
            guard gen == generation else { return }
            isSending = false
            if sendRequestedWhileSending {
                sendRequestedWhileSending = false
                // Not over a scheduled retry: that one sends the latest state after the wait.
                if !blockedUntilTokenChange && !waitingForHeartbeat && retryTimer == nil { send(force: false) }
            }
        }
    }

    private func handleFailure(_ error: VaultHubClientError) {
        attempt += 1
        switch SnapshotSendPolicy.decide(error, attempt: attempt) {
        case .retry(let delay):
            lastError = error.displayMessage + " · nouvel essai automatique."
            let wait = delay + Double.random(in: 0...1)
            retryTimer?.invalidate()
            retryTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.retryTimer = nil
                    self?.send(force: true)
                }
            }
        case .waitForTokenChange(let message):
            blockedUntilTokenChange = true
            lastError = "\(message) Change le jeton dans Réglages > steelmountain."
        case .waitForHeartbeat(let message):
            waitingForHeartbeat = true
            lastError = message
        case .waitForChange(let message):
            lastError = message
        }
        hubSyncLog.error("snapshot failed: \(error.displayMessage, privacy: .public)")
    }

    /// Reads only through the app's own main context: the same store and the same objects
    /// the views and the MCP server use.
    private func buildSnapshot() throws -> [String: Any] {
        let context = taskStore.modelContext
        let tasks = try context.fetch(FetchDescriptor<PraxisTask>())
        let sessions = try context.fetch(FetchDescriptor<FocusSession>())
        let vaultRoot = HubSyncCoordinator.vaultRoot
        let inbox = HubInboxStore.load()
        let exportContext = HubSnapshotExporter.Context(
            coursesFolder: VaultSettings.root.standardizedFileURL.lastPathComponent,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
            generatedAt: Date(),
            hubOps: inbox.opResults,
            duplicates: inbox.duplicates,
            fileSize: { path in
                let attributes = try? FileManager.default.attributesOfItem(atPath: vaultRoot.appendingPathComponent(path).path)
                return (attributes?[.size] as? NSNumber)?.int64Value
            }
        )
        return HubSnapshotExporter.snapshot(tasks: tasks, focusSessions: sessions, context: exportContext)
    }
}
