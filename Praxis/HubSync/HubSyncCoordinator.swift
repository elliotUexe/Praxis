import Foundation
import Network
import Combine
import OSLog

let hubSyncLog = Logger(subsystem: "com.pierretranchand.Praxis", category: "hubsync")

/// « Synchro hub »: one-way copy of `<vault>/01_IMT` to the hub, the vault staying the
/// source of truth.
///
/// Everything goes through one reconciliation pass: walk the folder (hashes cached by path +
/// size + mtime), read the manifest, diff, then moves, trash and uploads. The FSEvents
/// watcher, the hourly timer, the network coming back and the « Synchroniser maintenant »
/// button all just ask for a pass. A file written less than 30 s ago is left for the next
/// pass, which gives the per-file 30 s quiet rule without tracking files one by one.
@MainActor
final class HubSyncCoordinator: ObservableObject {
    static let enabledKey = "hubSyncEnabled"
    static let urlKey = "hubSyncURL"
    static let tokenKeychainKey = "hub_sync_token"
    static let defaultURL = "http://fsociety:8130"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var hubURLString: String {
        get { UserDefaults.standard.string(forKey: urlKey) ?? defaultURL }
        set { UserDefaults.standard.set(newValue, forKey: urlKey) }
    }

    struct FileError: Identifiable, Equatable {
        var path: String
        var message: String
        var id: String { "\(path)|\(message)" }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var isSyncing = false
    @Published private(set) var lastSync: Date?
    @Published private(set) var pendingCount = 0
    @Published private(set) var inFlightCount = 0
    @Published private(set) var fileErrors: [FileError] = []
    /// Blocks the whole sync (token, unreachable hub, scope): shown above the list.
    @Published private(set) var globalError: String?
    @Published private(set) var isOffline = false
    /// The hub asked to slow down: uploads resume at this time, one at a time.
    @Published private(set) var throttledUntil: Date?

    /// A recording, its stop, or an import transcription is running: `Transcriptions/`
    /// files wait. Fed by `bind(session:importer:)`, independent of any window.
    private(set) var transcriptionBusy = false {
        didSet {
            guard oldValue != transcriptionBusy else { return }
            if transcriptionBusy { return }
            // The transcript was just finalised; let it settle the quiet period, then send.
            schedulePass(after: HubSyncScanner.quietPeriod + 5)
            pump()
        }
    }
    private var bindings: Set<AnyCancellable> = []

    func bind(session: AppSessionStore, importer: ImportTranscriptionCoordinator) {
        bindings = []
        session.$recordingState
            .combineLatest(importer.$isTranscribing)
            .map { state, importing in state != .idle || importing }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] busy in
                MainActor.assumeIsolated { self?.transcriptionBusy = busy }
            }
            .store(in: &bindings)
    }

    private var queue = HubSyncQueue()
    private var hashCache: [String: HubHashCacheEntry] = [:]
    private var creationDates: [String: Date] = [:]
    private var tooLarge: [String] = []
    private var hubConfig: HubVaultConfig?
    private var lastSnapshot: [String: HubLocalFileState]?
    private var lastPassSucceeded = false
    /// An upload landed since the last manifest read: the hub changed, the next pass must
    /// look at it again even if the disk did not move.
    private var hubChangedSinceManifest = false
    /// Uploads completed while a pass awaited the network: not re-queued from its stale plan.
    private var completedDuringPass: [String: String] = [:]
    private var trashBlocked = false
    /// Bumped by `stop()`: a pass or upload started under an older generation drops its result.
    private var generation = 0

    private var client: VaultHubClient?
    private var watcher: VaultWatcher?
    private var pathMonitor: NWPathMonitor?
    private var networkWasSatisfied = true
    private var hourlyTimer: Timer?
    private var passTimer: Timer?
    private var passTimerFire: Date?
    private var wakeTimer: Timer?
    private var passRunning = false
    private var passRequested = false
    private var forceRequested = false
    private var passFailures = 0
    private var persistScheduled = false

    // MARK: - Paths

    /// The vault is the parent of the course root setting (`~/Documents/Obsidian/01_IMT`).
    static var vaultRoot: URL { VaultSettings.root.standardizedFileURL.deletingLastPathComponent() }

    /// Nonisolated: a plain path, read by the inbox's state store outside the main actor.
    nonisolated static var stateFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Praxis", isDirectory: true)
            .appendingPathComponent("HubSync", isDirectory: true)
    }
    private static var queueFile: URL { stateFolder.appendingPathComponent("queue.json") }
    private static var cacheFile: URL { stateFolder.appendingPathComponent("hashes.json") }
    private static var metaFile: URL { stateFolder.appendingPathComponent("state.json") }

    private struct Meta: Codable { var lastSync: Date? }

    // MARK: - Lifecycle

    func start() {
        guard Self.isEnabled, !isRunning else { return }
        guard let token = KeychainStore.get(Self.tokenKeychainKey), !token.isEmpty else {
            globalError = "Aucun jeton : colle-le dans Réglages > Hub."
            return
        }
        guard let base = URL(string: Self.hubURLString.trimmingCharacters(in: .whitespaces)),
              base.scheme == "http" || base.scheme == "https" else {
            globalError = "URL du hub invalide."
            return
        }
        generation += 1
        client = VaultHubClient(baseURL: base, token: token, session: VaultHubClient.makeSession())
        loadState()
        isRunning = true
        globalError = nil

        let watcher = VaultWatcher { [weak self] in
            MainActor.assumeIsolated { self?.schedulePass(after: HubSyncScanner.quietPeriod) }
        }
        watcher.start(watching: Self.vaultRoot.appendingPathComponent(HubSyncPaths.syncedFolder))
        self.watcher = watcher

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(satisfied: satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "praxis.hubsync.network"))
        pathMonitor = monitor

        hourlyTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestPass(force: true) }
        }
        hubSyncLog.info("hub sync started")
        requestPass(force: true)
    }

    func stop() {
        generation += 1
        client?.session.invalidateAndCancel()
        passRunning = false
        watcher?.stop()
        watcher = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        hourlyTimer?.invalidate(); hourlyTimer = nil
        passTimer?.invalidate(); passTimer = nil; passTimerFire = nil
        wakeTimer?.invalidate(); wakeTimer = nil
        client = nil
        isRunning = false
        isSyncing = false
        persistNow()
        hubSyncLog.info("hub sync stopped")
    }

    /// Settings changed (URL, token, switch).
    func restart() {
        stop()
        // A new token or URL: refusals from the old setup are void, and so is its config.
        queue.clearFrozen()
        hubConfig = nil
        lastSnapshot = nil
        lastPassSucceeded = false
        globalError = nil
        start()
    }

    func syncNow() {
        if !isRunning { start() } else { requestPass(force: true) }
    }

    // MARK: - Scheduling

    private func networkChanged(satisfied: Bool) {
        isOffline = !satisfied
        defer { networkWasSatisfied = satisfied }
        guard satisfied, !networkWasSatisfied else { return }
        hubSyncLog.info("network back, resuming")
        queue.networkReturned(now: Date())
        passFailures = 0
        requestPass(force: true)
    }

    /// Coalesces watcher events: one pass at most `delay` from now.
    private func schedulePass(after delay: TimeInterval, force: Bool = false) {
        guard isRunning else { return }
        if force { forceRequested = true }
        let fire = Date().addingTimeInterval(delay)
        if let existing = passTimerFire, existing <= fire { return }
        passTimer?.invalidate()
        passTimerFire = fire
        passTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.passTimerFire = nil
                self.requestPass(force: false)
            }
        }
    }

    private func requestPass(force: Bool) {
        guard isRunning else { return }
        if force { forceRequested = true }
        if passRunning { passRequested = true; return }
        Task { await runPass() }
    }

    // MARK: - Reconciliation

    private func runPass() async {
        guard isRunning, let client, !passRunning else { return }
        // The hub asked to wait: the reconciliation waits with the uploads.
        if let paused = queue.pausedUntil, paused > Date() {
            schedulePass(after: paused.timeIntervalSinceNow + 1, force: forceRequested)
            return
        }
        let gen = generation
        passRunning = true
        isSyncing = true
        completedDuringPass = [:]
        let force = forceRequested
        forceRequested = false
        defer {
            if gen == generation { passRunning = false }
            isSyncing = inFlightCount > 0
            refreshPublished()
            schedulePersist()
            if passRequested {
                passRequested = false
                requestPass(force: false)
            }
        }

        do {
            // The config is read at the first pass and on every forced one; it also gives
            // the scope the scan needs.
            if hubConfig == nil || force {
                let fetched = try await client.config()
                guard gen == generation else { return }
                hubConfig = fetched
            }
            guard let config = hubConfig else { return }

            let roots = config.normalizedRoots
            guard HubSyncPaths.isUnderRoots(HubSyncPaths.syncedFolder + "/x", roots: roots)
                    || roots.contains(where: { $0.hasPrefix(HubSyncPaths.syncedFolder + "/") }) else {
                globalError = "Le hub n'accepte pas le dossier \(HubSyncPaths.syncedFolder) (roots : \(roots.joined(separator: ", ")))."
                return
            }

            let vaultRoot = Self.vaultRoot
            var isDir: ObjCBool = false
            let syncedURL = vaultRoot.appendingPathComponent(HubSyncPaths.syncedFolder)
            guard FileManager.default.fileExists(atPath: syncedURL.path, isDirectory: &isDir), isDir.boolValue else {
                // A vault that is not there must never read as « everything was deleted ».
                globalError = "Dossier \(syncedURL.path) introuvable : synchro suspendue."
                return
            }

            let scanner = HubSyncScanner(
                vaultRoot: vaultRoot,
                extensions: config.normalizedExtensions,
                roots: roots,
                maxUploadBytes: config.maxUploadBytes,
                holdTranscriptions: transcriptionBusy
            )
            let previousCache = hashCache
            let result = await Task.detached(priority: .utility) {
                scanner.scan(previousCache: previousCache)
            }.value
            guard gen == generation else { return }
            hashCache = result.cache
            creationDates = result.creationDates
            tooLarge = result.tooLarge
            if result.hasRecentlyWritten { schedulePass(after: HubSyncScanner.quietPeriod) }

            // Nothing moved on disk and the last pass went through: no need to bother the hub.
            if !force, lastPassSucceeded, !hubChangedSinceManifest, !trashBlocked, lastSnapshot == result.local {
                pump()
                return
            }

            hubChangedSinceManifest = false
            let manifest = try await client.manifest()
            guard gen == generation else { return }
            let owns: (String) -> Bool = { path in
                HubSyncPaths.isEligible(path, extensions: config.normalizedExtensions, roots: roots)
            }
            let plan = HubSyncDiff.plan(
                local: result.local,
                manifest: manifest.files,
                owns: owns,
                frozen: queue.frozenPathsToSha
            )

            let activeOwned = manifest.files.filter { !$0.isDeleted && owns(HubSyncPaths.nfc($0.path)) }.count
            var trashes = plan.trashes
            var moves = plan.moves
            trashBlocked = false
            globalError = nil
            if !result.complete {
                // Part of the tree was unreadable: absence proves nothing this time.
                globalError = "Une partie de \(HubSyncPaths.syncedFolder) n'a pas pu être lue : aucune suppression ni déplacement ce passage."
                trashes = []
                moves = []
                trashBlocked = true
                schedulePass(after: 300, force: true)
            } else if HubSyncDiff.isSuspiciousMassTrash(trashCount: trashes.count, activeOwnedCount: activeOwned) {
                globalError = "Mise en corbeille de \(trashes.count) fichiers sur \(activeOwned) bloquée : vérifie le dossier du vault."
                hubSyncLog.error("mass trash refused: \(trashes.count, privacy: .public)/\(activeOwned, privacy: .public)")
                trashes = []
                trashBlocked = true
            } else if !trashes.isEmpty,
                      HubSyncDiff.shouldPostponeTrash(local: result.local, manifest: manifest.files,
                                                      ignoring: Set(result.tooLarge)) {
                // Maybe the other half of a move still settling: trash on a later pass.
                trashes = []
                trashBlocked = true
                schedulePass(after: HubSyncScanner.quietPeriod + 5)
            }

            let shaOf: (String) -> String? = { path in
                if case .hashed(let sha) = result.local[path] { return sha }
                return nil
            }

            // Moves first: they save the hub a full reprocessing.
            for batch in moves.chunked(into: 500) {
                let response = try await client.moves(batch)
                guard gen == generation else { return }
                for (index, item) in response.results.enumerated() {
                    // Only ever act on a move we asked for, whatever paths the hub echoes.
                    let move: HubMove?
                    if let from = item.from, let match = batch.first(where: { HubSyncPaths.nfc($0.from) == HubSyncPaths.nfc(from) }) {
                        move = match
                    } else {
                        move = index < batch.count ? batch[index] : nil
                    }
                    guard let move else { continue }
                    switch item.status {
                    case "moved":
                        break
                    case "conflict":
                        if let sha = shaOf(HubSyncPaths.nfc(move.to)) { queue.enqueue(path: HubSyncPaths.nfc(move.to), sha256: sha) }
                        trashes.append(HubSyncPaths.nfc(move.from))
                    default: // unknown: send it
                        if let sha = shaOf(HubSyncPaths.nfc(move.to)) { queue.enqueue(path: HubSyncPaths.nfc(move.to), sha256: sha) }
                    }
                }
            }

            for batch in trashes.chunked(into: 2000) {
                _ = try await client.trash(batch)
                guard gen == generation else { return }
            }

            for path in plan.puts {
                guard let sha = shaOf(path), completedDuringPass[path] != sha else { continue }
                queue.enqueue(path: path, sha256: sha)
            }

            // Jobs whose file is gone, unstable or changed since: dropped, the next pass
            // re-queues what still needs it.
            for job in queue.jobs where !queue.inFlight.contains(job.path) {
                if shaOf(job.path) != job.sha256 { queue.drop(path: job.path) }
            }
            queue.forgetFrozen(keeping: Set(result.local.keys))

            lastSnapshot = result.local
            lastPassSucceeded = true
            passFailures = 0
            if queue.pendingCount == 0 && !trashBlocked { lastSync = Date() }
            hubSyncLog.notice("pass: \(plan.puts.count, privacy: .public) puts, \(moves.count, privacy: .public) moves, \(trashes.count, privacy: .public) trashed")
            pump()
        } catch let error as VaultHubClientError {
            guard gen == generation else { return }
            handlePassFailure(error)
        } catch {
            guard gen == generation else { return }
            handlePassFailure(.network(error.localizedDescription))
        }
    }

    private func handlePassFailure(_ error: VaultHubClientError) {
        lastPassSucceeded = false
        globalError = error.displayMessage
        hubSyncLog.error("pass failed: \(error.displayMessage, privacy: .public)")
        let now = Date()
        if error.isSetupFailure {
            // A bad token or URL: uploads stop too; a new token or URL restarts everything.
            queue.pause(until: now.addingTimeInterval(HubSyncQueue.setupPause), rateLimited: false)
            return
        }
        passFailures += 1
        var delay = HubSyncQueue.backoff(attempts: passFailures) + Self.jitter()
        if case .http(429, _, let retryAfter) = error {
            // The quota is per token: the uploads wait with the reconciliation.
            delay = (retryAfter ?? delay) + Self.jitter()
            queue.pause(until: now.addingTimeInterval(delay))
            stats.rateLimited += 1
            throttledUntil = queue.pausedUntil
        }
        schedulePass(after: delay, force: true)
    }

    /// 0–1 s added to every wait so a pause never ends on the same tick for all requests.
    private static func jitter() -> TimeInterval { Double.random(in: 0...1) }

    // MARK: - Uploads

    private func pump() {
        guard isRunning else { return }
        let now = Date()
        let busy = transcriptionBusy
        while let job = queue.takeNext(now: now, holding: { busy && HubSyncPaths.isTranscriptionArtifact($0) }) {
            Task { await upload(job) }
        }
        inFlightCount = queue.inFlight.count
        isSyncing = inFlightCount > 0 || passRunning
        if let until = throttledUntil, until <= now { throttledUntil = nil }
        scheduleWake()
        refreshPublished()
        logSummaryIfDue(now: now)
    }

    private func scheduleWake() {
        wakeTimer?.invalidate()
        wakeTimer = nil
        guard let next = queue.nextWake(now: Date()) else { return }
        // Starts are paced every 60 ms; never a tighter loop than that.
        wakeTimer = Timer.scheduledTimer(withTimeInterval: max(HubSyncQueue.minStartInterval, next.timeIntervalSinceNow), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.pump() }
        }
    }

    private func upload(_ job: HubUploadJob) async {
        let gen = generation
        guard let client else { queue.release(path: job.path); return }
        let fileURL = Self.vaultRoot.appendingPathComponent(job.path)
        guard FileManager.default.isReadableFile(atPath: fileURL.path) else {
            queue.drop(path: job.path)
            afterUpload()
            return
        }
        do {
            let response = try await client.put(
                fileURL: fileURL, path: job.path, sha256: job.sha256,
                capturedAt: creationDates[job.path]
            )
            queue.record(.sent, for: job, now: Date())
            hubChangedSinceManifest = true
            if passRunning { completedDuringPass[job.path] = job.sha256 }
            if response?.action == "unchanged" { stats.unchanged += 1 } else { stats.sent += 1 }
        } catch let error as VaultHubClientError {
            if gen == generation { await handleUploadFailure(job, error) } else { queue.release(path: job.path) }
        } catch {
            if gen == generation {
                await handleUploadFailure(job, .network(error.localizedDescription))
            } else {
                queue.release(path: job.path)
            }
        }
        afterUpload()
    }

    private func handleUploadFailure(_ job: HubUploadJob, _ error: VaultHubClientError) async {
        let now = Date()
        if error.isSetupFailure {
            queue.release(path: job.path)
            queue.pause(until: now.addingTimeInterval(HubSyncQueue.setupPause), rateLimited: false)
            globalError = error.displayMessage
            lastPassSucceeded = false
            hubSyncLog.error("put refused by setup: \(error.displayMessage, privacy: .public)")
        } else if case .http(422, _, _) = error, await hasChangedSince(job) {
            // The file moved on between hashing and sending: not an error, the next pass
            // picks up the new content after its quiet period.
            queue.drop(path: job.path)
            schedulePass(after: HubSyncScanner.quietPeriod)
        } else {
            let outcome = HubUploadOutcome.from(error)
            queue.record(outcome, for: job, now: now, jitter: Self.jitter())
            switch outcome {
            case .rateLimited: stats.rateLimited += 1
            case .transient: stats.transient += 1
            case .refused:
                stats.refused += 1
                hubSyncLog.error("put refused: \(error.displayMessage, privacy: .public)")
            case .sent: break
            }
        }
        throttledUntil = queue.pausedUntil.flatMap { $0 > Date() ? $0 : nil }
    }

    // MARK: - Journal

    /// Counters since the last summary: one log line a minute at most, never one per 429.
    private struct Stats: Equatable {
        var sent = 0, unchanged = 0, rateLimited = 0, transient = 0, refused = 0
        var isEmpty: Bool { self == Stats() }
    }
    private var stats = Stats()
    private var lastSummary = Date.distantPast

    private func logSummaryIfDue(now: Date, force: Bool = false) {
        guard !stats.isEmpty else { return }
        let drained = queue.pendingCount == 0 && queue.inFlight.isEmpty
        guard force || drained || now.timeIntervalSince(lastSummary) >= 60 else { return }
        let s = stats
        hubSyncLog.notice("""
            synchro : \(s.sent, privacy: .public) envoyés, \(s.unchanged, privacy: .public) inchangés, \
            \(self.queue.pendingCount, privacy: .public) en attente, \(s.refused, privacy: .public) refusés, \
            \(self.queue.retryNextCycle.count, privacy: .public) à renvoyer, \(s.rateLimited, privacy: .public) × 429, \
            \(s.transient, privacy: .public) erreurs réseau/5xx
            """)
        stats = Stats()
        lastSummary = now
    }

    /// Off the main thread: a 2 GB recording takes seconds to hash.
    private func hasChangedSince(_ job: HubUploadJob) async -> Bool {
        let url = Self.vaultRoot.appendingPathComponent(job.path)
        let sha = await Task.detached(priority: .utility) { HubSyncScanner.sha256(of: url) }.value
        return sha != job.sha256
    }

    private func afterUpload() {
        if queue.pendingCount == 0 && queue.inFlight.isEmpty && lastPassSucceeded && !trashBlocked { lastSync = Date() }
        schedulePersist()
        pump()
    }

    // MARK: - Published state

    private func refreshPublished() {
        pendingCount = queue.pendingCount
        inFlightCount = queue.inFlight.count
        var errors = queue.frozen.map { FileError(path: $0.key, message: $0.value.message) }
        errors += queue.jobs.compactMap { job in
            guard job.attempts > 0, let message = job.lastError else { return nil }
            return FileError(path: job.path, message: "\(message) (essai \(job.attempts)/\(HubSyncQueue.maxAttempts), nouvel essai automatique)")
        }
        errors += queue.retryNextCycle.map { path, message in
            FileError(path: path, message: "\(message) · \(HubSyncQueue.maxAttempts) échecs : à renvoyer au prochain cycle.")
        }
        let limit = hubConfig.map { ByteCountFormatter.string(fromByteCount: $0.maxUploadBytes, countStyle: .file) } ?? "la limite"
        errors += tooLarge.map { FileError(path: $0, message: "Plus gros que \(limit) : non envoyé.") }
        let sorted = errors.sorted { $0.path < $1.path }
        if sorted != fileErrors { fileErrors = sorted }
    }

    // MARK: - Persistence (Application Support, never the vault)

    private func loadState() {
        let decoder = JSONDecoder()
        if let data = try? Data(contentsOf: Self.queueFile), let q = try? decoder.decode(HubSyncQueue.self, from: data) {
            queue = q
            queue.clearTransientErrors()
        }
        if let data = try? Data(contentsOf: Self.cacheFile),
           let c = try? decoder.decode([String: HubHashCacheEntry].self, from: data) {
            hashCache = c
        }
        if let data = try? Data(contentsOf: Self.metaFile), let m = try? decoder.decode(Meta.self, from: data) {
            lastSync = m.lastSync
        }
        refreshPublished()
    }

    /// At most one write every few seconds while uploads finish in bursts.
    private func schedulePersist() {
        guard !persistScheduled else { return }
        persistScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self?.persistScheduled = false
            self?.persistNow()
        }
    }

    private func persistNow() {
        let encoder = JSONEncoder()
        let queue = self.queue
        let cache = self.hashCache
        let meta = Meta(lastSync: lastSync)
        do {
            try FileManager.default.createDirectory(at: Self.stateFolder, withIntermediateDirectories: true)
            try encoder.encode(queue).write(to: Self.queueFile, options: .atomic)
            try encoder.encode(cache).write(to: Self.cacheFile, options: .atomic)
            try encoder.encode(meta).write(to: Self.metaFile, options: .atomic)
        } catch {
            hubSyncLog.error("persist failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
