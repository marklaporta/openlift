import SwiftUI
import SwiftData

/// A completed workout of either kind, so History can present one chronological list
/// instead of grouping by workout type.
enum HistoryTimelineEntry: Identifiable {
    case rotation(Session)
    case adaptive(AdaptiveWorkoutSession)
    case exported(ExportedSessionSummary)

    var id: String {
        switch self {
        case .rotation(let session): return "rotation-\(session.id.uuidString)"
        case .adaptive(let session): return "adaptive-\(session.id.uuidString)"
        case .exported(let session): return "exported-\(session.id.lowercased())"
        }
    }

    var date: Date {
        switch self {
        case .rotation(let session): return session.finishedAt ?? session.createdAt
        case .adaptive(let session): return session.finishedAt ?? session.createdAt
        case .exported(let session): return session.date
        }
    }
}

enum HistoryTimelineService {
    /// Newest first. Ties break on `id` so same-timestamp sessions keep a stable order
    /// rather than shuffling between redraws.
    static func entries(
        sessions: [Session],
        adaptiveSessions: [AdaptiveWorkoutSession],
        exports: [ExportedSessionSummary] = []
    ) -> [HistoryTimelineEntry] {
        // Identity, not timestamp/name, decides duplicates. Two genuine workouts
        // can share a date; the persisted record wins over its recovery copy.
        let knownIDs = Set(sessions.map { $0.id.uuidString.lowercased() })
            .union(adaptiveSessions.map { $0.id.uuidString.lowercased() })
        let uniqueExports = Dictionary(grouping: exports, by: { $0.id.lowercased() })
            .compactMap { id, copies in
                knownIDs.contains(id) ? nil : copies.max { $0.date < $1.date }
            }
        let combined = sessions.map(HistoryTimelineEntry.rotation)
            + adaptiveSessions.map(HistoryTimelineEntry.adaptive)
            + uniqueExports.map(HistoryTimelineEntry.exported)
        return combined.sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.id < rhs.id
        }
    }
}

struct HistoryView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Session.createdAt, order: .reverse) private var sessions: [Session]
    @Query private var activeCycles: [ActiveCycleInstance]
    @Query private var templates: [CycleTemplate]
    @Query private var setEntries: [SetEntry]
    @Query private var exercises: [Exercise]
    @Query(sort: \AdaptiveWorkoutSession.createdAt, order: .reverse) private var adaptiveSessions: [AdaptiveWorkoutSession]
    @Query private var adaptiveSetEntries: [AdaptiveSetEntry]
    @Query private var generatedPlans: [GeneratedWorkoutPlan]
    @State private var exportedSessions: [ExportedSessionSummary] = []
    @State private var searchText = ""
    @State private var showsWorkouts = false
    @State private var alphabetical = false
    @Query private var clusterOccurrences: [ClusterOccurrenceRecord]
    @Query private var resistanceProfiles: [ExerciseResistanceProfile]

    private var completedSessions: [Session] {
        let candidates = sessions.filter {
            $0.status == .completed || $0.finishedAt != nil || $0.exportStatus == .success
        }

        return candidates.sorted { ($0.finishedAt ?? $0.createdAt) > ($1.finishedAt ?? $1.createdAt) }
    }

    private var completedAdaptiveSessions: [AdaptiveWorkoutSession] {
        adaptiveSessions
            .filter { $0.status == .completed && $0.finishedAt != nil }
            .sorted { ($0.finishedAt ?? $0.createdAt) > ($1.finishedAt ?? $1.createdAt) }
    }

    private var timelineEntries: [HistoryTimelineEntry] {
        HistoryTimelineService.entries(
            sessions: completedSessions,
            adaptiveSessions: completedAdaptiveSessions,
            exports: exportedSessions
        )
    }

    private var exportedBySessionId: [String: ExportedSessionSummary] {
        Dictionary(exportedSessions.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var hasSearchQuery: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var movements: [MovementHistory] {
        MovementHistoryService.movements(sessions: completedSessions, setEntries: setEntries,
            adaptiveSessions: completedAdaptiveSessions, adaptiveSetEntries: adaptiveSetEntries,
            exercises: exercises, occurrences: clusterOccurrences, profiles: resistanceProfiles,
            exports: exportedSessions)
    }

    private func filteredMovements(_ movements: [MovementHistory]) -> [MovementHistory] {
        MovementHistoryService.matching(movements, query: searchText, alphabetical: alphabetical)
    }

    private func filteredTimeline(matching filteredMovements: () -> [MovementHistory]) -> [HistoryTimelineEntry] {
        guard hasSearchQuery else { return timelineEntries }
        let ids = Set(filteredMovements().flatMap { $0.performances.map(\.sessionID) })
        return timelineEntries.filter { ids.contains($0.id) }
    }

    /// Exercise counts for every workout row, built in one pass instead of one
    /// full scan of stored sets per row.
    private var exerciseCountsBySession: [UUID: Int] {
        var exercisesBySession: [UUID: Set<UUID>] = [:]
        for entry in setEntries where entry.isLocked && entry.reps > 0 {
            exercisesBySession[entry.sessionId, default: []].insert(entry.exerciseId)
        }
        return exercisesBySession.mapValues(\.count)
    }

    var body: some View {
        // Each projection walks the whole history, so build it once per render
        // and only for the mode that is on screen.
        let movements = !showsWorkouts ? self.movements : []
        let filteredMovements = !showsWorkouts ? filteredMovements(movements) : []
        let filteredTimeline = showsWorkouts
            ? filteredTimeline(matching: { self.filteredMovements(self.movements) })
            : []
        let exerciseCounts = showsWorkouts ? exerciseCountsBySession : [:]
        NavigationStack {
            List {
                Section {
                    Picker("History by", selection: $showsWorkouts) {
                        Text("Movements").tag(false)
                        Text("Workouts").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("history.mode")
                }.listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                if !showsWorkouts {
                    if movements.isEmpty {
                        ContentUnavailableView("No Movement History", systemImage: "dumbbell",
                            description: Text("Finish a workout to track your weights and reps here."))
                    } else if filteredMovements.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                    } else {
                        Section {
                            ForEach(filteredMovements) { movement in
                                NavigationLink {
                                    MovementHistoryDetailView(movement: movement)
                                } label: { MovementHistoryRow(movement: movement) }
                                .accessibilityIdentifier("history.movement.\(movement.name)")
                            }
                        } header: {
                            HStack {
                                Text("\(filteredMovements.count) movements")
                                Spacer()
                                Button { alphabetical.toggle() } label: {
                                    Label(alphabetical ? "A–Z" : "Recent", systemImage: "arrow.up.arrow.down")
                                }.accessibilityIdentifier("history.sort")
                            }
                        }
                    }
                } else if filteredTimeline.isEmpty {
                    if hasSearchQuery { ContentUnavailableView.search(text: searchText) }
                    else {
                        ContentUnavailableView("No Completed Sessions", systemImage: "clock.arrow.circlepath",
                            description: Text("Finish a workout to see it in history."))
                    }
                } else {
                    ForEach(filteredTimeline) { entry in
                        switch entry {
                        case .exported(let exported):
                            NavigationLink {
                                ExportedSessionDetailView(session: exported)
                            } label: {
                                ExportedSessionRowView(session: exported)
                            }
                        case .adaptive(let session):
                            NavigationLink {
                                AdaptiveSessionDetailView(session: session)
                            } label: {
                                AdaptiveSessionRowView(
                                    session: session,
                                    plan: generatedPlans.first(where: { $0.id == session.generatedPlanId })
                                )
                            }
                        case .rotation(let session):
                            NavigationLink {
                                SessionDetailView(session: session)
                            } label: {
                                SessionRowView(
                                    session: session,
                                    cycleName: cycleName(for: session),
                                    dayLabel: dayLabel(for: session),
                                    exerciseCount: exerciseCounts[session.id] ?? 0
                                )
                            }
                        }
                    }
                }
            }
            .navigationTitle("History")
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search exercises")
            .task {
                _ = try? AdaptiveExportService.hydrateAvailableExports(modelContext: modelContext)
                reloadExportedSessions()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    reloadExportedSessions()
                }
            }
        }
    }

    private func cycleName(for session: Session) -> String {
        if let snapshot = session.cycleNameSnapshot, !snapshot.isEmpty {
            return snapshot
        }
        if let exported = exportedBySessionId[session.id.uuidString.lowercased()] {
            return exported.cycleName
        }
        return OpenLiftStateResolver.cycleName(
            for: session,
            activeCycles: activeCycles,
            templates: templates
        )
    }

    private func dayLabel(for session: Session) -> String {
        if let snapshot = session.dayLabelSnapshot, !snapshot.isEmpty {
            return snapshot
        }
        if let exported = exportedBySessionId[session.id.uuidString.lowercased()] {
            return exported.dayLabel
        }
        return OpenLiftStateResolver.dayLabel(
            for: session,
            activeCycles: activeCycles,
            templates: templates
        )
    }

    private func reloadExportedSessions() {
        exportedSessions = ExportedSessionSummary.loadAll()
    }


}

struct HistoryExerciseSet: Equatable {
    let weight: Double
    let reps: Int
    var setIndex: Int? = nil
}

struct HistoryExerciseOccurrence: Identifiable, Equatable {
    let id: String
    let date: Date
    let exerciseName: String
    let workoutName: String
    let sets: [HistoryExerciseSet]
}

enum HistoryExerciseSearchService {
    static func results(
        query: String,
        sessions: [Session],
        setEntries: [SetEntry],
        adaptiveSessions: [AdaptiveWorkoutSession],
        adaptiveSetEntries: [AdaptiveSetEntry],
        exercises: [Exercise]
    ) -> [HistoryExerciseOccurrence] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        // A consolidated movement matches as a whole: searching any of its
        // names finds every legacy row's history under the canonical name.
        let groupMatches = ExerciseConsolidation.applied(in: exercises).filter { group in
            group.names.contains { $0.localizedCaseInsensitiveContains(query) }
        }
        let matchingExercises = exercises.filter { exercise in
            exercise.name.localizedCaseInsensitiveContains(query)
                || groupMatches.contains { $0.contains(exercise.id) }
        }
        let matchingIds = Set(matchingExercises.map(\.id))
        let namesById = Dictionary(uniqueKeysWithValues: matchingExercises.map { ($0.id, ExerciseConsolidation.resolve(id: $0.id, name: nil, exercises: exercises)?.name ?? $0.name) })
        var results: [HistoryExerciseOccurrence] = []

        for session in sessions where session.status == .completed || session.finishedAt != nil || session.exportStatus == .success {
            let rowsByExercise = Dictionary(grouping: setEntries.filter {
                $0.sessionId == session.id
                    && matchingIds.contains($0.exerciseId)
                    && $0.isLocked
                    && $0.reps > 0
            }, by: \.exerciseId)
            for (exerciseId, rows) in rowsByExercise {
                guard let name = namesById[exerciseId] else { continue }
                results.append(
                    HistoryExerciseOccurrence(
                        id: "fixed-\(session.id.uuidString)-\(exerciseId.uuidString)",
                        date: session.finishedAt ?? session.createdAt,
                        exerciseName: name,
                        workoutName: session.cycleNameSnapshot ?? session.dayLabelSnapshot ?? "Rotation",
                        sets: rows.sorted { $0.setIndex < $1.setIndex }.map {
                            HistoryExerciseSet(weight: $0.weight, reps: $0.reps)
                        }
                    )
                )
            }
        }

        for session in adaptiveSessions where session.status == .completed {
            let rowsByExercise = Dictionary(grouping: adaptiveSetEntries.filter {
                $0.adaptiveSessionId == session.id
                    && matchingIds.contains($0.exerciseId)
                    && $0.isLocked
                    && $0.reps > 0
            }, by: \.exerciseId)
            for (exerciseId, rows) in rowsByExercise {
                guard let name = namesById[exerciseId] else { continue }
                results.append(
                    HistoryExerciseOccurrence(
                        id: "adaptive-\(session.id.uuidString)-\(exerciseId.uuidString)",
                        date: session.finishedAt ?? session.createdAt,
                        exerciseName: name,
                        workoutName: "Adaptive Floating",
                        sets: rows.sorted {
                            if $0.occurrenceId != $1.occurrenceId {
                                return $0.occurrenceId.uuidString < $1.occurrenceId.uuidString
                            }
                            return $0.setIndex < $1.setIndex
                        }.map {
                            HistoryExerciseSet(weight: $0.weight, reps: $0.reps)
                        }
                    )
                )
            }
        }

        return results.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.id < $1.id
        }
    }
}

private struct HistoryExerciseOccurrenceView: View {
    let occurrence: HistoryExerciseOccurrence

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(ExerciseDisplayName.label(occurrence.exerciseName))
                    .font(.headline)
                Spacer()
                Text(occurrence.date, style: .date)
                    .font(.subheadline)
            }
            Text(occurrence.workoutName)
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(Array(occurrence.sets.enumerated()), id: \.offset) { index, set in
                HStack {
                    Text("Set \(index + 1)")
                    Spacer()
                    Text(GripperLoadPresentation.set(set.weight, reps: set.reps, name: occurrence.exerciseName))
                        .monospacedDigit()
                }
                .font(.subheadline)
            }
        }
        .padding(.vertical, 3)
    }
}

private struct SessionRowView: View {
    let session: Session
    let cycleName: String
    let dayLabel: String
    let exerciseCount: Int

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(spacing: 0) {
                Text(session.finishedAt ?? session.createdAt, format: .dateTime.month(.abbreviated))
                    .font(.caption2.weight(.semibold))
                    .textCase(.uppercase)
                    .foregroundStyle(Theme.accent)
                Text(session.finishedAt ?? session.createdAt, format: .dateTime.day())
                    .numericStyle(.title3.bold())
            }
            .frame(width: 44, height: 44)
            .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.chipRadius, style: .continuous))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(dayLabel)
                    .font(.headline)
                    .lineLimit(2)
                Text(cycleName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(session.finishedAt ?? session.createdAt, style: .date)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text("\(exerciseCount) exercises")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if session.exportStatus != .success {
                    Text(session.exportStatus.displayName)
                        .font(.caption2)
                        .foregroundStyle(Theme.caution)
                }
            }
        }
    }
}

private struct AdaptiveSessionRowView: View {
    let session: AdaptiveWorkoutSession
    let plan: GeneratedWorkoutPlan?

    var body: some View {
        // History is one chronological list, so the row has to say which kind of workout
        // this was. The section header used to carry that.
        let exerciseCount = plan?.complexes.reduce(0, { $0 + $1.exercises.count }) ?? 0
        HStack(alignment: .center, spacing: 12) {
            VStack(spacing: 0) {
                Text(session.finishedAt ?? session.createdAt, format: .dateTime.month(.abbreviated))
                    .font(.caption2.weight(.semibold))
                    .textCase(.uppercase)
                    .foregroundStyle(Theme.accent)
                Text(session.finishedAt ?? session.createdAt, format: .dateTime.day())
                    .numericStyle(.title3.bold())
            }
            .frame(width: 44, height: 44)
            .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.chipRadius, style: .continuous))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Adaptive")
                    .font(.headline)
                Text(session.finishedAt ?? session.createdAt, style: .date)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text("\(exerciseCount) exercise\(exerciseCount == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if session.exportStatus != .success {
                    Text(session.exportStatus.displayName)
                        .font(.caption2)
                        .foregroundStyle(Theme.caution)
                }
            }
        }
    }
}

private struct AdaptiveSessionDetailView: View {
    @Query private var plans: [GeneratedWorkoutPlan]
    @Query private var sessions: [AdaptiveWorkoutSession]
    @Query private var setEntries: [AdaptiveSetEntry]
    @Query private var exercises: [Exercise]
    @Query private var feedback: [ComplexFeedback]
    @Query private var overrides: [AdaptiveOverrideEvent]
    @Query private var exportDiagnostics: [ExportDiagnostic]
    @Query private var resistanceProfiles: [ExerciseResistanceProfile]

    let session: AdaptiveWorkoutSession
    @State private var profileError: String?

    private var plan: GeneratedWorkoutPlan? {
        plans.first(where: { $0.id == session.generatedPlanId })
    }

    private var exportDiagnostic: ExportDiagnostic? {
        exportDiagnostics.first { $0.sessionId == session.id && $0.sessionKind == .adaptive }
    }

    var body: some View {
        List {
            Section("Summary") {
                LabeledContent("Date") { Text(session.finishedAt ?? session.createdAt, style: .date) }
                LabeledContent("Workout kind", value: "Adaptive")
                LabeledContent("Export status", value: session.exportStatus.displayName)
                if let exportDiagnostic {
                    Text(exportDiagnostic.detail)
                        .font(.caption)
                        .foregroundStyle(exportDiagnostic.status == .failed ? .red : .secondary)
                    LabeledContent("File", value: exportDiagnostic.filename)
                }
            }

            if let plan {
                ForEach(plan.complexes.sorted(by: { $0.position < $1.position })) { complex in
                    Section {
                        ForEach(complex.exercises.sorted(by: { $0.position < $1.position })) { snapshot in
                            let rows = entries(for: snapshot, session: session)
                            let actualExerciseId = rows.first?.exerciseId ?? snapshot.exerciseId
                            let actualExercise = exercises.first(where: { $0.id == actualExerciseId })
                            VStack(alignment: .leading, spacing: 5) {
                                Text(ExerciseDisplayName.label(actualExercise?.name ?? snapshot.exerciseName))
                                    .font(.headline)
                                if let actualExercise,
                                   actualExercise.equipment.supportsResistanceProfile {
                                    let profile = resistanceProfile(
                                        session: session,
                                        snapshot: snapshot
                                    )
                                    CableResistanceProfileControl(
                                        workoutKind: .adaptive,
                                        sessionId: session.id,
                                        exerciseId: actualExerciseId,
                                        occurrenceId: snapshot.occurrenceId,
                                        profile: profile.map(ResistanceProfileService.snapshot),
                                        profiles: ResistanceProfileService.snapshots(
                                            resistanceProfiles
                                        ),
                                        isCompletedOccurrence: true,
                                        baseWeights: rows.map(\.weight),
                                        onError: { profileError = $0 }
                                    )
                                }
                                ForEach(rows) { row in
                                    Text("Set \(row.setIndex): \(GripperLoadPresentation.set(row.weight, reps: row.reps, exerciseId: actualExerciseId, name: actualExercise?.name ?? snapshot.exerciseName, separator: "x"))")
                                        .foregroundStyle(.secondary)
                                }
                                let comparison = comparisonFor(snapshot: snapshot, complex: complex)
                                Text(comparison.label.displayName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if !comparison.previous.isEmpty {
                                    Text("Previous: \(formatted(comparison.previous, exercise: snapshot))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Text("Current: \(formatted(comparison.current, exercise: snapshot))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        let savedRating = feedback
                            .filter { $0.generatedPlanId == plan.id && $0.plannedComplexId == complex.id }
                            .max(by: { $0.createdAt < $1.createdAt })?.rating
                        if let rating = savedRating {
                            LabeledContent("Volume feedback", value: rating.displayName)
                        } else {
                            LabeledContent("Volume feedback", value: "Missing")
                        }
                    } header: {
                        Text(complex.name)
                    }
                }
            }
        }
        .navigationTitle("Adaptive Session")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Resistance Profile Error", isPresented: Binding(
            get: { profileError != nil },
            set: { if !$0 { profileError = nil } }
        )) {
            Button("OK") { profileError = nil }
        } message: {
            Text(profileError ?? "Unknown error")
        }
    }

    private func entries(
        for snapshot: PlannedExerciseSnapshot,
        session: AdaptiveWorkoutSession
    ) -> [AdaptiveSetEntry] {
        setEntries
            .filter {
                $0.adaptiveSessionId == session.id
                    && $0.occurrenceId == snapshot.occurrenceId
                    && $0.isLocked
                    && $0.reps > 0
            }
            .sorted { $0.setIndex < $1.setIndex }
    }

    private func comparisonFor(
        snapshot: PlannedExerciseSnapshot,
        complex: PlannedComplexSnapshot
    ) -> RepeatPerformanceResult {
        let currentRows = entries(for: snapshot, session: session)
        let current = PerformanceOccurrence(
            exerciseId: currentRows.first?.exerciseId ?? snapshot.exerciseId,
            complexDefinitionId: complex.sourceDefinitionId,
            componentPosition: snapshot.position,
            isCompleted: session.status == .completed,
            isSubstitution: isSubstitution(planId: session.generatedPlanId, occurrenceId: snapshot.occurrenceId),
            sets: currentRows.map { .init(setIndex: $0.setIndex, weight: $0.weight, reps: $0.reps, isLocked: $0.isLocked) }
        )
        let priorCandidates = sessions
            .filter { $0.status == .completed && ($0.finishedAt ?? $0.createdAt) < (session.finishedAt ?? session.createdAt) }
            .sorted { ($0.finishedAt ?? $0.createdAt) > ($1.finishedAt ?? $1.createdAt) }
        for priorSession in priorCandidates {
            guard let priorPlan = plans.first(where: { $0.id == priorSession.generatedPlanId }),
                  let priorComplex = priorPlan.complexes.first(where: { $0.sourceDefinitionId == complex.sourceDefinitionId }),
                  let priorSnapshot = priorComplex.exercises.first(where: { $0.position == snapshot.position }),
                  priorSnapshot.exerciseId == snapshot.exerciseId else { continue }
            let rows = entries(for: priorSnapshot, session: priorSession)
            let previous = PerformanceOccurrence(
                exerciseId: rows.first?.exerciseId ?? priorSnapshot.exerciseId,
                complexDefinitionId: priorComplex.sourceDefinitionId,
                componentPosition: priorSnapshot.position,
                isCompleted: true,
                isSubstitution: isSubstitution(planId: priorPlan.id, occurrenceId: priorSnapshot.occurrenceId),
                sets: rows.map { .init(setIndex: $0.setIndex, weight: $0.weight, reps: $0.reps, isLocked: $0.isLocked) }
            )
            if !AdaptiveDoseEvidenceService.profilesPermitComparison(
                previousExerciseId: previous.exerciseId,
                previousProfile: profileValue(session: priorSession, snapshot: priorSnapshot),
                currentExerciseId: current.exerciseId,
                currentProfile: profileValue(session: session, snapshot: snapshot),
                cableExerciseIds: Set(
                    exercises.filter { $0.equipment == .cable }.map(\.id)
                )
            ) {
                return RepeatPerformanceResult(
                    label: .notComparable,
                    previous: previous.sets,
                    current: current.sets
                )
            }
            return RepeatPerformanceService.compare(previous: previous, current: current)
        }
        return RepeatPerformanceService.compare(previous: nil, current: current)
    }

    private func isSubstitution(planId: UUID, occurrenceId: UUID) -> Bool {
        overrides.contains {
            $0.generatedPlanId == planId
                && $0.occurrenceId == occurrenceId
                && $0.kind == .substituteExercise
        }
    }

    private func profileValue(
        session: AdaptiveWorkoutSession,
        snapshot: PlannedExerciseSnapshot
    ) -> ResistanceProfileValue? {
        resistanceProfile(session: session, snapshot: snapshot)
            .flatMap(ResistanceProfileService.value)
    }

    private func resistanceProfile(
        session: AdaptiveWorkoutSession,
        snapshot: PlannedExerciseSnapshot
    ) -> ExerciseResistanceProfile? {
        let exerciseId = entries(for: snapshot, session: session).first?.exerciseId
            ?? snapshot.exerciseId
        return try? ResistanceProfileService.profile(
            workoutKind: .adaptive,
            sessionId: session.id,
            exerciseId: exerciseId,
            occurrenceId: snapshot.occurrenceId,
            in: resistanceProfiles
        )
    }

    private func formatted(_ rows: [ComparableSetRow], exercise: PlannedExerciseSnapshot) -> String {
        rows.map { GripperLoadPresentation.set($0.weight, reps: $0.reps, exerciseId: exercise.exerciseId, name: exercise.exerciseName) }.joined(separator: ", ")
    }
}

private struct SessionDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var exercises: [Exercise]
    @Query private var activeCycles: [ActiveCycleInstance]
    @Query private var templates: [CycleTemplate]
    @Query private var setEntries: [SetEntry]
    @Query private var adHocFeedback: [AdHocExerciseFeedback]
    @Query private var exportDiagnostics: [ExportDiagnostic]
    @Query private var fixedReadiness: [FixedCycleReadinessObservation]
    @Query private var fixedOverrides: [FixedCycleOccurrenceOverride]
    @Query private var fixedSnapshots: [FixedCycleExerciseSnapshot]
    @Query private var clusterOccurrences: [ClusterOccurrenceRecord]
    @Query private var clusterRotationStates: [ClusterRotationState]
    @Query private var resistanceProfiles: [ExerciseResistanceProfile]

    let session: Session
    @State private var exportError: String?
    @State private var dateCorrection: Date?

    var body: some View {
        List {
            Section("Summary") {
                LabeledContent("Date") {
                    Text(session.finishedAt ?? session.createdAt, style: .date)
                }
                if AdHocSessionDateService.canCorrect(session) {
                    LabeledContent("Time") {
                        Text(session.finishedAt ?? session.createdAt, style: .time)
                    }
                    Button("Correct Date") {
                        dateCorrection = session.finishedAt ?? session.createdAt
                    }
                    .accessibilityIdentifier("history.correctDate")
                }
                LabeledContent("Cycle") {
                    Text(cycleName)
                }
                LabeledContent("Day") {
                    Text(dayLabel)
                }
                LabeledContent("Export Status") {
                    Text(session.exportStatus.displayName)
                }
                if let exportDiagnostic {
                    Text(exportDiagnostic.detail)
                        .font(.caption)
                        .foregroundStyle(exportDiagnostic.status == .failed ? .red : .secondary)
                    LabeledContent("File", value: exportDiagnostic.filename)
                }
            }

            let observations = fixedReadiness
                .filter { $0.sessionId == session.id }
                .sorted {
                    if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                    return $0.revision < $1.revision
                }
            if !observations.isEmpty {
                Section("Readiness") {
                    ForEach(observations) { observation in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(observation.localDateKey) · revision \(observation.revision)")
                                .font(.headline)
                            Text(
                                "Eagerness to train: \(ReadinessEagernessResolver.resolve(observation).displayName)"
                            )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(observation.responses.sorted {
                                $0.muscle.rawValue < $1.muscle.rawValue
                            }.map {
                                "\($0.muscle.displayName): \($0.soreness.displayName), \($0.connectiveTissuePain.displayName)"
                            }.joined(separator: "\n"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            let skips = fixedOverrides.filter { $0.sessionId == session.id }
            if !skips.isEmpty {
                Section("Skipped") {
                    ForEach(skips) { item in
                        LabeledContent(
                            item.muscle?.displayName ?? "Exercise",
                            value: item.reasonCode
                        )
                    }
                }
            }

            ForEach(groupedExercises, id: \.exercise.id) { group in
                Section(group.exercise.displayName) {
                    if group.exercise.equipment.supportsResistanceProfile {
                        let profile = resistanceProfileModel(for: group.exercise.id)
                        CableResistanceProfileControl(
                            workoutKind: profile?.workoutKind
                                ?? (session.dayLabelSnapshot == "Off-Schedule" ? .adHoc : .fixed),
                            sessionId: session.id,
                            exerciseId: group.exercise.id,
                            occurrenceId: nil,
                            profile: profile.map(ResistanceProfileService.snapshot),
                            profiles: ResistanceProfileService.snapshots(resistanceProfiles),
                            isCompletedOccurrence: true,
                            baseWeights: group.sets.map(\.weight),
                            onError: { exportError = $0 }
                        )
                    }
                    ForEach(group.sets) { set in
                        HStack {
                            Text("Set \(set.setIndex)")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(GripperLoadPresentation.set(set.weight, reps: set.reps, exerciseId: group.exercise.id, name: group.exercise.name, separator: "x"))
                                .numericStyle(.body.weight(.medium))
                        }
                    }
                    if let rating = feedbackRating(for: group.exercise.id) {
                        LabeledContent("Volume feedback", value: rating.displayName)
                    }
                }
            }

            if session.exportStatus != .success {
                Section {
                    Button("Retry Export") {
                        retryExport()
                    }
                }
            }
        }
        .navigationTitle("Session Detail")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: Binding(
            get: { dateCorrection != nil },
            set: { if !$0 { dateCorrection = nil } }
        )) {
            NavigationStack {
                Form {
                    DatePicker(
                        "Date",
                        selection: Binding(
                            get: { dateCorrection ?? .now },
                            set: { dateCorrection = $0 }
                        ),
                        in: ...Date()
                    )
                    .accessibilityIdentifier("history.correctDate.picker")
                    Text("Changes when this workout was done. Sets are not changed. The export is rewritten.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .navigationTitle("Correct Date")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dateCorrection = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { applyDateCorrection() }
                            .accessibilityIdentifier("history.correctDate.save")
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .alert("Session Error", isPresented: .constant(exportError != nil), actions: {
            Button("OK") { exportError = nil }
        }, message: {
            Text(exportError ?? "Unknown error")
        })
    }

    private var cycleName: String {
        OpenLiftStateResolver.cycleName(
            for: session,
            activeCycles: activeCycles,
            templates: templates
        )
    }

    private var exportDiagnostic: ExportDiagnostic? {
        exportDiagnostics.first { $0.sessionId == session.id && $0.sessionKind == .fixed }
    }

    private var dayLabel: String {
        OpenLiftStateResolver.dayLabel(
            for: session,
            activeCycles: activeCycles,
            templates: templates
        )
    }

    private var groupedExercises: [(exercise: Exercise, sets: [SetEntry])] {
        let sessionSets = setEntries.filter { $0.sessionId == session.id && $0.reps > 0 && $0.isLocked }
        let grouped = Dictionary(grouping: sessionSets, by: { $0.exerciseId })
        let daySlots: [CycleSlot] = activeCycles
            .first(where: { $0.id == session.cycleInstanceId })
            .flatMap { cycle in templates.first(where: { $0.id == cycle.templateId }) }
            .flatMap { template -> [CycleSlot]? in
                let days = CycleOrdering.sortedDays(template.days)
                guard days.indices.contains(session.cycleDayIndex) else { return nil }
                return CycleOrdering.sortedSlots(days[session.cycleDayIndex].slots)
            } ?? []
        let snapshots = fixedSnapshots.filter { $0.sessionId == session.id }
        let positionByExercise = Dictionary(
            (
                snapshots.isEmpty
                    ? daySlots.enumerated().map { ($0.element.exerciseId, $0.offset) }
                    : snapshots.map { ($0.exerciseId, $0.position) }
            ),
            uniquingKeysWith: min
        )
        return grouped.compactMap { exerciseId, sets in
            guard let exercise = exercises.first(where: { $0.id == exerciseId }) else { return nil }
            return (exercise: exercise, sets: sets.sorted { $0.setIndex < $1.setIndex })
        }
        .sorted {
            let lhs = positionByExercise[$0.exercise.id] ?? Int.max
            let rhs = positionByExercise[$1.exercise.id] ?? Int.max
            if lhs != rhs { return lhs < rhs }
            return $0.exercise.name < $1.exercise.name
        }
    }

    private func feedbackRating(for exerciseId: UUID) -> ComplexFeedbackRating? {
        adHocFeedback
            .filter { $0.sessionId == session.id && $0.exerciseId == exerciseId }
            .max(by: { $0.createdAt < $1.createdAt })?
            .rating
    }

    private func resistanceProfileModel(for exerciseId: UUID) -> ExerciseResistanceProfile? {
        resistanceProfiles.first(where: {
            $0.sessionId == session.id && $0.exerciseId == exerciseId
        })
    }

    private func retryExport() {
        do {
            _ = try SessionExportService.retryCompletedSessionExport(
                sessionId: session.id,
                modelContext: modelContext
            )
            try modelContext.save()
        } catch {
            session.exportStatus = .failed
            exportError = error.localizedDescription
        }
    }

    private func applyDateCorrection() {
        guard let newDate = dateCorrection else { return }
        dateCorrection = nil
        do {
            guard try AdHocSessionDateService.correctDate(
                sessionId: session.id, to: newDate, modelContext: modelContext
            ) else { return }
        } catch {
            modelContext.rollback()
            exportError = error.localizedDescription
            return
        }
        // The date is saved; a failed export stays pending for the usual retries.
        retryExport()
    }
}

#Preview {
    HistoryView()
}

struct ExportedSessionSummary: Identifiable {
    let id: String
    let date: Date
    let cycleName: String
    let cycleDayIndex: Int
    let exerciseCount: Int
    let exercises: [SessionExportService.ExportExercise]
    var dayLabelSnapshot: String? = nil
    var clusterOccurrences: [SessionExportService.ClusterOccurrencePayload]? = nil

    var dayLabel: String {
        dayLabelSnapshot ?? "Day \(cycleDayIndex + 1)"
    }

    static func decode(data: Data, fileURL: URL? = nil) -> ExportedSessionSummary? {
        if let payload = AdaptiveExportService.decode(data),
           let date = SessionExportService.parseExportDate(payload.date) {
            let exercises = payload.plan.complexes.sorted { $0.position < $1.position }.flatMap { complex in
                complex.exercises.sorted { $0.position < $1.position }.compactMap { exercise -> SessionExportService.ExportExercise? in
                    let rows = exercise.sets.filter { $0.is_locked && $0.reps > 0 }
                    guard !rows.isEmpty else { return nil }
                    return SessionExportService.ExportExercise(
                        exercise_id: exercise.exercise_id, exercise_name: exercise.exercise_name,
                        muscle: exercise.primary_muscle,
                        sets: rows.map { .init(set_index: $0.set_index, weight: $0.weight, reps: $0.reps) },
                        resistance_profile: exercise.resistance_profile
                    )
                }
            }
            return Self(id: payload.session_id, date: date, cycleName: "Adaptive", cycleDayIndex: 0,
                        exerciseCount: exercises.count, exercises: exercises, dayLabelSnapshot: "Adaptive Floating")
        }
        guard let payload = SessionExportService.decodeExportPayload(data: data, fileURL: fileURL),
              let date = SessionExportService.parseExportDate(payload.date) else { return nil }
        return Self(id: payload.session_id, date: date, cycleName: payload.cycle_name,
                    cycleDayIndex: payload.cycle_day_index, exerciseCount: payload.exercises.count,
                    exercises: payload.exercises,
                    dayLabelSnapshot: payload.fixed_cycle?.day_label ?? (payload.workout_kind == "ad_hoc" ? "Off-Schedule" : nil),
                    clusterOccurrences: payload.fixed_cycle?.cluster_occurrences)
    }

    static let fileCache = ExportFileDecodeCache<ExportedSessionSummary> { data, fileURL in
        decode(data: data, fileURL: fileURL)
    }

    static func loadAll(environment: SessionExportService.ExportEnvironment = .live()) -> [ExportedSessionSummary] {
        let results = fileCache.values(in: environment.exportDirectories)

        // Keep newest unique sessions if file mirrors exist in iCloud and local docs.
        let deduped = Dictionary(grouping: results, by: { $0.id.lowercased() }).compactMap { _, grouped in
            grouped.max(by: { $0.date < $1.date })
        }

        return deduped.sorted { $0.date > $1.date }
    }
}

private struct ExportedSessionRowView: View {
    let session: ExportedSessionSummary

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(session.date, style: .date)
                    .font(.headline)
                Text(session.cycleName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("\(session.dayLabel) · Recovery export")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(session.exerciseCount) exercises")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ExportedSessionDetailView: View {
    let session: ExportedSessionSummary

    var body: some View {
        List {
            Section("Summary") {
                LabeledContent("Date") {
                    Text(session.date, style: .date)
                }
                LabeledContent("Cycle") {
                    Text(session.cycleName)
                }
                LabeledContent("Day") {
                    Text(session.dayLabel)
                }
            }

            ForEach(Array(session.exercises.enumerated()), id: \.offset) { _, exercise in
                Section(ExerciseDisplayName.label(exercise.exercise_name)) {
                    ForEach(exercise.sets, id: \.set_index) { set in
                        HStack {
                            Text("Set \(set.set_index)")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(GripperLoadPresentation.set(set.weight, reps: set.reps, exerciseId: exercise.exercise_id.flatMap(UUID.init(uuidString:)), name: exercise.exercise_name, separator: "x"))
                                .numericStyle(.body.weight(.medium))
                        }
                    }
                    if let raw = exercise.volume_feedback,
                       let rating = ComplexFeedbackRating(rawValue: raw) {
                        LabeledContent("Volume feedback", value: rating.displayName)
                    }
                }
            }
        }
        .navigationTitle("Session Detail")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Recovery status is evidence based: a completed workout, its JSON export,
/// and the daily full-store snapshot are three separate things.
struct WorkoutSaveStatusView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Query private var diagnostics: [ExportDiagnostic]
    let sessionId: UUID
    let kind: ExportSessionKind
    let status: ExportStatus
    @State private var storeEvidence: StoreBackupService.Evidence?
    @State private var localExportAvailable = false

    private var diagnostic: ExportDiagnostic? {
        diagnostics.filter { $0.sessionId == sessionId && $0.sessionKind == kind }
            .max { $0.updatedAt < $1.updatedAt }
    }

    var body: some View {
        let cloudConfirmed = diagnostic?.status == .success
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: cloudConfirmed ? "checkmark.icloud.fill" : status == .failed ? "exclamationmark.icloud.fill" : "icloud")
                .font(.title3)
                .foregroundStyle(cloudConfirmed ? Theme.done : status == .failed ? Theme.caution : Color.secondary)
                .frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Workout saved on this device")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("workout.save.local")
                Text(cloudConfirmed ? "Workout iCloud upload confirmed" : status == .failed ? "Workout iCloud upload needs retry" : "Workout iCloud upload not confirmed yet")
                    .font(.footnote)
                    .foregroundStyle(status == .failed && !cloudConfirmed ? Theme.caution : Color.secondary)
                    .accessibilityIdentifier("workout.save.cloud")
            }
        }
        DisclosureGroup("Backup Details") {
            Text(localExportAvailable ? "Recovery export available on this device" : "Local recovery export not verified")
            Text(storeEvidence?.detail ?? "Checking full-store backup…")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("workout.save.fullStore")
            Text("Workout exports recover workout history. A full-store snapshot also includes planner, rotation, and readiness state. The daily snapshot may predate this workout.")
            if let diagnostic {
                Text(diagnostic.detail)
                LabeledContent("Export file", value: diagnostic.filename)
                Text("Last checked: \(diagnostic.updatedAt.formatted())")
            }
            if let storeEvidence {
                LabeledContent("Local snapshot verified", value: storeEvidence.localSnapshotVerified ? "Yes" : "No")
                LabeledContent("Cloud mirror verified", value: storeEvidence.cloudMirrorVerified ? "Yes" : "No")
                LabeledContent("Cloud upload confirmed", value: storeEvidence.cloudUploadVerified ? "Yes" : "No")
            }
        }
        .font(.caption)
        .task(id: diagnostic?.updatedAt) { await refreshEvidence() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refreshEvidence() } }
        }
    }

    private func refreshEvidence() async {
        let localPath = diagnostic?.localMirrorPath
        let result = await Task.detached(priority: .utility) {
            let exported = localPath.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
                .flatMap { try? JSONSerialization.jsonObject(with: $0) } != nil
            let state = StoreBackupService.evidence(
                dateKey: AdaptiveWorkoutService.localDateKey(for: .now),
                environment: .live()
            )
            return (exported, state)
        }.value
        localExportAvailable = result.0
        storeEvidence = result.1
    }
}
