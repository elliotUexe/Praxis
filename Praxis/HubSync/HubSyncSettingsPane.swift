import SwiftUI

/// Réglages > steelmountain: the hub connection (URL, Keychain token) shared by the vault
/// sync and the task snapshot, then one section for each.
struct HubSyncSettingsPane: View {
    @EnvironmentObject private var hubSync: HubSyncCoordinator
    @EnvironmentObject private var taskSnapshot: TaskSnapshotCoordinator

    @State private var enabled = HubSyncCoordinator.isEnabled
    @State private var tasksEnabled = TaskSnapshotCoordinator.isEnabled
    @State private var urlText = HubSyncCoordinator.hubURLString
    @State private var tokenDraft = ""
    @State private var hasToken = (KeychainStore.get(HubSyncCoordinator.tokenKeychainKey)?.isEmpty == false)

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 10) {
            Text("Connexion").font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text("Adresse du hub").font(.caption).foregroundStyle(.secondary)
                HStack {
                    TextField(HubSyncCoordinator.defaultURL, text: $urlText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(saveURL)
                    Button("Appliquer", action: saveURL)
                        .controlSize(.small)
                        .disabled(urlText == HubSyncCoordinator.hubURLString)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Jeton").font(.caption).foregroundStyle(.secondary)
                HStack {
                    SecureField(hasToken ? "Enregistré dans le Trousseau" : "Coller le jeton", text: $tokenDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(saveToken)
                    Button("Enregistrer", action: saveToken)
                        .controlSize(.small)
                        .disabled(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if hasToken {
                        Button("Effacer") {
                            KeychainStore.delete(HubSyncCoordinator.tokenKeychainKey)
                            hasToken = false
                            hubSync.stop()
                            taskSnapshot.stop()
                        }
                        .controlSize(.small)
                    }
                }
            }

            Divider()

            tasksSection

            Divider()

            Text("Synchro du vault").font(.headline)
            Toggle("Envoyer le dossier \(HubSyncPaths.syncedFolder)", isOn: $enabled)
                .onChange(of: enabled) {
                    HubSyncCoordinator.isEnabled = enabled
                    if enabled { hubSync.restart() } else { hubSync.stop() }
                }
            Text("Envoie le dossier \(HubSyncPaths.syncedFolder) du vault vers le hub et le garde à jour. Sens unique : Praxis ne modifie jamais le vault.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            statusBlock

            HStack {
                Button("Synchroniser maintenant") { hubSync.syncNow() }
                    .disabled(!enabled || !hasToken)
                Spacer()
            }

            if !hubSync.fileErrors.isEmpty {
                Text("En erreur (\(hubSync.fileErrors.count))").font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(hubSync.fileErrors) { error in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(error.path)
                                    .font(.caption2.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(error.message)
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
                .padding(6)
                .background(Color.gray.opacity(0.08))
                .cornerRadius(6)
            }

            Spacer(minLength: 0)
        }
        .padding(.trailing, 8)
        }
    }

    private var tasksSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tâches").font(.headline)
            Toggle("Envoyer mes tâches", isOn: $tasksEnabled)
                .onChange(of: tasksEnabled) {
                    TaskSnapshotCoordinator.isEnabled = tasksEnabled
                    if tasksEnabled { taskSnapshot.restart() } else { taskSnapshot.stop() }
                }
            Text("Toutes les tâches, archivées comprises, partent vers steelmountain 10 s après chaque changement, au lancement et toutes les heures. Le hub les lit sans jamais les modifier.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Circle()
                    .fill(taskSnapshot.lastError != nil ? Color.orange : (taskSnapshot.isRunning ? Color.green : Color.secondary))
                    .frame(width: 7, height: 7)
                Text(tasksStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let error = taskSnapshot.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Synchroniser maintenant") { taskSnapshot.syncNow() }
                .disabled(!tasksEnabled || !hasToken)
        }
    }

    private var tasksStatusText: String {
        guard taskSnapshot.isRunning else { return "Arrêté" }
        if taskSnapshot.isSending { return "Envoi…" }
        guard let date = taskSnapshot.lastSuccess else { return "Jamais envoyé" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        let count = taskSnapshot.lastTaskCount.map { " (\($0) tâches)" } ?? ""
        return "Dernier envoi réussi : \(formatter.string(from: date))\(count)"
    }

    private var statusBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(lastSyncText)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            if let error = hubSync.globalError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var statusText: String {
        guard hubSync.isRunning else { return "Arrêtée" }
        if hubSync.isOffline { return "Hors réseau · \(hubSync.pendingCount) en attente" }
        if let until = hubSync.throttledUntil {
            let time = until.formatted(date: .omitted, time: .standard)
            return "Le hub limite le débit : reprise à \(time) · \(hubSync.pendingCount) en attente"
        }
        if hubSync.pendingCount > 0 {
            return "\(hubSync.pendingCount) en attente · \(hubSync.inFlightCount) en cours d'envoi"
        }
        return hubSync.isSyncing ? "Vérification…" : "À jour"
    }

    private var statusColor: Color {
        guard hubSync.isRunning else { return .secondary }
        if hubSync.globalError != nil || hubSync.isOffline { return .orange }
        return hubSync.pendingCount > 0 || hubSync.isSyncing ? .praxisAccent : .green
    }

    private var lastSyncText: String {
        guard let date = hubSync.lastSync else { return "Jamais synchronisé" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return "Dernière synchro complète : \(formatter.string(from: date))"
    }

    private func saveURL() {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        HubSyncCoordinator.hubURLString = trimmed
        urlText = trimmed
        if enabled { hubSync.restart() }
        if tasksEnabled { taskSnapshot.restart() }
    }

    private func saveToken() {
        let trimmed = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        KeychainStore.set(trimmed, forKey: HubSyncCoordinator.tokenKeychainKey)
        tokenDraft = ""
        hasToken = true
        if enabled { hubSync.restart() }
        if tasksEnabled { taskSnapshot.restart() }
    }
}

/// Small sync glyph in the sidebar footer, only while the sync is on.
struct HubSyncStatusBadge: View {
    @EnvironmentObject private var hubSync: HubSyncCoordinator

    var body: some View {
        if hubSync.isRunning {
            Image(systemName: hubSync.globalError != nil || !hubSync.fileErrors.isEmpty
                  ? "exclamationmark.arrow.triangle.2.circlepath"
                  : "arrow.triangle.2.circlepath")
                .font(.caption)
                .foregroundStyle(color)
                .help(help)
        }
    }

    private var color: Color {
        if hubSync.globalError != nil || hubSync.isOffline { return .orange }
        return hubSync.pendingCount > 0 || hubSync.isSyncing ? .praxisAccent : .secondary
    }

    private var help: String {
        if let error = hubSync.globalError { return "Synchro hub : \(error)" }
        if hubSync.pendingCount > 0 { return "Synchro hub : \(hubSync.pendingCount) en attente" }
        if !hubSync.fileErrors.isEmpty { return "Synchro hub : \(hubSync.fileErrors.count) fichier(s) en erreur" }
        return "Synchro hub : à jour"
    }
}
