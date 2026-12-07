import SwiftUI
import SwiftData
import AppKit

struct MenuBarContentView: View {
    @EnvironmentObject private var session: AppSessionStore
    @EnvironmentObject private var transcription: LiveTranscriptionCoordinator
    @Environment(\.openWindow) private var openWindow

    @Query(filter: #Predicate<PraxisTask> { $0.needsReview && !$0.isDone && !$0.isRejected && $0.deletedAt == nil })
    private var needsReviewTasks: [PraxisTask]
    /// Not filtered on `dueDate != nil` any more: a task whose only date sits on a subtask
    /// milestone has none of its own, and would have been invisible here.
    @Query(filter: #Predicate<PraxisTask> { !$0.isDone && !$0.isRejected && $0.deletedAt == nil })
    private var upcomingDueTasks: [PraxisTask]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image("MenuBarIcon")
                    .renderingMode(.template)
                    .foregroundStyle(Color.praxisAccent)
                Text("Praxis")
                    .font(.headline)
            }

            Text(statusLabel)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if !contextLine.isEmpty {
                Text(contextLine)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            if !session.lastTranscriptSnippet.isEmpty {
                Text(session.lastTranscriptSnippet)
                    .font(.caption)
                    .lineLimit(2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            HStack(spacing: 8) {
                Button(session.recordingState == .idle ? "Démarrer" : "Arrêter") {
                    if session.recordingState == .idle {
                        Task {
                            guard let outputURL = await session.beginRecordingSession() else { return }
                            // Nothing is being recorded if this fails: stop the clock rather
                            // than let it run over an empty session.
                            guard await transcription.start(outputURL: outputURL) else {
                                session.stopRecording()
                                return
                            }
                        }
                    } else {
                        session.stopRecording()
                        Task { await transcription.stop() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.praxisAccent)
                .disabled((!transcription.isReady && session.recordingState == .idle) || transcription.isStarting)

                Button(session.recordingState == .paused ? "Reprendre" : "Pause") {
                    if session.recordingState == .paused {
                        session.resumeRecording()
                        transcription.resume()
                    } else {
                        session.pauseRecording()
                        transcription.pause()
                    }
                }
                .buttonStyle(.bordered)
                .disabled(session.recordingState == .idle || transcription.isStarting)
            }

            Divider()

            Button {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Text("Ouvrir Praxis")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)

            Button("Quitter Praxis") {
                NSApp.terminate(nil)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .font(.caption)
        }
        .padding(12)
        .frame(width: 260)
    }

    private var statusLabel: String {
        switch session.recordingState {
        case .idle: return "Prêt"
        case .recording: return "Enregistrement en cours (\(formattedElapsed))"
        case .paused: return "En pause (\(formattedElapsed))"
        case .transcribing: return "Transcription…"
        }
    }

    private var formattedElapsed: String {
        let total = Int(session.elapsedSeconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    /// "N rendus < 5 jours · M à trier" — the "qui presse" context the design handoff
    /// asks for, without growing the popover's fixed 260px width.
    private var contextLine: String {
        let cutoff = Calendar.current.date(byAdding: .day, value: 5, to: Date()) ?? Date()
        let pressingCount = upcomingDueTasks.filter { ($0.effectiveDueDate ?? .distantFuture) <= cutoff }.count

        var parts: [String] = []
        if pressingCount > 0 {
            parts.append("\(pressingCount) tâche\(pressingCount > 1 ? "s" : "") < 5 jours")
        }
        if !needsReviewTasks.isEmpty {
            parts.append("\(needsReviewTasks.count) à trier")
        }
        return parts.joined(separator: " · ")
    }
}
