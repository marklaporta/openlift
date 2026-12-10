import SwiftData
import SwiftUI

/// The app's only settings screen. Kept minimal.
struct OpenLiftSettingsView: View {
    @Query private var sessions: [Session]
    @Query private var adaptiveSessions: [AdaptiveWorkoutSession]
    @Query private var setEntries: [SetEntry]
    @Query private var adaptiveSetEntries: [AdaptiveSetEntry]

    private var completedDates: [Date] {
        sessions.filter { $0.status == .completed }.compactMap(\.finishedAt)
            + adaptiveSessions.filter { $0.status == .completed }.compactMap(\.finishedAt)
    }

    private var loggedSetCount: Int {
        let fixedIds = Set(sessions.filter { $0.status == .completed }.map(\.id))
        let adaptiveIds = Set(adaptiveSessions.filter { $0.status == .completed }.map(\.id))
        return setEntries.filter { $0.isLocked && $0.reps > 0 && fixedIds.contains($0.sessionId) }.count
            + adaptiveSetEntries.filter { $0.isLocked && $0.reps > 0 && adaptiveIds.contains($0.adaptiveSessionId) }.count
    }

    var body: some View {
        NavigationStack {
            List {
                let dates = completedDates
                if !dates.isEmpty {
                    let consistency = TrainingConsistency.make(completedDates: dates)
                    Section("Your training") {
                        VStack(spacing: 12) {
                            HStack(spacing: 10) {
                                StatTile(value: "\(dates.count)", label: "Workouts")
                                StatTile(value: loggedSetCount.formatted(), label: "Sets")
                                StatTile(
                                    value: "\(consistency.weekStreak)",
                                    label: "Week streak",
                                    color: Theme.caution,
                                    systemImage: "flame.fill"
                                )
                            }
                            WeekStrip(consistency: consistency)
                            if let first = dates.min() {
                                Text("Training since \(first.formatted(.dateTime.month(.wide).year()))")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    }
                }
                Section {
                    NavigationLink {
                        AppleHealthSettingsView()
                    } label: {
                        Label("Apple Health", systemImage: "heart.text.square")
                    }
                    .accessibilityIdentifier("settings.appleHealth")
                }
            }
            .navigationTitle("Settings")
        }
    }
}

/// Opt-in toggle and backfill for saving workouts to Apple Health.
/// No networking and no writes to SwiftData.
struct AppleHealthSettingsView: View {
    @Environment(\.modelContext) private var modelContext

    let sync: AppleHealthSync

    @State private var isOn: Bool
    @State private var isUpdatingToggle = false
    @State private var isBackfillRunning = false
    @State private var progressText: String?
    @State private var lastReport: AppleHealthBackfillReport?
    @State private var message: String?
    @State private var backfillTask: Task<Void, Never>?

    init(sync: AppleHealthSync = .shared) {
        self.sync = sync
        _isOn = State(initialValue: sync.settings.isEnabled)
    }

    var body: some View {
        List {
            Section {
                if !HealthKitWorkoutWriter.isAvailable {
                    Text("Apple Health isn't available on this device.")
                        .foregroundStyle(.secondary)
                }
                Toggle("Save workouts to Apple Health", isOn: toggleBinding)
                    .disabled(!HealthKitWorkoutWriter.isAvailable || isUpdatingToggle)
                    .accessibilityIdentifier("appleHealth.toggle")
                if let message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Finished sessions from the Workout tab are saved as Traditional Strength Training workouts. Each one runs from when you started (or your first completed set) to when you tapped Finish. Sessions logged afterwards in the Log tab aren't sent, because OpenLift doesn't know when they started or ended. OpenLift writes no calories, heart rate or other estimates.")
                    Text("Turning this off stops new writes. Workouts already saved stay in Apple Health; you can delete them in the Health app under Sharing > Apps > OpenLift.")
                }
            }

            Section {
                Button("Backfill past sessions") {
                    startBackfill()
                }
                .disabled(!isOn || isBackfillRunning || isUpdatingToggle)
                .accessibilityIdentifier("appleHealth.backfill")
                if isBackfillRunning {
                    HStack(spacing: 8) {
                        ProgressView()
                        if let progressText {
                            Text(progressText)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if let lastReport {
                Section {
                    Text(lastReport.summaryLine)
                    if let statusText = Self.statusText(for: lastReport.status) {
                        Text(statusText)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Self.nonzeroSkipReasons(in: lastReport), id: \.self) { reason in
                        Text("\(reason.userDescription): \(lastReport.skipped[reason] ?? 0)")
                    }
                    if lastReport.rejectedByWriter > 0 {
                        Text("Rejected by Apple Health checks: \(lastReport.rejectedByWriter)")
                    }
                    if !lastReport.failures.isEmpty {
                        Text("Failed: \(lastReport.failures.count)")
                    }
                } header: {
                    Text("Last backfill")
                }
                .accessibilityIdentifier("appleHealth.report")
            }
        }
        .navigationTitle("Apple Health")
    }

    // MARK: - Toggle

    private var toggleBinding: Binding<Bool> {
        Binding(
            get: { isOn },
            set: { newValue in toggleChanged(to: newValue) }
        )
    }

    private func toggleChanged(to newValue: Bool) {
        isOn = newValue
        message = nil
        isUpdatingToggle = true
        if !newValue {
            // Rollback: stop any running backfill along with new live writes.
            backfillTask?.cancel()
            backfillTask = nil
            isBackfillRunning = false
            progressText = nil
        }
        let sync = self.sync
        Task { @MainActor in
            let result = await sync.setEnabled(newValue)
            isOn = sync.settings.isEnabled
            isUpdatingToggle = false
            message = Self.message(for: result)
        }
    }

    private static func message(for result: AppleHealthEnableResult) -> String? {
        switch result {
        case .enabled, .disabled:
            return nil
        case .denied:
            return "OpenLift isn't allowed to save workouts. Allow it in the Health app under Sharing > Apps > OpenLift."
        case .unavailable:
            return "Apple Health isn't available on this device."
        case .failed(let description):
            return "Couldn't turn on Apple Health: \(description)"
        }
    }

    // MARK: - Backfill

    private func startBackfill() {
        guard isOn, !isBackfillRunning else { return }
        isBackfillRunning = true
        progressText = nil
        message = nil
        let sync = self.sync
        let context = modelContext
        backfillTask = Task { @MainActor in
            let report = await sync.backfill(modelContext: context) { done, total in
                _ = Task { @MainActor in
                    progressText = "\(done) of \(total)"
                }
            }
            // Turning the toggle off cancels this task and already reset the state.
            guard !Task.isCancelled else { return }
            lastReport = report
            isBackfillRunning = false
            progressText = nil
            backfillTask = nil
        }
    }

    private static func statusText(for status: AppleHealthBackfillReport.Status) -> String? {
        switch status {
        case .completed:
            return nil
        case .optedOut:
            return "Turn on Save workouts to Apple Health first."
        case .unavailable:
            return "Apple Health isn't available on this device."
        case .failed(let description):
            return "Couldn't read your sessions: \(description)"
        }
    }

    private static func nonzeroSkipReasons(in report: AppleHealthBackfillReport) -> [HealthSkipReason] {
        HealthSkipReason.allCases.filter { (report.skipped[$0] ?? 0) > 0 }
    }
}
