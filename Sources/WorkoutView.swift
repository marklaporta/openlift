import SwiftUI
import SwiftData

enum FixedCycleWorkoutError: LocalizedError, Equatable {
    case incompleteReadiness(MuscleGroup)
    case readinessRequired
    case qualifyingSetRequired
    case uncompletedClusterWork([FixedCycleClusterProgramService.Cluster])
    case exerciseAlreadyExists
    case cannotReplacePerformedExercise
    case completedClusterDraftCannotBeDiscarded

    var errorDescription: String? {
        switch self {
        case .incompleteReadiness(let muscle):
            return "Complete readiness for \(muscle.displayName)."
        case .readinessRequired:
            return "Submit today's readiness before editing or finishing this workout."
        case .qualifyingSetRequired:
            return "Complete and lock at least one working set before finishing the workout."
        case .uncompletedClusterWork(let clusters):
            let names = clusters.map(\.displayName).joined(separator: ", ")
            return "Complete or clear the entered work in \(names) before finishing the workout."
        case .exerciseAlreadyExists:
            return "That exercise is already configured in this muscle block."
        case .cannotReplacePerformedExercise:
            return "This exercise already has completed work in the draft. Keep that evidence or remove it explicitly before replacing the future slot."
        case .completedClusterDraftCannotBeDiscarded:
            return "This draft contains a completed cluster and cannot be discarded. Finish the workout so its history remains intact."
        }
    }
}

/// Workout cards need not be independently advancing scheduling clusters.
/// Partition by the prescribed slot, not the catalog exercise or its name, so
/// substitutions keep their placement and progression identity.
struct ClusterWorkoutDisplayGroup: Identifiable {
    enum Kind: String { case whole, torso, arms }
    let selection: FixedCycleClusterProgramService.Selection
    let kind: Kind

    var id: String { kind == .whole ? selection.id : "\(selection.id).\(kind.rawValue)" }
    var anchor: String { kind == .arms ? "cluster.\(id)" : "cluster.\(selection.id)" }
    var stateAccessibilityID: String { kind == .arms ? id : selection.id }
    var title: String {
        switch kind {
        case .whole: selection.cluster.displayName
        case .torso: "Torso"
        case .arms: "Arms"
        }
    }
    var completionTitle: String? {
        switch kind {
        case .whole: "Complete \(selection.cluster.displayName)"
        case .torso: nil
        case .arms: "Complete Torso + Arms"
        }
    }
    func includes(_ muscle: MuscleGroup) -> Bool {
        let isArm = muscle == .biceps || muscle == .triceps
        switch kind {
        case .whole: return true
        case .torso: return !isArm
        case .arms: return isArm
        }
    }

    static func make(
        selections: [FixedCycleClusterProgramService.Selection],
        sessionId: UUID,
        occurrences: [ClusterOccurrenceRecord]
    ) -> [Self] {
        var groups: [Self] = []
        var arms: Self?
        for selection in selections {
            let completed = FixedCycleClusterProgramService.occurrence(
                sessionID: sessionId, cluster: selection.cluster, occurrences: occurrences
            )
            // Completion advances the live selection. The frozen occurrence,
            // not the next day, still owns this workout's displayed grouping.
            let muscles = completed?.exerciseSnapshots.map(\.muscle) ?? selection.day.slots.map(\.muscle)
            let splitsArms = selection.cluster == .cluster1
                && muscles.contains(where: { $0 == .chest || $0 == .back })
                && muscles.contains(where: { $0 == .biceps || $0 == .triceps })
            if splitsArms {
                groups.append(Self(selection: selection, kind: .torso))
                arms = Self(selection: selection, kind: .arms)
            } else {
                groups.append(Self(selection: selection, kind: .whole))
            }
        }
        if let arms {
            let afterLegs = groups.firstIndex { $0.selection.cluster == .cluster2 }.map { $0 + 1 }
            groups.insert(arms, at: afterLegs ?? groups.count)
        }
        return groups
    }
}

/// UI state follows confirmed set evidence, never prefilled editable values.
struct ClusterWorkoutProgress: Equatable {
    let completedSetCount: Int
    let availableSetCount: Int
    let isCompleted: Bool

    var title: String {
        isCompleted ? "Completed" : completedSetCount > 0 ? "In progress" : "Not started"
    }

    var summary: String {
        "\(title) · \(completedSetCount) completed set\(completedSetCount == 1 ? "" : "s")"
    }

    static func make(sessionId: UUID, exerciseIds: Set<UUID>, entries: [SetEntry], isCompleted: Bool) -> Self {
        let rows = entries.filter { $0.sessionId == sessionId && exerciseIds.contains($0.exerciseId) }
        return Self(completedSetCount: rows.filter { $0.isLocked && $0.reps > 0 }.count,
                    availableSetCount: rows.count, isCompleted: isCompleted)
    }
}

struct FixedCycleCompletedSetRecap: Equatable {
    let setIndex: Int
    let weight: Double
    let reps: Int
}

struct FixedCycleCompletedExerciseRecap: Identifiable, Equatable {
    var id: UUID { exerciseId }

    let exerciseId: UUID
    let exerciseName: String
    let sets: [FixedCycleCompletedSetRecap]
}

enum ClusterExerciseSwapScope: String, Codable, CaseIterable, Equatable {
    case workoutOnly
    case exactSlotGoingForward
}

private actor FixedCycleDraftExportWriter {
    static let shared = FixedCycleDraftExportWriter()

    func write(_ snapshot: SessionExportService.DraftSnapshot) throws {
        guard !Task.isCancelled else { throw CancellationError() }
        try SessionExportService.exportDraftSnapshot(snapshot: snapshot)
    }
}

enum FixedCycleDraftExportEligibility {
    static func canWrite(
        scheduledGeneration: Int,
        currentGeneration: Int,
        scheduledSessionId: UUID,
        currentDraftSessionId: UUID?,
        isCancelled: Bool
    ) -> Bool {
        !isCancelled
            && scheduledGeneration == currentGeneration
            && scheduledSessionId == currentDraftSessionId
    }
}

@MainActor
final class FixedCycleEntryBufferCoordinator {
    private var flushers: [String: @MainActor () -> Bool] = [:]

    func register(key: String, flusher: @escaping @MainActor () -> Bool) {
        flushers[key] = flusher
    }

    func unregister(key: String) {
        flushers.removeValue(forKey: key)
    }

    func flushAll() -> Bool {
        var succeeded = true
        for flusher in Array(flushers.values) where !flusher() {
            succeeded = false
        }
        return succeeded
    }
}

enum FixedCycleWorkoutService {
    static let allClear = MuscleReadinessInput(
        soreness: .none,
        connectiveTissuePain: .none,
        eagerness: .eager
    )

    static func localDateKey(
        for date: Date,
        calendar: Calendar = .current
    ) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }

    static func completedFixedSession(
        on date: Date,
        sessions: [Session],
        calendar: Calendar = .current
    ) -> Session? {
        sessions
            .filter { session in
                guard session.status == .completed,
                      session.dayLabelSnapshot != "Off-Schedule",
                      let finishedAt = session.finishedAt else {
                    return false
                }
                return calendar.isDate(finishedAt, inSameDayAs: date)
            }
            .max {
                let left = $0.finishedAt ?? $0.createdAt
                let right = $1.finishedAt ?? $1.createdAt
                if left != right { return left < right }
                return $0.id.uuidString < $1.id.uuidString
            }
    }

    static func shouldCreateDraft(
        on date: Date,
        sessions: [Session],
        calendar: Calendar = .current
    ) -> Bool {
        completedFixedSession(on: date, sessions: sessions, calendar: calendar) == nil
    }

    static func completedExerciseRecaps(
        sessionId: UUID,
        entries: [SetEntry],
        exercises: [Exercise],
        snapshots: [FixedCycleExerciseSnapshot]
    ) -> [FixedCycleCompletedExerciseRecap] {
        let completedEntries = entries.filter {
            $0.sessionId == sessionId && $0.isLocked && $0.reps > 0
        }
        let exerciseIds = Set(completedEntries.map(\.exerciseId))
        let exerciseNames = Dictionary(
            exercises.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let occurrenceSnapshots = snapshots
            .filter { $0.sessionId == sessionId && exerciseIds.contains($0.exerciseId) }
            .sorted {
                if $0.position != $1.position { return $0.position < $1.position }
                return $0.exerciseName.localizedCaseInsensitiveCompare($1.exerciseName) == .orderedAscending
            }
        let snapshotNames = Dictionary(
            occurrenceSnapshots.map { ($0.exerciseId, $0.exerciseName) },
            uniquingKeysWith: { first, _ in first }
        )
        let snapshotPositions = Dictionary(
            occurrenceSnapshots.map { ($0.exerciseId, $0.position) },
            uniquingKeysWith: min
        )

        return exerciseIds.map { exerciseId in
            FixedCycleCompletedExerciseRecap(
                exerciseId: exerciseId,
                exerciseName: snapshotNames[exerciseId]
                    ?? exerciseNames[exerciseId]
                    ?? "Exercise",
                sets: completedEntries
                    .filter { $0.exerciseId == exerciseId }
                    .sorted { $0.setIndex < $1.setIndex }
                    .map {
                        FixedCycleCompletedSetRecap(
                            setIndex: $0.setIndex,
                            weight: $0.weight,
                            reps: $0.reps
                        )
                    }
            )
        }
        .sorted { left, right in
            let leftPosition = snapshotPositions[left.exerciseId] ?? Int.max
            let rightPosition = snapshotPositions[right.exerciseId] ?? Int.max
            if leftPosition != rightPosition { return leftPosition < rightPosition }
            return left.exerciseName.localizedCaseInsensitiveCompare(right.exerciseName) == .orderedAscending
        }
    }

    static func requiredMuscles(for day: CycleDay) -> [MuscleGroup] {
        CycleOrdering.sortedSlots(day.slots).reduce(into: [MuscleGroup]()) { result, slot in
            if !result.contains(slot.muscle) {
                result.append(slot.muscle)
            }
        }
    }

    static func cautionMuscles(
        for day: CycleDay,
        readiness: FixedCycleReadinessObservation
    ) -> [MuscleGroup] {
        requiredMuscles(for: day).filter { muscle in
            guard let response = readiness.responses.first(where: { $0.muscle == muscle }) else {
                return false
            }
            return response.connectiveTissuePain != .none
                || !response.soreness.allowsAutomaticTraining
        }
    }

    static func readinessMuscles(
        for template: CycleTemplate,
        targeting day: CycleDay
    ) -> [MuscleGroup] {
        let targeted = requiredMuscles(for: day)
        let cycleMuscles = Set(template.days.flatMap(\.slots).map(\.muscle))
        return targeted + MuscleGroup.allCases.filter {
            cycleMuscles.contains($0) && !targeted.contains($0)
        }
    }

    static func latestObservation(
        sessionId: UUID,
        localDateKey: String,
        observations: [FixedCycleReadinessObservation]
    ) -> FixedCycleReadinessObservation? {
        let observationsForDate = observations.filter { $0.localDateKey == localDateKey }
        let observationsForSession = observationsForDate.filter { $0.sessionId == sessionId }
        // A re-submission for this session overrides the daily read-through.
        // Otherwise reuse today's observation without cloning or persisting it.
        let candidates = observationsForSession.isEmpty
            ? observationsForDate
            : observationsForSession

        return candidates
            .max {
                if $0.revision != $1.revision { return $0.revision < $1.revision }
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString < $1.id.uuidString
            }
    }

    static func makeReadinessObservation(
        sessionId: UUID,
        template: CycleTemplate,
        day: CycleDay,
        inputs: [MuscleGroup: MuscleReadinessInput],
        eagerness: EagernessLevel = .eager,
        existing: [FixedCycleReadinessObservation],
        now: Date = .now,
        calendar: Calendar = .current,
        timeZone: TimeZone = .current
    ) throws -> FixedCycleReadinessObservation {
        let dateKey = localDateKey(for: now, calendar: calendar)
        let responses = try readinessMuscles(for: template, targeting: day).map { muscle -> FixedCycleReadinessResponse in
            guard let value = inputs[muscle] else {
                throw FixedCycleWorkoutError.incompleteReadiness(muscle)
            }
            return FixedCycleReadinessResponse(
                muscle: muscle,
                soreness: value.soreness,
                connectiveTissuePain: value.connectiveTissuePain,
                eagerness: nil
            )
        }
        let revision = existing
            .filter { $0.sessionId == sessionId && $0.localDateKey == dateKey }
            .map(\.revision)
            .max()
            .map { $0 + 1 } ?? 1
        return FixedCycleReadinessObservation(
            sessionId: sessionId,
            localDateKey: dateKey,
            timeZoneIdentifier: timeZone.identifier,
            revision: revision,
            createdAt: now,
            systemicEagerness: eagerness,
            responses: responses
        )
    }

    static func canExecute(
        sessionId: UUID,
        now: Date,
        observations: [FixedCycleReadinessObservation],
        calendar: Calendar = .current
    ) -> Bool {
        latestObservation(
            sessionId: sessionId,
            localDateKey: localDateKey(for: now, calendar: calendar),
            observations: observations
        ) != nil
    }

    static func hasQualifyingSet(sessionId: UUID, entries: [SetEntry]) -> Bool {
        entries.contains {
            $0.sessionId == sessionId && $0.isLocked && $0.reps > 0
        }
    }

    /// Each cluster's explicit completion action may record all prescribed
    /// rows as skipped. Finishing the workout requires at least one completed
    /// cluster, and merely opening a draft never advances rotation state.
    static func canIntentionallyComplete(
        sessionId: UUID,
        entries: [SetEntry],
        isClusteredProgram: Bool,
        hasCompletedCluster: Bool = false
    ) -> Bool {
        isClusteredProgram
            ? hasCompletedCluster
            : hasQualifyingSet(sessionId: sessionId, entries: entries)
    }

    static func uncompletedClustersWithEnteredWork(
        sessionId: UUID,
        entries: [SetEntry],
        selections: [FixedCycleClusterProgramService.Selection],
        occurrences: [ClusterOccurrenceRecord],
        preferences: [ClusterExercisePreference] = [],
        clusterOverrides: [ClusterExerciseOccurrenceOverride] = []
    ) -> [FixedCycleClusterProgramService.Cluster] {
        let completedClusterIDs: Set<String> = Set(
            occurrences.compactMap { occurrence in
                guard occurrence.sessionId == sessionId,
                      FixedCycleClusterProgramService.supports(programVersionID: occurrence.programVersionID) else {
                    return nil
                }
                return occurrence.clusterID
            }
        )
        return selections.compactMap { selection in
            guard !completedClusterIDs.contains(selection.cluster.rawValue) else { return nil }
            let exerciseIDs = Set(FixedCycleClusterProgramService.resolvedSlots(
                selection: selection,
                sessionId: sessionId,
                preferences: preferences,
                overrides: clusterOverrides
            ).map(\.exerciseId))
            return hasQualifyingSet(
                sessionId: sessionId,
                exerciseIds: exerciseIDs,
                entries: entries
            ) ? selection.cluster : nil
        }
    }

    static func validateClusteredFinish(
        sessionId: UUID,
        entries: [SetEntry],
        selections: [FixedCycleClusterProgramService.Selection],
        occurrences: [ClusterOccurrenceRecord],
        preferences: [ClusterExercisePreference] = [],
        clusterOverrides: [ClusterExerciseOccurrenceOverride] = []
    ) throws {
        let clusters = uncompletedClustersWithEnteredWork(
            sessionId: sessionId,
            entries: entries,
            selections: selections,
            occurrences: occurrences,
            preferences: preferences,
            clusterOverrides: clusterOverrides
        )
        guard clusters.isEmpty else {
            throw FixedCycleWorkoutError.uncompletedClusterWork(clusters)
        }
    }

    static func completedClusterExerciseIds(
        sessionId: UUID,
        occurrences: [ClusterOccurrenceRecord]
    ) -> Set<UUID> {
        Set(
            occurrences
                .filter { $0.sessionId == sessionId }
                .flatMap(\.exerciseSnapshots)
                .filter { $0.completionStatus == .performed }
                .map(\.exerciseId)
        )
    }

    static func retainedCompletedClusterEntries(
        sessionId: UUID,
        entries: [SetEntry],
        occurrences: [ClusterOccurrenceRecord],
        uncompletedClusterExerciseIds: Set<UUID> = []
    ) -> [SetEntry] {
        let completedExerciseIds = completedClusterExerciseIds(
            sessionId: sessionId,
            occurrences: occurrences
        ).subtracting(uncompletedClusterExerciseIds)
        return entries.filter {
            $0.sessionId == sessionId
                && $0.isLocked
                && $0.reps > 0
                && completedExerciseIds.contains($0.exerciseId)
        }
    }

    static func draftSetCount(
        defaultSetCount: Int,
        effort: ExerciseEffortLookupResult?
    ) -> Int {
        return effort?.isProgressionPrefillEligible == true
            ? max(1, effort?.rows.count ?? defaultSetCount)
            : max(1, defaultSetCount)
    }

    static func hasQualifyingSet(
        sessionId: UUID,
        exerciseIds: Set<UUID>,
        entries: [SetEntry]
    ) -> Bool {
        entries.contains {
            $0.sessionId == sessionId
                && exerciseIds.contains($0.exerciseId)
                && $0.isLocked
                && $0.reps > 0
        }
    }

    /// A persistent template removal may take effect immediately while locked
    /// work from the current occurrence must remain visible in final history.
    /// Stage the whole pre-edit occurrence once so relaunch and export retry do
    /// not depend on the later template shape.
    static func stageOccurrenceSnapshotsIfNeeded(
        sessionId: UUID,
        day: CycleDay,
        exercises: [Exercise],
        existingSnapshots: [FixedCycleExerciseSnapshot],
        modelContext: ModelContext
    ) {
        guard !existingSnapshots.contains(where: { $0.sessionId == sessionId }) else { return }
        let exercisesById = Dictionary(uniqueKeysWithValues: exercises.map { ($0.id, $0) })
        for slot in CycleOrdering.sortedSlots(day.slots) {
            guard let exercise = exercisesById[slot.exerciseId] else { continue }
            modelContext.insert(
                FixedCycleExerciseSnapshot(
                    sessionId: sessionId,
                    position: slot.position,
                    exerciseId: exercise.id,
                    exerciseName: exercise.name,
                    muscle: slot.muscle,
                    statusRawValue: "planned"
                )
            )
        }
    }

    static func prefillEffort(
        exerciseId: UUID,
        session: Session,
        adaptiveSessions: [AdaptiveWorkoutSession],
        adaptiveSetEntries: [AdaptiveSetEntry],
        rotationSessions: [Session],
        rotationSetEntries: [SetEntry],
        progressionKey: String? = nil,
        progressionOccurrences: [ClusterOccurrenceRecord] = [],
        resistanceRequirement: ResistanceProfileLookupRequirement = .notApplicable,
        resistanceProfiles: [ExerciseResistanceProfile] = [],
        exercises: [Exercise] = [],
        historyIndex: ExerciseEffortHistoryIndex? = nil
    ) -> ExerciseEffortLookupResult? {
        ExerciseEffortLookupService.fixedCycleEffort(
            exerciseId: exerciseId,
            cycleInstanceId: session.cycleInstanceId,
            cycleDayIndex: session.cycleDayIndex,
            excludingSessionId: session.id,
            adaptiveSessions: adaptiveSessions,
            adaptiveSetEntries: adaptiveSetEntries,
            rotationSessions: rotationSessions,
            rotationSetEntries: rotationSetEntries,
            progressionKey: progressionKey,
            progressionOccurrences: progressionOccurrences,
            resistanceRequirement: resistanceRequirement,
            resistanceProfiles: resistanceProfiles,
            exercises: exercises,
            historyIndex: historyIndex
        )
    }

    static func replaceExercise(
        slot: CycleSlot,
        currentExerciseId: UUID? = nil,
        with exercise: Exercise,
        sessionId: UUID,
        entries: [SetEntry],
        slotOverrides: [SessionSlotOverride] = [],
        modelContext: ModelContext
    ) throws {
        let replacedExerciseId = currentExerciseId ?? slot.exerciseId
        guard replacedExerciseId != exercise.id else { return }
        let current = entries.filter {
            $0.sessionId == sessionId && $0.exerciseId == replacedExerciseId
        }
        guard !current.contains(where: { $0.isLocked && $0.reps > 0 }) else {
            throw FixedCycleWorkoutError.cannotReplacePerformedExercise
        }
        for entry in current { modelContext.delete(entry) }
        for occurrenceOverride in slotOverrides where
            occurrenceOverride.sessionId == sessionId
                && occurrenceOverride.slotPosition == slot.position {
            modelContext.delete(occurrenceOverride)
        }
        slot.exerciseId = exercise.id
    }

    static func applyClusterSubstitution(
        scope: ClusterExerciseSwapScope,
        sessionId: UUID,
        template: CycleTemplate,
        activeSelections: [FixedCycleClusterProgramService.Selection],
        selection: FixedCycleClusterProgramService.Selection,
        slot: CycleSlot,
        currentExerciseId: UUID,
        replacementExerciseId: UUID,
        entries: [SetEntry],
        preferences: [ClusterExercisePreference],
        overrides: [ClusterExerciseOccurrenceOverride],
        modelContext: ModelContext,
        now: Date = .now
    ) throws {
        guard currentExerciseId != replacementExerciseId else { return }
        let currentEntries = entries.filter {
            $0.sessionId == sessionId && $0.exerciseId == currentExerciseId
        }
        guard !currentEntries.contains(where: { $0.isLocked && $0.reps > 0 }) else {
            throw FixedCycleWorkoutError.cannotReplacePerformedExercise
        }
        let preferenceKey = ClusterExercisePreference.key(
            programVersionID: selection.programVersionID,
            templateDayPosition: selection.day.position,
            slotPosition: slot.position
        )
        let overrideKey = ClusterExerciseOccurrenceOverride.key(
            sessionId: sessionId,
            programVersionID: selection.programVersionID,
            templateDayPosition: selection.day.position,
            slotPosition: slot.position
        )
        var projectedPreferences = FixedCycleClusterProgramService
            .persistentExerciseIDsByKey(preferences: preferences, programVersionID: selection.programVersionID)
        var projectedOverrides = exerciseIDsByOverrideKey(
            sessionId: sessionId,
            overrides: overrides
        )
        switch scope {
        case .workoutOnly:
            projectedOverrides[overrideKey] = replacementExerciseId
        case .exactSlotGoingForward:
            projectedPreferences[preferenceKey] = replacementExerciseId
            projectedOverrides.removeValue(forKey: overrideKey)
            do {
                try FixedCycleClusterProgramService.validatePersistentExercisePreferences(
                    template: template,
                    exerciseIDsByPreferenceKey: projectedPreferences
                )
            } catch FixedCycleClusterProgramService.ProgramError.exerciseCollision {
                throw FixedCycleWorkoutError.exerciseAlreadyExists
            }
        }
        try validateActiveClusterExerciseIDs(
            selections: activeSelections,
            sessionId: sessionId,
            preferenceExerciseIDsByKey: projectedPreferences,
            overrideExerciseIDsByKey: projectedOverrides
        )

        currentEntries.forEach(modelContext.delete)

        switch scope {
        case .workoutOnly:
            if let existing = overrides.first(where: { $0.key == overrideKey }) {
                existing.exerciseId = replacementExerciseId
                existing.createdAt = now
            } else {
                modelContext.insert(
                    ClusterExerciseOccurrenceOverride(
                        sessionId: sessionId,
                        programVersionID: selection.programVersionID,
                        templateDayPosition: selection.day.position,
                        slotPosition: slot.position,
                        exerciseId: replacementExerciseId,
                        createdAt: now
                    )
                )
            }
        case .exactSlotGoingForward:
            if let existing = preferences.first(where: { $0.key == preferenceKey }) {
                existing.exerciseId = replacementExerciseId
                existing.updatedAt = now
            } else {
                modelContext.insert(
                    ClusterExercisePreference(
                        programVersionID: selection.programVersionID,
                        templateDayPosition: selection.day.position,
                        slotPosition: slot.position,
                        exerciseId: replacementExerciseId,
                        updatedAt: now
                    )
                )
            }
            overrides.filter { $0.key == overrideKey }.forEach(modelContext.delete)
        }
    }

    static func resetClusterSlotToProgramDefault(
        sessionId: UUID,
        template: CycleTemplate,
        activeSelections: [FixedCycleClusterProgramService.Selection],
        selection: FixedCycleClusterProgramService.Selection,
        slot: CycleSlot,
        currentExerciseId: UUID,
        entries: [SetEntry],
        preferences: [ClusterExercisePreference],
        overrides: [ClusterExerciseOccurrenceOverride],
        modelContext: ModelContext
    ) throws {
        let currentEntries = entries.filter {
            $0.sessionId == sessionId && $0.exerciseId == currentExerciseId
        }
        guard !currentEntries.contains(where: { $0.isLocked && $0.reps > 0 }) else {
            throw FixedCycleWorkoutError.cannotReplacePerformedExercise
        }
        let preferenceKey = ClusterExercisePreference.key(
            programVersionID: selection.programVersionID,
            templateDayPosition: selection.day.position,
            slotPosition: slot.position
        )
        let overrideKey = ClusterExerciseOccurrenceOverride.key(
            sessionId: sessionId,
            programVersionID: selection.programVersionID,
            templateDayPosition: selection.day.position,
            slotPosition: slot.position
        )
        var projectedPreferences = FixedCycleClusterProgramService
            .persistentExerciseIDsByKey(preferences: preferences, programVersionID: selection.programVersionID)
        var projectedOverrides = exerciseIDsByOverrideKey(
            sessionId: sessionId,
            overrides: overrides
        )
        projectedPreferences.removeValue(forKey: preferenceKey)
        projectedOverrides.removeValue(forKey: overrideKey)
        do {
            try FixedCycleClusterProgramService.validatePersistentExercisePreferences(
                template: template,
                exerciseIDsByPreferenceKey: projectedPreferences
            )
        } catch FixedCycleClusterProgramService.ProgramError.exerciseCollision {
            throw FixedCycleWorkoutError.exerciseAlreadyExists
        }
        try validateActiveClusterExerciseIDs(
            selections: activeSelections,
            sessionId: sessionId,
            preferenceExerciseIDsByKey: projectedPreferences,
            overrideExerciseIDsByKey: projectedOverrides
        )

        currentEntries.forEach(modelContext.delete)
        preferences.filter { $0.key == preferenceKey }.forEach(modelContext.delete)
        overrides.filter { $0.key == overrideKey }.forEach(modelContext.delete)
    }

    private static func exerciseIDsByOverrideKey(
        sessionId: UUID,
        overrides: [ClusterExerciseOccurrenceOverride]
    ) -> [String: UUID] {
        Dictionary(
            overrides
                .filter {
                    $0.sessionId == sessionId
                        && FixedCycleClusterProgramService.supports(programVersionID: $0.programVersionID)
                }
                .map { ($0.key, $0.exerciseId) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private static func validateActiveClusterExerciseIDs(
        selections: [FixedCycleClusterProgramService.Selection],
        sessionId: UUID,
        preferenceExerciseIDsByKey: [String: UUID],
        overrideExerciseIDsByKey: [String: UUID]
    ) throws {
        guard selections.count == FixedCycleClusterProgramService.Cluster.allCases.count,
              Set(selections.map(\.cluster)) == Set(
                  FixedCycleClusterProgramService.Cluster.allCases
              ) else {
            throw FixedCycleClusterProgramService.ProgramError.invalidClusterContext
        }
        let exerciseIDs = selections.flatMap { selection in
            CycleOrdering.sortedSlots(selection.day.slots).map { slot in
                let preferenceKey = ClusterExercisePreference.key(
                    programVersionID: selection.programVersionID,
                    templateDayPosition: selection.day.position,
                    slotPosition: slot.position
                )
                let overrideKey = ClusterExerciseOccurrenceOverride.key(
                    sessionId: sessionId,
                    programVersionID: selection.programVersionID,
                    templateDayPosition: selection.day.position,
                    slotPosition: slot.position
                )
                return overrideExerciseIDsByKey[overrideKey]
                    ?? preferenceExerciseIDsByKey[preferenceKey]
                    ?? slot.exerciseId
            }
        }
        guard Set(exerciseIDs).count == exerciseIDs.count else {
            throw FixedCycleWorkoutError.exerciseAlreadyExists
        }
    }

    @discardableResult
    static func addMovement(
        exercise: Exercise,
        to day: CycleDay,
        sessionId: UUID,
        defaultSetCount: Int,
        modelContext: ModelContext
    ) throws -> CycleSlot {
        let ordered = CycleOrdering.sortedSlots(day.slots)
        guard !ordered.contains(where: {
            $0.muscle == exercise.primaryMuscle && $0.exerciseId == exercise.id
        }) else {
            throw FixedCycleWorkoutError.exerciseAlreadyExists
        }
        let insertion = (ordered.lastIndex(where: { $0.muscle == exercise.primaryMuscle })
            .map { $0 + 1 }) ?? ordered.count
        for index in insertion..<ordered.count {
            ordered[index].position += 1
        }
        let slot = CycleSlot(
            position: insertion,
            muscle: exercise.primaryMuscle,
            exerciseId: exercise.id,
            defaultSetCount: max(1, defaultSetCount)
        )
        day.slots.append(slot)
        return slot
    }

    static func skipExercise(
        slot: CycleSlot,
        sessionId: UUID,
        reasonCode: String,
        entries: [SetEntry],
        existingOverrides: [FixedCycleOccurrenceOverride],
        modelContext: ModelContext
    ) {
        guard !existingOverrides.contains(where: {
            $0.sessionId == sessionId
                && $0.kind == .skipExercise
                && $0.slotPosition == slot.position
        }) else { return }
        for entry in entries where
            entry.sessionId == sessionId && entry.exerciseId == slot.exerciseId {
            modelContext.delete(entry)
        }
        modelContext.insert(
            FixedCycleOccurrenceOverride(
                sessionId: sessionId,
                kind: .skipExercise,
                slotPosition: slot.position,
                exerciseId: slot.exerciseId,
                muscle: slot.muscle,
                reasonCode: reasonCode
            )
        )
    }

    static func skipMuscle(
        muscle: MuscleGroup,
        day: CycleDay,
        sessionId: UUID,
        reasonCode: String,
        entries: [SetEntry],
        existingOverrides: [FixedCycleOccurrenceOverride],
        modelContext: ModelContext
    ) {
        guard !existingOverrides.contains(where: {
            $0.sessionId == sessionId && $0.kind == .skipMuscle && $0.muscle == muscle
        }) else { return }
        let ids = Set(day.slots.filter { $0.muscle == muscle }.map(\.exerciseId))
        for entry in entries where entry.sessionId == sessionId && ids.contains(entry.exerciseId) {
            modelContext.delete(entry)
        }
        modelContext.insert(
            FixedCycleOccurrenceOverride(
                sessionId: sessionId,
                kind: .skipMuscle,
                muscle: muscle,
                reasonCode: reasonCode
            )
        )
    }

    static func removeExercisePersistently(
        slot: CycleSlot,
        from day: CycleDay,
        sessionId: UUID,
        entries: [SetEntry],
        modelContext: ModelContext
    ) {
        let current = entries.filter {
            $0.sessionId == sessionId && $0.exerciseId == slot.exerciseId
        }
        if !current.contains(where: { $0.isLocked && $0.reps > 0 }) {
            for entry in current { modelContext.delete(entry) }
        }
        day.slots.removeAll { $0 === slot }
        modelContext.delete(slot)
        normalizePositions(day)
    }

    static func removeMusclePersistently(
        muscle: MuscleGroup,
        from day: CycleDay,
        sessionId: UUID,
        entries: [SetEntry],
        modelContext: ModelContext
    ) {
        let slots = day.slots.filter { $0.muscle == muscle }
        for slot in slots {
            removeExercisePersistently(
                slot: slot,
                from: day,
                sessionId: sessionId,
                entries: entries,
                modelContext: modelContext
            )
        }
    }

    private static func normalizePositions(_ day: CycleDay) {
        for (index, slot) in CycleOrdering.sortedSlots(day.slots).enumerated() {
            slot.position = index
        }
    }
}

struct WorkoutView: View {
    @Environment(\.modelContext) private var modelContext

    @Query private var exercises: [Exercise]
    @Query private var templates: [CycleTemplate]
    @Query private var activeCycles: [ActiveCycleInstance]
    @Query(sort: \Session.createdAt, order: .reverse) private var sessions: [Session]
    @Query private var setEntries: [SetEntry]
    @Query private var slotOverrides: [SessionSlotOverride]
    @Query private var trainingPreferences: [TrainingPreference]
    @Query private var adaptiveSessions: [AdaptiveWorkoutSession]
    @Query private var adaptiveSetEntries: [AdaptiveSetEntry]
    @Query private var fixedReadiness: [FixedCycleReadinessObservation]
    @Query private var fixedOverrides: [FixedCycleOccurrenceOverride]
    @Query private var fixedSnapshots: [FixedCycleExerciseSnapshot]
    @Query private var clusterRotationStates: [ClusterRotationState]
    @Query private var clusterOccurrences: [ClusterOccurrenceRecord]
    @Query private var clusterExercisePreferences: [ClusterExercisePreference]
    @Query private var clusterExerciseOverrides: [ClusterExerciseOccurrenceOverride]
    @Query private var resistanceProfiles: [ExerciseResistanceProfile]

    @State private var errorMessage: String?
    @State private var finishBlockedClusters: [FixedCycleClusterProgramService.Cluster] = []
    @State private var scrollToCluster: String?
    @State private var draftExportTask: Task<Void, Never>?
    @State private var draftExportGeneration = 0
    @State private var entryBufferCoordinator = FixedCycleEntryBufferCoordinator()
    @State private var swapContext: SwapContext?
    @State private var pendingClusterSwap: PendingClusterSwap?
    @State private var addMovementContext: AddMovementContext?
    @State private var historyContext: ExerciseHistoryContext?
    @State private var readinessInputs: [MuscleGroup: MuscleReadinessInput] = [:]
    @State private var systemicEagerness: EagernessLevel = .eager
    @State private var observedLocalDateKey = FixedCycleWorkoutService.localDateKey(for: .now)
    @State private var pendingFixedMutation: PendingFixedMutation?
    @State private var pendingSkipContext: SkipContext?
    /// Bumped after a cluster or workout completes so the device confirms the
    /// save with a success haptic at the moment it lands.
    @State private var completionFeedbackTick = 0
    /// Drives the one-time celebration on the completion screen.
    @State private var celebratedSessionId: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let dateRefresh = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    private var trainingMode: TrainingMode {
        TrainingModeService.resolvedMode(preferences: trainingPreferences)
    }

    private var activeCycle: ActiveCycleInstance? {
        OpenLiftStateResolver.activeCycle(
            activeCycles: activeCycles,
            templates: templates,
            sessions: sessions,
            latestExport: nil,
            preferredTemplateId: UserDefaults.standard.string(forKey: "openlift.lastActivatedTemplateId")
                .flatMap(UUID.init(uuidString:))
        )
    }

    private var activeTemplate: CycleTemplate? {
        OpenLiftStateResolver.activeTemplate(
            activeCycles: activeCycles,
            templates: templates,
            sessions: sessions,
            latestExport: nil,
            preferredTemplateId: UserDefaults.standard.string(forKey: "openlift.lastActivatedTemplateId")
                .flatMap(UUID.init(uuidString:))
        )
    }

    private var draftSession: Session? {
        OpenLiftStateResolver.preferredDraftSession(
            sessions: sessions,
            activeCycle: activeCycle
        )
    }

    private var completedFixedSessionToday: Session? {
        FixedCycleWorkoutService.completedFixedSession(
            on: .now,
            sessions: sessions
        )
    }

    private var activeDay: CycleDay? {
        guard let cycle = activeCycle, let template = activeTemplate else { return nil }
        guard !FixedCycleClusterProgramService.isProgramTemplate(template) else { return nil }
        let orderedDays = CycleOrdering.sortedDays(template.days)
        guard cycle.currentDayIndex >= 0, cycle.currentDayIndex < orderedDays.count else { return nil }
        return orderedDays[cycle.currentDayIndex]
    }

    private var clusterSelections: [FixedCycleClusterProgramService.Selection] {
        guard let template = activeTemplate, let cycle = activeCycle else { return [] }
        return (try? FixedCycleClusterProgramService.selections(
            template: template,
            cycleInstanceId: cycle.id,
            states: clusterRotationStates
        )) ?? []
    }

    private var readinessDay: CycleDay? {
        if let activeTemplate,
           FixedCycleClusterProgramService.isProgramTemplate(activeTemplate) {
            // Fixed Cycle readiness already appends every other muscle used by
            // the template, so one current cluster day safely seeds the stable
            // ordering without manufacturing transient SwiftData models.
            return clusterSelections.first?.day
        }
        return activeDay
    }

    private var latestFixedReadiness: FixedCycleReadinessObservation? {
        guard let draftSession else { return nil }
        return FixedCycleWorkoutService.latestObservation(
            sessionId: draftSession.id,
            localDateKey: observedLocalDateKey,
            observations: fixedReadiness
        )
    }

    private var isFixedExecutionEnabled: Bool {
        latestFixedReadiness != nil
    }

    private var pendingFixedReadiness: (session: Session, template: CycleTemplate, day: CycleDay)? {
        guard completedFixedSessionToday == nil, latestFixedReadiness == nil,
              let draftSession, let activeTemplate, let readinessDay else { return nil }
        return (draftSession, activeTemplate, readinessDay)
    }

    var body: some View {
        Group {
            if trainingMode == .adaptive {
                AdaptiveWorkoutView()
            } else {
                rotationWorkoutContent
            }
        }
        .sensoryFeedback(.success, trigger: completionFeedbackTick)
        .sheet(item: $swapContext) { context in
            let currentExercise = exercises.first(where: { $0.id == context.currentExerciseId })
            ExerciseSwapSheet(
                currentExercise: currentExercise,
                exercises: exercises,
                slotMuscle: context.slot.muscle,
                navigationTitle: "Replace Exercise in \(context.dayLabel)",
                onSelect: { selected in
                    if let selection = context.clusterSelection {
                        pendingClusterSwap = PendingClusterSwap(
                            sessionId: context.sessionId,
                            selection: selection,
                            slot: context.slot,
                            currentExerciseId: context.currentExerciseId,
                            replacementExerciseId: selected.id,
                            replacementName: selected.name
                        )
                    } else {
                        applySwap(
                            sessionId: context.sessionId,
                            slot: context.slot,
                            fromExerciseId: context.currentExerciseId,
                            toExerciseId: selected.id
                        )
                    }
                    swapContext = nil
                },
                onCreate: { name, muscle, type, equipment in
                    if let selection = context.clusterSelection {
                        createExerciseForClusterSwap(
                            sessionId: context.sessionId,
                            selection: selection,
                            slot: context.slot,
                            currentExerciseId: context.currentExerciseId,
                            name: name,
                            muscle: muscle,
                            type: type,
                            equipment: equipment
                        )
                    } else {
                        createExerciseAndSwap(
                            sessionId: context.sessionId,
                            slot: context.slot,
                            fromExerciseId: context.currentExerciseId,
                            name: name,
                            muscle: muscle,
                            type: type,
                            equipment: equipment
                        )
                    }
                    swapContext = nil
                }
            )
        }
        .sheet(item: $addMovementContext) { context in
            ExerciseSwapSheet(
                currentExercise: nil,
                exercises: exercises,
                slotMuscle: context.defaultMuscle,
                navigationTitle: "Add Movement to \(context.day.label)",
                onSelect: { selected in
                    addPersistentMovement(selected, day: context.day, sessionId: context.sessionId)
                    addMovementContext = nil
                },
                onCreate: { name, muscle, type, equipment in
                    createExerciseAndAdd(
                        name: name,
                        muscle: muscle,
                        type: type,
                        equipment: equipment,
                        day: context.day,
                        sessionId: context.sessionId
                    )
                    addMovementContext = nil
                }
            )
        }
        .sheet(item: $historyContext) { context in
            ExerciseHistorySheet(
                exerciseName: context.exerciseName,
                showsResistanceProfile: exercises.first(where: { $0.id == context.exerciseId })?
                    .equipment.supportsResistanceProfile == true,
                efforts: recentEfforts(exerciseId: context.exerciseId, exerciseName: context.exerciseName)
            )
        }
        .task(id: trainingMode) {
            guard trainingMode == .rotation else { return }
            await prepareWorkoutState()
        }
        .onReceive(dateRefresh) { now in
            handleDateRefresh(now)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            handleDateRefresh(.now)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            handleDateRefresh(.now)
        }
        .alert(finishBlockedClusters.isEmpty ? "Workout Needs Attention" : "Complete Entered Clusters", isPresented: .constant(errorMessage != nil), actions: {
            ForEach(finishBlockedClusters, id: \.rawValue) { cluster in
                Button("Review \(cluster.displayName)") {
                    scrollToCluster = cluster.rawValue
                    errorMessage = nil
                    finishBlockedClusters = []
                }
            }
            Button("OK") { errorMessage = nil; finishBlockedClusters = [] }
        }, message: {
            Text(errorMessage ?? "Unknown error")
        })
        .alert(
            pendingFixedMutation?.title ?? "Confirm Change",
            isPresented: Binding(
                get: { pendingFixedMutation != nil },
                set: { if !$0 { pendingFixedMutation = nil } }
            )
        ) {
            if let pendingFixedMutation {
                Button(pendingFixedMutation.confirmationLabel, role: .destructive) {
                    applyPendingFixedMutation(pendingFixedMutation)
                }
            }
            Button("Cancel", role: .cancel) {
                pendingFixedMutation = nil
            }
        } message: {
            Text(pendingFixedMutation?.message ?? "")
        }
        .confirmationDialog(
            pendingSkipContext?.title ?? "Skip for Today?",
            isPresented: Binding(
                get: { pendingSkipContext != nil },
                set: { if !$0 { pendingSkipContext = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let pendingSkipContext {
                Button("Recovery") {
                    applyPendingSkip(pendingSkipContext, reasonCode: "recovery")
                }
                Button("Time") {
                    applyPendingSkip(pendingSkipContext, reasonCode: "time")
                }
                Button("Equipment") {
                    applyPendingSkip(pendingSkipContext, reasonCode: "equipment")
                }
                Button("Other") {
                    applyPendingSkip(pendingSkipContext, reasonCode: "user_choice")
                }
            }
            Button("Cancel", role: .cancel) {
                pendingSkipContext = nil
            }
        } message: {
            Text(pendingSkipContext?.message ?? "")
        }
        .confirmationDialog(
            pendingClusterSwap.map { "Use \($0.replacementName) where?" } ?? "Choose Swap Scope",
            isPresented: Binding(
                get: { pendingClusterSwap != nil },
                set: { if !$0 { pendingClusterSwap = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let pendingClusterSwap {
                Button("This Workout Only") {
                    applyClusterSwap(pendingClusterSwap, scope: .workoutOnly)
                }
                Button("This Rotation Slot Going Forward") {
                    applyClusterSwap(pendingClusterSwap, scope: .exactSlotGoingForward)
                }
            }
            Button("Cancel", role: .cancel) { pendingClusterSwap = nil }
        } message: {
            Text("Going forward changes only this exact program day and slot; the reserved template stays unchanged.")
        }
    }

    private var rotationWorkoutContent: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            List {
                if let completedFixedSessionToday {
                    fixedCompletionSummary(
                        session: completedFixedSessionToday,
                        nextDay: activeDay
                    )
                } else if let draftSession, let activeTemplate {
                    if latestFixedReadiness == nil, let readinessDay {
                        if FixedCycleClusterProgramService.isProgramTemplate(activeTemplate) {
                            workoutHero(session: nil, groups: [])
                        }
                        fixedReadinessEntry(
                            session: draftSession,
                            template: activeTemplate,
                            day: readinessDay
                        )
                    } else if let latestFixedReadiness {
                        if FixedCycleClusterProgramService.isProgramTemplate(activeTemplate) {
                            clusteredDraftSections(
                                session: draftSession,
                                readiness: latestFixedReadiness
                            )
                        } else if let activeDay {
                        Section {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("\(activeDay.label) · Draft session")
                                    .font(.title2.bold())
                                    .fontDesign(.rounded)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                WeekStrip(consistency: trainingConsistency)
                            }
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                Theme.heroBackground,
                                in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                            )
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                        }

                        let cautionMuscles = FixedCycleWorkoutService.cautionMuscles(
                            for: activeDay,
                            readiness: latestFixedReadiness
                        )
                        if !cautionMuscles.isEmpty {
                            Text(
                                "Caution: \(cautionMuscles.map(\.displayName).joined(separator: ", "))"
                            )
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.caution)
                        }

                        let historyIndex = makeHistoryIndex(excludingDraft: draftSession.id)
                        let profileSnapshots = ResistanceProfileService.snapshots(resistanceProfiles)
                        let draftEntries = draftEntriesByExercise(sessionId: draftSession.id)
                        ForEach(resolvedSlots(for: activeDay, sessionId: draftSession.id)) { resolved in
                            let resolvedExercise = exercises.first(where: { $0.id == resolved.exerciseId })
                            let source = prefillEffort(
                                exerciseId: resolved.exerciseId,
                                session: draftSession,
                                historyIndex: historyIndex
                            )
                            let resistanceProfile = try? ResistanceProfileService.profile(
                                workoutKind: .fixed,
                                sessionId: draftSession.id,
                                exerciseId: resolved.exerciseId,
                                occurrenceId: nil,
                                in: resistanceProfiles
                            )
                            ExerciseSection(
                                slot: resolved.slot,
                                exercise: resolvedExercise,
                                entries: draftEntries[resolved.exerciseId] ?? [],
                                isExecutionEnabled: isFixedExecutionEnabled,
                                prefillSource: source.map { $0.compactSummary(exerciseId: resolved.exerciseId, name: resolvedExercise?.name) },
                                resistanceProfile: resistanceProfile.map(
                                    ResistanceProfileService.snapshot
                                ),
                                resistanceProfiles: profileSnapshots,
                                sessionId: draftSession.id,
                                bufferCoordinator: entryBufferCoordinator,
                                allowsProgramEdits: true,
                                onAddSet: { addSet(for: resolved.exerciseId, sessionId: draftSession.id) },
                                onRemoveSet: { removeSet(for: resolved.exerciseId, sessionId: draftSession.id) },
                                onSwap: {
                                    swapContext = SwapContext(
                                        sessionId: draftSession.id,
                                        slot: resolved.slot,
                                        currentExerciseId: resolved.exerciseId,
                                        dayLabel: activeDay.label,
                                        clusterSelection: nil
                                    )
                                },
                                onHistory: {
                                    guard let resolvedExercise else { return }
                                    historyContext = ExerciseHistoryContext(
                                        exerciseId: resolvedExercise.id,
                                        exerciseName: resolvedExercise.name
                                    )
                                },
                                onSkipToday: {
                                    pendingSkipContext = SkipContext(
                                        sessionId: draftSession.id,
                                        day: activeDay,
                                        slot: resolved.slot,
                                        exerciseName: resolvedExercise?.name ?? "Exercise",
                                        scope: .exercise
                                    )
                                },
                                onSkipMuscleToday: {
                                    pendingSkipContext = SkipContext(
                                        sessionId: draftSession.id,
                                        day: activeDay,
                                        slot: resolved.slot,
                                        exerciseName: resolvedExercise?.name ?? "Exercise",
                                        scope: .muscle
                                    )
                                },
                                onRemoveFuture: {
                                    pendingFixedMutation = .removeExercise(
                                        day: activeDay,
                                        slot: resolved.slot,
                                        sessionId: draftSession.id,
                                        exerciseName: resolvedExercise?.name ?? "exercise"
                                    )
                                },
                                onRemoveMuscleFuture: {
                                    pendingFixedMutation = .removeMuscle(
                                        day: activeDay,
                                        muscle: resolved.slot.muscle,
                                        sessionId: draftSession.id
                                    )
                                },
                                previousRows: source?.isComparable == true ? source?.rows : nil,
                                onEntryUpdated: { scheduleDraftExport() },
                                onError: { errorMessage = $0 }
                            )
                        }

                        let retained = retainedRemovedExercises(
                            sessionId: draftSession.id,
                            day: activeDay
                        )
                        if !retained.isEmpty {
                            Section("Completed Work Retained for This Workout") {
                                ForEach(retained) { exercise in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(exercise.displayName)
                                            .font(.headline)
                                        ForEach(entries(
                                            for: exercise.id,
                                            sessionId: draftSession.id
                                        ).filter { $0.isLocked && $0.reps > 0 }) { entry in
                                            Text(
                                                "S\(entry.setIndex) · \(GripperLoadPresentation.set(entry.weight, reps: entry.reps, exerciseId: exercise.id, name: exercise.name))"
                                            )
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }

                        let skipped = fixedOverrides.filter {
                            $0.sessionId == draftSession.id
                        }
                        if !skipped.isEmpty {
                            Section("Skipped This Workout") {
                                ForEach(skipped) { item in
                                    HStack {
                                        Text(skippedLabel(item))
                                        Spacer()
                                        Button("Restore") {
                                            restoreSkip(item, day: activeDay, sessionId: draftSession.id)
                                        }
                                    }
                                }
                            }
                        }

                        Section {
                            Button("Add Movement to \(activeDay.label)") {
                                addMovementContext = AddMovementContext(
                                    day: activeDay,
                                    sessionId: draftSession.id,
                                    defaultMuscle: CycleOrdering.sortedSlots(activeDay.slots).last?.muscle ?? .chest
                                )
                            }
                            .disabled(!isFixedExecutionEnabled)
                        }

                        Section {
                            Button {
                                finishWorkout()
                            } label: {
                                Text("Finish Workout")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .tint(Theme.done)
                            .disabled(!isFixedExecutionEnabled)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 16, trailing: 0))
                        }
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "No Workout",
                        systemImage: "figure.strengthtraining.traditional",
                        description: Text("Create or activate a cycle to start logging sets.")
                    )
                }
            }
            .onChange(of: scrollToCluster) { _, target in
                guard let target else { return }
                withAnimation { proxy.scrollTo("cluster.\(target)", anchor: .top) }
                scrollToCluster = nil
            }
            .scrollDismissesKeyboard(.immediately)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // All-clear days are one thumb tap: the submit button stays
                // pinned instead of sitting below every muscle's pickers.
                if let pending = pendingFixedReadiness {
                    Button {
                        submitReadiness(session: pending.session, template: pending.template, day: pending.day)
                    } label: {
                        Text("Submit Readiness")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("fixed.submitReadiness")
                    .sensoryFeedback(.impact(weight: .light), trigger: latestFixedReadiness?.id)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.bar)
                }
            }
            .navigationTitle("Workout")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        dismissKeyboard()
                    }
                }
            }
            }
        }
    }

    @ViewBuilder
    private func clusteredDraftSections(
        session: Session,
        readiness: FixedCycleReadinessObservation
    ) -> some View {
        let displayGroups = ClusterWorkoutDisplayGroup.make(
            selections: clusterSelections, sessionId: session.id, occurrences: clusterOccurrences
        )
        let historyIndex = makeHistoryIndex(excludingDraft: session.id)
        let profileSnapshots = ResistanceProfileService.snapshots(resistanceProfiles)
        let draftEntries = draftEntriesByExercise(sessionId: session.id)
        workoutHero(session: session, groups: displayGroups)
        ForEach(displayGroups) { group in
            let selection = group.selection
            let completed = FixedCycleClusterProgramService.occurrence(
                sessionID: session.id,
                cluster: selection.cluster,
                occurrences: clusterOccurrences
            )
            let displayedStep = completed.map {
                $0.positionIndex % FixedCycleClusterProgramService.rotationLength(selection.cluster, version: selection.programVersionID, definition: selection.definition)
            } ?? selection.effectiveStep
            let displayedSlots = FixedCycleClusterProgramService.resolvedSlots(
                selection: selection, sessionId: session.id,
                preferences: clusterExercisePreferences, overrides: clusterExerciseOverrides
            ).filter { group.includes($0.slot.muscle) }
            let snapshots = completed?.exerciseSnapshots.filter { group.includes($0.muscle) }
            let ids = Set(snapshots?.map(\.exerciseId) ?? displayedSlots.map(\.exerciseId))
            let progress = ClusterWorkoutProgress.make(
                sessionId: session.id, exerciseIds: ids, entries: setEntries, isCompleted: completed != nil
            )
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(group.title) · \(FixedCycleClusterProgramService.variantLabel(displayedStep))")
                                .font(.title2.bold())
                                .fontDesign(.rounded)
                                .accessibilityAddTraits(.isHeader)
                                .accessibilityIdentifier("workout.group.\(group.id)")
                            Text(progress.summary)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(completed != nil ? Theme.done : Color.secondary)
                                .contentTransition(.numericText())
                                .accessibilityIdentifier("workout.clusterState.\(group.stateAccessibilityID)")
                        }
                        Spacer(minLength: 8)
                        ProgressRing(
                            fraction: progress.availableSetCount > 0
                                ? Double(progress.completedSetCount) / Double(progress.availableSetCount)
                                : 0,
                            isComplete: completed != nil,
                            size: 40
                        )
                    }
                    if group.kind != .whole {
                        ThemeChip(
                            text: group.kind == .torso
                                ? "Linked with Arms · complete both from the Arms card"
                                : "Linked with Torso · log in any order",
                            systemImage: "link",
                            color: .secondary
                        )
                    }
                    if completed != nil {
                        let performed = (snapshots ?? []).filter {
                            $0.completionStatus == .performed
                        }
                        Text(
                            performed.isEmpty
                                ? "Done · all sets skipped"
                                : performed.map { ExerciseDisplayName.label($0.exerciseName) }.joined(separator: " · ")
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    } else {
                        let cautionMuscles = FixedCycleWorkoutService.cautionMuscles(
                            for: selection.day,
                            readiness: readiness
                        ).filter { group.includes($0) }
                        if !cautionMuscles.isEmpty {
                            ThemeChip(
                                text: "Caution: \(cautionMuscles.map(\.displayName).joined(separator: ", "))",
                                systemImage: "exclamationmark.triangle.fill",
                                color: Theme.caution
                            )
                        }
                    }
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 10, leading: 8, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
            }
            .listSectionSpacing(.compact)
            .id(group.anchor)

            if completed == nil {
                    ForEach(displayedSlots) { resolved in
                        let slot = resolved.slot
                        let exercise = exercises.first(where: { $0.id == resolved.exerciseId })
                        let key = resolved.progressionKey
                        let source = prefillEffort(
                            exerciseId: resolved.exerciseId,
                            session: session,
                            progressionKey: key,
                            historyIndex: historyIndex
                        )
                        let resistanceProfile = try? ResistanceProfileService.profile(
                            workoutKind: .fixed,
                            sessionId: session.id,
                            exerciseId: resolved.exerciseId,
                            occurrenceId: nil,
                            in: resistanceProfiles
                        )
                        let hasResettableClusterOverlay =
                            FixedCycleClusterProgramService.persistentPreference(
                                selection: selection,
                                slotPosition: slot.position,
                                preferences: clusterExercisePreferences
                            ) != nil
                            || FixedCycleClusterProgramService.occurrenceOverride(
                                sessionId: session.id,
                                selection: selection,
                                slotPosition: slot.position,
                                overrides: clusterExerciseOverrides
                            ) != nil
                        let loggingHints = clusterLoggingHints(
                            exerciseId: resolved.exerciseId, progressionKey: key, exerciseName: exercise?.name
                        )
                        ExerciseSection(
                            slot: slot,
                            exercise: exercise,
                            entries: draftEntries[resolved.exerciseId] ?? [],
                            isExecutionEnabled: isFixedExecutionEnabled,
                            prefillSource: source.map { $0.compactSummary(exerciseId: resolved.exerciseId, name: exercise?.name) },
                            resistanceProfile: resistanceProfile.map(ResistanceProfileService.snapshot),
                            resistanceProfiles: profileSnapshots,
                            sessionId: session.id,
                            bufferCoordinator: entryBufferCoordinator,
                            allowsProgramEdits: false,
                            allowsExerciseSwap: true,
                            swapAccessibilityID: "workout.swap.\(selection.cluster.rawValue).\(selection.day.position).\(slot.position)",
                            onAddSet: { addSet(for: resolved.exerciseId, sessionId: session.id) },
                            onRemoveSet: { removeSet(for: resolved.exerciseId, sessionId: session.id) },
                            onSwap: {
                                swapContext = SwapContext(
                                    sessionId: session.id,
                                    slot: slot,
                                    currentExerciseId: resolved.exerciseId,
                                    dayLabel: selection.day.label,
                                    clusterSelection: selection
                                )
                            },
                            onHistory: {
                                guard let exercise else { return }
                                historyContext = ExerciseHistoryContext(
                                    exerciseId: exercise.id,
                                    exerciseName: exercise.name
                                )
                            },
                            onSkipToday: {},
                            onSkipMuscleToday: {},
                            onRemoveFuture: {},
                            onRemoveMuscleFuture: {},
                            onResetToProgramDefault: hasResettableClusterOverlay ? {
                                resetClusterSlot(
                                    sessionId: session.id,
                                    selection: selection,
                                    slot: slot,
                                    currentExerciseId: resolved.exerciseId
                                )
                            } : nil,
                            loggingHints: loggingHints,
                            previousRows: source?.isComparable == true ? source?.rows : nil,
                            onEntryUpdated: { scheduleDraftExport() },
                            onError: { errorMessage = $0 }
                        )
                    }

                    if let completionTitle = group.completionTitle {
                        Section {
                            Button {
                                withAnimation(Theme.snappy) {
                                    completeCluster(selection, in: session)
                                }
                            } label: {
                                Label(completionTitle, systemImage: "checkmark.seal.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(!isFixedExecutionEnabled)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        }
                        .listSectionSpacing(.compact)
                    }
            }
        }

        let completedClusterCount = Set(
            clusterOccurrences.filter { $0.sessionId == session.id }.map(\.clusterID)
        ).count
        let lockedSetCount = setEntries.filter {
            $0.sessionId == session.id && $0.isLocked && $0.reps > 0
        }.count
        Section {
            VStack(spacing: 10) {
                Text(finishSummary(clusters: completedClusterCount, sets: lockedSetCount))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
                Button {
                    finishWorkout()
                } label: {
                    Text("Finish Workout")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(Theme.done)
                .disabled(
                    !isFixedExecutionEnabled
                        || !clusterOccurrences.contains(where: { $0.sessionId == session.id })
                )
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 16, trailing: 0))
        }
    }

    private func finishSummary(clusters: Int, sets: Int) -> String {
        guard clusters > 0 else { return "Complete a cluster to finish" }
        let setWord = sets == 1 ? "set" : "sets"
        return "\(clusters) of \(clusterSelections.count) clusters · \(sets) \(setWord) logged"
    }

    private var trainingConsistency: TrainingConsistency {
        let fixed = sessions.filter { $0.status == .completed }.compactMap(\.finishedAt)
        let adaptive = adaptiveSessions.filter { $0.status == .completed }.compactMap(\.finishedAt)
        return TrainingConsistency.make(completedDates: fixed + adaptive)
    }

    private func todayMuscleTitle(_ selections: [FixedCycleClusterProgramService.Selection]) -> String {
        var seen = Set<MuscleGroup>()
        var names: [String] = []
        for selection in selections {
            for slot in CycleOrdering.sortedSlots(selection.day.slots) where seen.insert(slot.muscle).inserted {
                names.append(slot.muscle.displayName)
            }
        }
        return names.joined(separator: " · ")
    }

    /// Today's plan at a glance: date, muscles, jump chips and the week so far.
    private func workoutHero(
        session: Session?,
        groups: [ClusterWorkoutDisplayGroup]
    ) -> some View {
        let dateText = Date.now.formatted(.dateTime.weekday(.wide).month(.wide).day())
        let muscles = todayMuscleTitle(clusterSelections)
        return Section {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(dateText)
                        .eyebrowStyle()
                        .accessibilityLabel(session == nil ? dateText : "\(dateText) · Draft session")
                    Text(muscles.isEmpty ? "Today's workout" : muscles)
                        .font(.title3.bold())
                        .fontDesign(.rounded)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let session, !groups.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(groups) { group in
                            heroChip(group: group, session: session)
                        }
                    }
                }
                WeekStrip(consistency: trainingConsistency)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Theme.heroBackground,
                in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
            )
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
        .listSectionSpacing(.compact)
    }

    private func heroChip(group: ClusterWorkoutDisplayGroup, session: Session) -> some View {
        let completed = FixedCycleClusterProgramService.occurrence(
            sessionID: session.id, cluster: group.selection.cluster, occurrences: clusterOccurrences
        )
        let liveIds = FixedCycleClusterProgramService.resolvedSlots(
            selection: group.selection, sessionId: session.id,
            preferences: clusterExercisePreferences, overrides: clusterExerciseOverrides
        ).filter { group.includes($0.slot.muscle) }.map(\.exerciseId)
        let frozenIds = completed?.exerciseSnapshots.filter { group.includes($0.muscle) }.map(\.exerciseId)
        let ids = Set(frozenIds ?? liveIds)
        let progress = ClusterWorkoutProgress.make(
            sessionId: session.id, exerciseIds: ids, entries: setEntries, isCompleted: completed != nil
        )
        let fraction = progress.availableSetCount > 0
            ? Double(progress.completedSetCount) / Double(progress.availableSetCount)
            : 0
        return Button {
            scrollToCluster = String(group.anchor.dropFirst("cluster.".count))
        } label: {
            HStack(spacing: 5) {
                ProgressRing(fraction: fraction, isComplete: completed != nil, size: 18, lineWidth: 3)
                Text(group.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Jump to \(group.title)")
    }

    private func clusterLoggingHints(
        exerciseId: UUID,
        progressionKey: String?,
        exerciseName: String?
    ) -> [ExerciseLoggingHint] {
        var hints: [ExerciseLoggingHint] = []
        if exerciseId == FixedCycleClusterProgramService.singleArmPulldownID {
            hints.append(ExerciseLoggingHint(
                id: "workout.singleArmPulldownLoggingNote",
                text: "Per side · seated side-on",
                systemImage: "arrow.left.and.right",
                accessibilityLabel: "Seated side-on. Each row = one set on each side; log load and reps per side, not the combined total."
            ))
        }
        if progressionKey == FixedCycleClusterProgramService.sideDeltProgressionKey
            || exerciseId == FixedCycleClusterProgramService.sideDeltExerciseID {
            hints.append(ExerciseLoggingHint(
                id: "workout.sideDeltLoggingNote",
                text: "Per side · one dumbbell's weight",
                systemImage: "arrow.left.and.right",
                accessibilityLabel: "Each row = one set on each side. Log the single dumbbell's weight and reps per side, not the left + right total."
            ))
        }
        if exerciseId == FixedCycleClusterProgramService.singleArmOverheadID {
            hints.append(ExerciseLoggingHint(
                id: "workout.singleArmOverheadLoggingNote",
                text: "Per side · cable load",
                systemImage: "arrow.left.and.right",
                accessibilityLabel: "Each row = one set on each side. Log cable load and reps per side, not the combined total."
            ))
        }
        if progressionKey == FixedCycleClusterProgramService.shrugProgressionKey,
           exerciseName == FixedCycleClusterProgramService.shrugExerciseName {
            hints.append(ExerciseLoggingHint(
                id: "workout.shrugRepTarget",
                text: "Target: 12–16 reps",
                systemImage: "scope",
                accessibilityLabel: "Target: 12–16 reps"
            ))
        }
        return hints
    }

    @ViewBuilder
    private func fixedCompletionSummary(
        session: Session,
        nextDay: CycleDay?
    ) -> some View {
        let recaps = FixedCycleWorkoutService.completedExerciseRecaps(
            sessionId: session.id,
            entries: setEntries,
            exercises: exercises,
            snapshots: fixedSnapshots
        )
        let completedSetCount = recaps.reduce(0) { $0 + $1.sets.count }

        Section {
            VStack(spacing: 14) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 60))
                    .foregroundStyle(Theme.done)
                    .symbolEffect(.bounce, value: celebratedSessionId)
                    .accessibilityHidden(true)
                VStack(spacing: 4) {
                    Text("\(dayLabel(for: session)) complete")
                        .font(.title.bold())
                        .fontDesign(.rounded)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("fixed.completedToday")
                    Text(
                        "\(completedSetCount) completed set\(completedSetCount == 1 ? "" : "s") across \(recaps.count) movement\(recaps.count == 1 ? "" : "s")"
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("fixed.completedToday.recap")
                }
                HStack(spacing: 10) {
                    StatTile(value: "\(completedSetCount)", label: completedSetCount == 1 ? "Set" : "Sets")
                    if let duration = workoutDurationText(for: session) {
                        StatTile(value: duration, label: "Duration")
                    }
                    StatTile(
                        value: "\(trainingConsistency.sessionsThisWeek)",
                        label: "This week",
                        color: Theme.accent
                    )
                }
                WeekStrip(consistency: trainingConsistency)
                    .padding(.horizontal, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 4, trailing: 0))
            .onAppear {
                // The seal bounces once per finished workout, not on every reopen.
                if celebratedSessionId != session.id, !reduceMotion {
                    celebratedSessionId = session.id
                }
            }
        }

        let completedClusters = clusterOccurrences.filter { $0.sessionId == session.id }
        let nextSelections = completionClusterSelections(for: session)
        if !completedClusters.isEmpty {
            Section {
                ForEach(FixedCycleClusterProgramService.Cluster.allCases, id: \.rawValue) { cluster in
                    let occurrence = completedClusters.first { $0.clusterID == cluster.rawValue }
                    let next = nextSelections.first { $0.cluster == cluster }
                    HStack(alignment: .top, spacing: 12) {
                        Text(next.map { FixedCycleClusterProgramService.variantLabel($0.effectiveStep) } ?? "–")
                            .numericStyle(.headline)
                            .foregroundStyle(occurrence == nil ? Color.secondary : Color.white)
                            .frame(width: 36, height: 36)
                            .background(
                                occurrence == nil ? Color.secondary.opacity(0.15) : Theme.accent,
                                in: Circle()
                            )
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(cluster.displayName) · \(occurrence == nil ? "Unchanged" : "Advanced")")
                                .font(.subheadline.weight(.semibold))
                            if let next {
                                Text("Next: \(FixedCycleClusterProgramService.variantLabel(next.effectiveStep))")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                let slots = FixedCycleClusterProgramService.resolvedSlots(
                                    selection: next, sessionId: UUID(),
                                    preferences: clusterExercisePreferences, overrides: []
                                )
                                Text(slots.compactMap { item in exercises.first { $0.id == item.exerciseId }?.displayName }.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("fixed.nextCluster.\(cluster.rawValue)")
                }
            } header: {
                Text("Up next")
            }
        } else if let nextDay {
            let names = CycleOrdering.sortedSlots(nextDay.slots).compactMap { slot in
                exercises.first(where: { $0.id == slot.exerciseId })?.displayName
            }
            Section("Up next") {
                VStack(alignment: .leading, spacing: 4) {
                    Text(nextDay.label)
                        .font(.headline)
                        .accessibilityIdentifier("fixed.nextWorkoutPreview")
                    Text(names.joined(separator: " · "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        }

        Section("Completed Today") {
            ForEach(recaps) { recap in
                VStack(alignment: .leading, spacing: 3) {
                    Text(ExerciseDisplayName.label(recap.exerciseName))
                        .font(.subheadline.weight(.semibold))
                    Text(completedSetSummary(recap.sets, exerciseId: recap.exerciseId, name: recap.exerciseName))
                        .numericStyle(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("fixed.completedToday.exercise.\(recap.exerciseId.uuidString)")
            }
        }

        Section("Backup") {
            WorkoutSaveStatusView(sessionId: session.id, kind: .fixed, status: session.exportStatus)
        }
    }

    /// First logged set to Finish. The draft itself is created at app open,
    /// so its creation time says nothing about when training started.
    private func workoutDurationText(for session: Session) -> String? {
        guard let finishedAt = session.finishedAt,
              let firstLock = setEntries
                .filter({ $0.sessionId == session.id && $0.isLocked })
                .compactMap(\.lockedAt).min() else { return nil }
        let minutes = Int((finishedAt.timeIntervalSince(firstLock) / 60).rounded())
        guard minutes > 0, minutes < 6 * 60 else { return nil }
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    private func completionClusterSelections(for session: Session) -> [FixedCycleClusterProgramService.Selection] {
        guard let cycle = activeCycles.first(where: { $0.id == session.cycleInstanceId }),
              let template = templates.first(where: { $0.id == cycle.templateId }) else { return [] }
        return (try? FixedCycleClusterProgramService.selections(
            template: template, cycleInstanceId: cycle.id, states: clusterRotationStates
        )) ?? []
    }

    private func completedSetSummary(_ sets: [FixedCycleCompletedSetRecap], exerciseId: UUID, name: String) -> String {
        sets.map { GripperLoadPresentation.set($0.weight, reps: $0.reps, exerciseId: exerciseId, name: name) }.joined(separator: " · ")
    }

    private func prepareWorkoutState(now: Date = .now) async {
        refreshLocalDate(now)
        // Reading and decoding every workout export (local and iCloud) grows with
        // history, and resolving the iCloud container can block for a long time.
        // Doing either on the main actor at launch froze the first screen, so the
        // files are read off-main once and handed to the synchronous bootstrap.
        let exports = await Task.detached(priority: .userInitiated) {
            BootstrapDataService.allExportSummaries()
        }.value
        do {
            try bootstrapDataIfNeeded(exports: exports)
            try ensureDraftSession(now: now)
            let currentSessions = try modelContext.fetch(FetchDescriptor<Session>())
            guard FixedCycleWorkoutService.shouldCreateDraft(
                on: now,
                sessions: currentSessions
            ) else { return }
            try ensureResistanceProfilesForDraft()
            try repairKnownMalformedStoredEntries()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func bootstrapDataIfNeeded(exports: [SessionExportService.ExportPayload]) throws {
        let currentExercises = try BootstrapDataService.ensureExerciseCatalog(modelContext: modelContext)
        let currentSessions = try modelContext.fetch(FetchDescriptor<Session>())
        let latestExport = exports.first
        let recentCycleName = BootstrapDataService.recentCycleName(
            sessions: currentSessions,
            latestExport: latestExport
        )

        var currentTemplates = try modelContext.fetch(FetchDescriptor<CycleTemplate>())
        if let recentCycleName {
            _ = try BootstrapDataService.importPublishedTemplateIfNeeded(
                named: recentCycleName,
                modelContext: modelContext,
                existingTemplates: currentTemplates,
                exercises: currentExercises
            )
            currentTemplates = try modelContext.fetch(FetchDescriptor<CycleTemplate>())
        }

        if currentTemplates.isEmpty {
            _ = try BootstrapDataService.importPreferredPublishedTemplateIfNeeded(
                modelContext: modelContext,
                existingTemplates: currentTemplates,
                exercises: currentExercises
            )
            currentTemplates = try modelContext.fetch(FetchDescriptor<CycleTemplate>())

            if currentTemplates.isEmpty {
                _ = try BootstrapDataService.ensureDefaultStarterTemplateIfNeeded(
                    modelContext: modelContext,
                    existingTemplates: currentTemplates,
                    exercises: currentExercises
                )
                currentTemplates = try modelContext.fetch(FetchDescriptor<CycleTemplate>())
            }
        }

        var currentCycles = try modelContext.fetch(FetchDescriptor<ActiveCycleInstance>())
        let selectedTemplate = OpenLiftStateResolver.preferredTemplate(
            templates: currentTemplates,
            sessions: currentSessions,
            latestExport: latestExport,
            preferredTemplateId: UserDefaults.standard.string(forKey: "openlift.lastActivatedTemplateId")
                .flatMap(UUID.init(uuidString:)),
            preferredTemplateName: UserDefaults.standard.string(forKey: "openlift.lastActivatedTemplateName")
        )

        // If state is empty at runtime, rebuild a usable active cycle from templates/exports.
        if currentCycles.isEmpty, let template = selectedTemplate {
            let cycle = ActiveCycleInstance(
                templateId: template.id,
                currentDayIndex: BootstrapDataService.inferredNextDayIndex(
                    dayCount: template.days.count,
                    sessions: currentSessions,
                    targetCycleName: template.name,
                    latestExport: latestExport
                )
            )
            try cycle.validate(template: template)
            modelContext.insert(cycle)
            if FixedCycleClusterProgramService.isProgramTemplate(template) {
                for pointer in FixedCycleClusterProgramService.makeRotationStates(
                    cycleInstanceId: cycle.id,
                    templateId: template.id
                ) {
                    modelContext.insert(pointer)
                }
            }
            currentCycles = [cycle]
        }

        if let template = selectedTemplate,
           let cycle = OpenLiftStateResolver.activeCycle(
                activeCycles: currentCycles,
                templates: currentTemplates,
                sessions: currentSessions,
                latestExport: latestExport,
                preferredTemplateId: UserDefaults.standard.string(forKey: "openlift.lastActivatedTemplateId")
                    .flatMap(UUID.init(uuidString:))
           ),
           cycle.templateId != template.id {
            try deleteDraftSessions(from: currentSessions, forCycleId: cycle.id)
            for pointer in try modelContext.fetch(FetchDescriptor<ClusterRotationState>())
            where pointer.cycleInstanceId == cycle.id {
                modelContext.delete(pointer)
            }
            cycle.templateId = template.id
            cycle.currentDayIndex = BootstrapDataService.inferredNextDayIndex(
                dayCount: template.days.count,
                sessions: currentSessions,
                targetCycleName: template.name,
                latestExport: latestExport
            )
            if FixedCycleClusterProgramService.isProgramTemplate(template) {
                for pointer in FixedCycleClusterProgramService.makeRotationStates(
                    cycleInstanceId: cycle.id,
                    templateId: template.id
                ) {
                    modelContext.insert(pointer)
                }
            }
            try cycle.validate(template: template)
        }

        if let cycle = OpenLiftStateResolver.activeCycle(
            activeCycles: currentCycles,
            templates: currentTemplates,
            sessions: currentSessions,
            latestExport: latestExport,
            preferredTemplateId: UserDefaults.standard.string(forKey: "openlift.lastActivatedTemplateId")
                .flatMap(UUID.init(uuidString:))
        ) {
            if modelContext.hasChanges {
                try modelContext.save()
            }
            try hydrateMissingCompletedSessionsFromExports(exports, cycle: cycle)
        }

        if modelContext.hasChanges {
            try modelContext.save()
        }
    }

    private func hydrateLatestCompletedSessionIfPossible(cycle: ActiveCycleInstance, template: CycleTemplate) throws {
        guard let export = BootstrapDataService.latestExportSummary() else { return }
        guard export.workout_kind != "ad_hoc" else { return }
        guard let finishedAt = SessionExportService.parseExportDate(export.date) else { return }

        let completed = Session(
            cycleInstanceId: cycle.id,
            cycleDayIndex: export.cycle_day_index,
            cycleNameSnapshot: export.cycle_name,
            dayLabelSnapshot: "Day \(export.cycle_day_index + 1)",
            createdAt: finishedAt.addingTimeInterval(-60),
            finishedAt: finishedAt,
            status: .completed,
            exportStatus: .pending
        )
        try completed.validate()
        modelContext.insert(completed)

        for exportExercise in export.exercises {
            guard let exercise = CompactExerciseName.resolve(exportExercise.exercise_name, in: exercises) else { continue }
            for set in exportExercise.sets where set.reps > 0 {
                let entry = SetEntry(
                    sessionId: completed.id,
                    exerciseId: exercise.id,
                    setIndex: set.set_index,
                    weight: set.weight,
                    reps: set.reps,
                    isLocked: true,
                    loadExerciseName: exercise.name
                )
                try entry.validate()
                modelContext.insert(entry)
            }
            if let raw = exportExercise.volume_feedback,
               let rating = ComplexFeedbackRating(rawValue: raw) {
                modelContext.insert(
                    AdHocExerciseFeedback(
                        sessionId: completed.id,
                        exerciseId: exercise.id,
                        rating: rating,
                        createdAt: finishedAt
                    )
                )
            }
        }

        cycle.currentDayIndex = (export.cycle_day_index + 1) % max(1, template.days.count)
        try cycle.validate(template: template)
    }

    private func hydrateMissingCompletedSessionsFromExports(
        _ exports: [SessionExportService.ExportPayload],
        cycle: ActiveCycleInstance
    ) throws {
        try BootstrapDataService.reconcileWorkoutExports(
            exports,
            cycle: cycle,
            modelContext: modelContext
        )
    }

    private func ensureDraftSession(now: Date = .now) throws {
        let fetchedCycles = try modelContext.fetch(FetchDescriptor<ActiveCycleInstance>())
        let fetchedTemplates = try modelContext.fetch(FetchDescriptor<CycleTemplate>())
        let fetchedSessions = try modelContext.fetch(FetchDescriptor<Session>())
        let fetchedPointers = try modelContext.fetch(FetchDescriptor<ClusterRotationState>())
        guard let cycle = activeCycle ?? fetchedCycles.first else { return }
        guard let template = activeTemplate ?? fetchedTemplates.first(where: { $0.id == cycle.templateId }) else { return }
        guard FixedCycleWorkoutService.shouldCreateDraft(
            on: now,
            sessions: fetchedSessions
        ) else { return }
        if OpenLiftStateResolver.preferredDraftSession(sessions: fetchedSessions, activeCycle: cycle) != nil { return }

        try cycle.validate(template: template)

        let isClustered = FixedCycleClusterProgramService.isProgramTemplate(template)
        let selections = isClustered
            ? try FixedCycleClusterProgramService.selections(
                template: template,
                cycleInstanceId: cycle.id,
                states: fetchedPointers
            )
            : []
        let session = Session(
            cycleInstanceId: cycle.id,
            cycleDayIndex: isClustered ? 0 : cycle.currentDayIndex,
            cycleNameSnapshot: isClustered ? template.name : nil,
            dayLabelSnapshot: isClustered ? "Clustered Workout" : nil
        )
        try session.validate()
        modelContext.insert(session)
        if isClustered {
            for selection in selections {
                try addDraftEntries(
                    for: session,
                    day: selection.day,
                    selection: selection
                )
            }
        } else {
            let day = CycleOrdering.sortedDays(template.days)[cycle.currentDayIndex]
            try addDraftEntries(for: session, day: day)
        }

        try modelContext.save()
        scheduleDraftExport()
    }

    private func deleteDraftSessions(from sessions: [Session], forCycleId cycleId: UUID) throws {
        let draftIds = OpenLiftStateResolver.draftSessionIds(
            sessions: sessions,
            forCycleId: cycleId
        )
        guard !draftIds.isEmpty else { return }

        guard !clusterOccurrences.contains(where: { draftIds.contains($0.sessionId) }) else {
            throw FixedCycleWorkoutError.completedClusterDraftCannotBeDiscarded
        }

        for entry in setEntries where draftIds.contains(entry.sessionId) {
            modelContext.delete(entry)
        }
        for override in slotOverrides where draftIds.contains(override.sessionId) {
            modelContext.delete(override)
        }
        for override in clusterExerciseOverrides where draftIds.contains(override.sessionId) {
            modelContext.delete(override)
        }
        for draft in sessions where draftIds.contains(draft.id) {
            modelContext.delete(draft)
        }
    }

    private func completeCluster(
        _ selection: FixedCycleClusterProgramService.Selection,
        in session: Session
    ) {
        do {
            guard isFixedExecutionEnabled else {
                throw FixedCycleWorkoutError.readinessRequired
            }
            guard entryBufferCoordinator.flushAll() else { return }
            try WorkoutCompletionService.completeCluster(
                selection, session: session, modelContext: modelContext
            )
            completionFeedbackTick += 1
            scheduleDraftExport()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func finishWorkout() {
        do {
            guard let cycle = activeCycle, let template = activeTemplate, let session = draftSession else { return }
            guard isFixedExecutionEnabled else {
                throw FixedCycleWorkoutError.readinessRequired
            }
            guard entryBufferCoordinator.flushAll() else { return }
            try WorkoutCompletionService.finishFixed(
                session: session, cycle: cycle, template: template, modelContext: modelContext
            )
            completionFeedbackTick += 1
            draftExportGeneration += 1
            draftExportTask?.cancel()
            draftExportTask = nil
            SessionExportService.deliverPendingInBackground(modelContainer: modelContext.container)
        } catch {
            if let error = error as? FixedCycleWorkoutError,
               case .uncompletedClusterWork(let clusters) = error {
                finishBlockedClusters = clusters
            }
            errorMessage = error.localizedDescription
        }
    }

    private func prefillValues(
        exerciseId: UUID,
        setIndex: Int,
        preferredSessionId: UUID? = nil,
        effort: ExerciseEffortLookupResult? = nil,
        allowGlobalFallback: Bool = true
    ) -> (weight: Double, reps: Int) {
        if let preferredSessionId {
            if let exact = setEntries.first(where: {
                $0.sessionId == preferredSessionId && $0.exerciseId == exerciseId && $0.setIndex == setIndex
            }) {
                return (exact.weight, exact.reps)
            }
            if let fallback = setEntries
                .filter({ $0.sessionId == preferredSessionId && $0.exerciseId == exerciseId })
                .sorted(by: { $0.setIndex > $1.setIndex })
                .first {
                return (fallback.weight, fallback.reps)
            }
        }

        if let effort, effort.isProgressionPrefillEligible, !effort.rows.isEmpty {
            let rows = effort.rows
            let row = rows.first(where: { $0.setIndex == setIndex }) ?? rows.last!
            return (row.weight, row.reps)
        }

        if allowGlobalFallback,
           let global = ExerciseEffortLookupService.globalEffort(
            exerciseId: exerciseId,
            adaptiveSessions: adaptiveSessions,
            adaptiveSetEntries: adaptiveSetEntries,
            rotationSessions: sessions,
            rotationSetEntries: setEntries,
            resistanceRequirement: resistanceRequirement(exerciseId: exerciseId, sessionId: nil),
            resistanceProfiles: resistanceProfiles,
            exercises: exercises
        ), global.isComparable, !global.rows.isEmpty {
            let row = global.rows.first(where: { $0.setIndex == setIndex }) ?? global.rows.last!
            return (row.weight, row.reps)
        }
        return (0, 0)
    }

    private func addDraftEntries(
        for session: Session,
        day: CycleDay,
        selection: FixedCycleClusterProgramService.Selection? = nil
    ) throws {
        let resolvedSlots: [(slot: CycleSlot, exerciseId: UUID, progressionKey: String?)]
        if let selection {
            resolvedSlots = FixedCycleClusterProgramService.resolvedSlots(
                selection: selection,
                sessionId: session.id,
                preferences: clusterExercisePreferences,
                overrides: clusterExerciseOverrides
            ).map { ($0.slot, $0.exerciseId, $0.progressionKey) }
        } else {
            resolvedSlots = CycleOrdering.sortedSlots(day.slots).map {
                ($0, $0.exerciseId, nil)
            }
        }
        let historyIndex = makeHistoryIndex(excludingDraft: session.id)
        for resolved in resolvedSlots {
            let slot = resolved.slot
            let progressionKey = resolved.progressionKey
            let effort = prefillEffort(
                exerciseId: resolved.exerciseId,
                session: session,
                progressionKey: progressionKey,
                historyIndex: historyIndex
            )
            let setCount = FixedCycleWorkoutService.draftSetCount(
                defaultSetCount: slot.defaultSetCount,
                effort: effort
            )

            for setIndex in 1...max(1, setCount) {
                let prefills = prefillValues(
                    exerciseId: resolved.exerciseId,
                    setIndex: setIndex,
                    effort: effort,
                    // A keyed lookup already performed its isolated legacy
                    // fallback. Retrying globally here would reintroduce
                    // sessions owned by another progression identity.
                    allowGlobalFallback: progressionKey == nil
                )
                let entry = SetEntry(
                    sessionId: session.id,
                    exerciseId: resolved.exerciseId,
                    setIndex: setIndex,
                    weight: prefills.weight,
                    reps: 0,
                    isLocked: false,
                    loadExerciseName: exercises.first(where: { $0.id == resolved.exerciseId })?.name
                )
                try entry.validate()
                modelContext.insert(entry)
            }
        }
    }

    private func entries(for exerciseId: UUID, sessionId: UUID) -> [SetEntry] {
        setEntries
            .filter { $0.sessionId == sessionId && $0.exerciseId == exerciseId }
            .sorted { $0.setIndex < $1.setIndex }
    }

    private func addSet(for exerciseId: UUID, sessionId: UUID) {
        do {
            guard isFixedExecutionEnabled else {
                throw FixedCycleWorkoutError.readinessRequired
            }
            guard entryBufferCoordinator.flushAll() else { return }
            let current = entries(for: exerciseId, sessionId: sessionId)
            let newIndex = (current.last?.setIndex ?? 0) + 1
            let prefills = prefillValues(exerciseId: exerciseId, setIndex: newIndex, preferredSessionId: sessionId)
            let newEntry = SetEntry(
                sessionId: sessionId,
                exerciseId: exerciseId,
                setIndex: newIndex,
                weight: prefills.weight,
                reps: 0,
                loadExerciseName: exercises.first(where: { $0.id == exerciseId })?.name
            )
            try newEntry.validate()
            modelContext.insert(newEntry)
            try modelContext.save()
            scheduleDraftExport()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func removeSet(for exerciseId: UUID, sessionId: UUID) {
        do {
            guard isFixedExecutionEnabled else {
                throw FixedCycleWorkoutError.readinessRequired
            }
            guard entryBufferCoordinator.flushAll() else { return }
            guard let last = entries(for: exerciseId, sessionId: sessionId).last else { return }
            modelContext.delete(last)
            try modelContext.save()
            scheduleDraftExport()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func resolvedSlots(for day: CycleDay, sessionId: UUID) -> [ResolvedWorkoutSlot] {
        let occurrenceOverrides = fixedOverrides.filter { $0.sessionId == sessionId }
        let skippedMuscles = Set(occurrenceOverrides.filter {
            $0.kind == .skipMuscle
        }.compactMap(\.muscle))
        let skippedPositions = Set(occurrenceOverrides.filter {
            $0.kind == .skipExercise
        }.compactMap(\.slotPosition))
        return CycleOrdering.sortedSlots(day.slots).filter {
            !skippedMuscles.contains($0.muscle) && !skippedPositions.contains($0.position)
        }.map { slot in
            let overrideExerciseId = slotOverrides.first {
                $0.sessionId == sessionId && $0.slotPosition == slot.position
            }?.exerciseId
            return ResolvedWorkoutSlot(
                slot: slot,
                exerciseId: overrideExerciseId ?? slot.exerciseId
            )
        }
    }

    private func retainedRemovedExercises(
        sessionId: UUID,
        day: CycleDay
    ) -> [Exercise] {
        let configured = Set(day.slots.map(\.exerciseId))
        let stagedPosition = Dictionary(
            fixedSnapshots
                .filter { $0.sessionId == sessionId && !configured.contains($0.exerciseId) }
                .map { ($0.exerciseId, $0.position) },
            uniquingKeysWith: min
        )
        let retainedIds = Set(setEntries.filter {
            $0.sessionId == sessionId
                && $0.isLocked
                && $0.reps > 0
                && !configured.contains($0.exerciseId)
        }.map(\.exerciseId))
        return exercises.filter { retainedIds.contains($0.id) }.sorted {
            let left = stagedPosition[$0.id] ?? Int.max
            let right = stagedPosition[$1.id] ?? Int.max
            if left != right { return left < right }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private func applySwap(sessionId: UUID, slot: CycleSlot, fromExerciseId: UUID, toExerciseId: UUID) {
        guard fromExerciseId != toExerciseId else { return }

        do {
            guard isFixedExecutionEnabled else {
                throw FixedCycleWorkoutError.readinessRequired
            }
            guard entryBufferCoordinator.flushAll() else { return }
            guard let exercise = exercises.first(where: { $0.id == toExerciseId }),
                  let session = sessions.first(where: { $0.id == sessionId }) else { return }
            let oldCount = max(1, entries(for: fromExerciseId, sessionId: sessionId).count)
            try FixedCycleWorkoutService.replaceExercise(
                slot: slot,
                currentExerciseId: fromExerciseId,
                with: exercise,
                sessionId: sessionId,
                entries: setEntries,
                slotOverrides: slotOverrides,
                modelContext: modelContext
            )
            var currentProfiles = try modelContext.fetch(FetchDescriptor<ExerciseResistanceProfile>())
            if let old = try ResistanceProfileService.profile(
                workoutKind: .fixed,
                sessionId: sessionId,
                exerciseId: fromExerciseId,
                occurrenceId: nil,
                in: currentProfiles
            ) {
                modelContext.delete(old)
                currentProfiles.removeAll { $0.id == old.id }
            }
            if exercise.equipment.supportsResistanceProfile,
               let value = ResistanceProfileService.lastUsedValue(
                   exerciseId: exercise.id,
                   profiles: currentProfiles
               ) {
                _ = try ResistanceProfileService.create(
                    workoutKind: .fixed,
                    sessionId: sessionId,
                    exerciseId: exercise.id,
                    value: value,
                    profiles: currentProfiles,
                    modelContext: modelContext
                )
            }
            let effort = prefillEffort(exerciseId: exercise.id, session: session)
            let setCount = effort?.isComparable == true ? effort!.rows.count : oldCount
            for setIndex in 1...max(1, setCount) {
                let values = prefillValues(
                    exerciseId: exercise.id,
                    setIndex: setIndex,
                    effort: effort
                )
                modelContext.insert(
                    SetEntry(
                        sessionId: sessionId,
                        exerciseId: exercise.id,
                        setIndex: setIndex,
                        weight: values.weight,
                        reps: 0,
                        loadExerciseName: exercise.name
                    )
                )
            }

            try modelContext.save()
            scheduleDraftExport()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func createExerciseAndSwap(
        sessionId: UUID,
        slot: CycleSlot,
        fromExerciseId: UUID,
        name: String,
        muscle: MuscleGroup,
        type: ExerciseType,
        equipment: EquipmentType
    ) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "Exercise name cannot be empty."
            return
        }

        if let existing = exercises.first(where: { $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame }) {
            applySwap(
                sessionId: sessionId,
                slot: slot,
                fromExerciseId: fromExerciseId,
                toExerciseId: existing.id
            )
            return
        }

        do {
            let newExercise = Exercise(
                name: trimmedName,
                primaryMuscle: muscle,
                type: type,
                equipment: equipment
            )
            try newExercise.validate()
            modelContext.insert(newExercise)

            applySwap(
                sessionId: sessionId,
                slot: slot,
                fromExerciseId: fromExerciseId,
                toExerciseId: newExercise.id
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func createExerciseForClusterSwap(
        sessionId: UUID,
        selection: FixedCycleClusterProgramService.Selection,
        slot: CycleSlot,
        currentExerciseId: UUID,
        name: String,
        muscle: MuscleGroup,
        type: ExerciseType,
        equipment: EquipmentType
    ) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "Exercise name cannot be empty."
            return
        }
        if let existing = exercises.first(where: {
            $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }) {
            pendingClusterSwap = PendingClusterSwap(
                sessionId: sessionId,
                selection: selection,
                slot: slot,
                currentExerciseId: currentExerciseId,
                replacementExerciseId: existing.id,
                replacementName: existing.name
            )
            return
        }
        do {
            let exercise = Exercise(
                name: trimmedName,
                primaryMuscle: muscle,
                type: type,
                equipment: equipment
            )
            try exercise.validate()
            modelContext.insert(exercise)
            try modelContext.save()
            pendingClusterSwap = PendingClusterSwap(
                sessionId: sessionId,
                selection: selection,
                slot: slot,
                currentExerciseId: currentExerciseId,
                replacementExerciseId: exercise.id,
                replacementName: exercise.name
            )
        } catch {
            modelContext.rollback()
            errorMessage = error.localizedDescription
        }
    }

    private func applyClusterSwap(
        _ pending: PendingClusterSwap,
        scope: ClusterExerciseSwapScope
    ) {
        defer { pendingClusterSwap = nil }
        do {
            guard isFixedExecutionEnabled else {
                throw FixedCycleWorkoutError.readinessRequired
            }
            guard entryBufferCoordinator.flushAll() else { return }
            guard let session = sessions.first(where: { $0.id == pending.sessionId }),
                  let template = activeTemplate,
                  let replacement = exercises.first(where: {
                      $0.id == pending.replacementExerciseId
                  }) else { return }
            let otherResolvedIDs = Set(clusterSelections.flatMap { selection in
                FixedCycleClusterProgramService.resolvedSlots(
                    selection: selection,
                    sessionId: pending.sessionId,
                    preferences: clusterExercisePreferences,
                    overrides: clusterExerciseOverrides
                ).compactMap { resolved in
                    selection.cluster == pending.selection.cluster
                        && resolved.slot.position == pending.slot.position
                        ? nil : resolved.exerciseId
                }
            })
            guard !otherResolvedIDs.contains(replacement.id) else {
                throw FixedCycleWorkoutError.exerciseAlreadyExists
            }
            let oldCount = max(
                1,
                entries(for: pending.currentExerciseId, sessionId: pending.sessionId).count
            )
            try FixedCycleWorkoutService.applyClusterSubstitution(
                scope: scope,
                sessionId: pending.sessionId,
                template: template,
                activeSelections: clusterSelections,
                selection: pending.selection,
                slot: pending.slot,
                currentExerciseId: pending.currentExerciseId,
                replacementExerciseId: replacement.id,
                entries: setEntries,
                preferences: clusterExercisePreferences,
                overrides: clusterExerciseOverrides,
                modelContext: modelContext
            )
            try replaceDraftResistanceProfile(
                sessionId: pending.sessionId,
                fromExerciseId: pending.currentExerciseId,
                with: replacement
            )
            try insertClusterDraftEntries(
                exercise: replacement,
                session: session,
                selection: pending.selection,
                slot: pending.slot,
                fallbackSetCount: oldCount
            )
            try modelContext.save()
            scheduleDraftExport()
        } catch {
            modelContext.rollback()
            errorMessage = error.localizedDescription
        }
    }

    private func resetClusterSlot(
        sessionId: UUID,
        selection: FixedCycleClusterProgramService.Selection,
        slot: CycleSlot,
        currentExerciseId: UUID
    ) {
        do {
            guard isFixedExecutionEnabled else {
                throw FixedCycleWorkoutError.readinessRequired
            }
            guard entryBufferCoordinator.flushAll() else { return }
            guard let session = sessions.first(where: { $0.id == sessionId }),
                  let template = activeTemplate,
                  let canonical = exercises.first(where: { $0.id == slot.exerciseId }) else {
                return
            }
            let oldCount = max(1, entries(for: currentExerciseId, sessionId: sessionId).count)
            try FixedCycleWorkoutService.resetClusterSlotToProgramDefault(
                sessionId: sessionId,
                template: template,
                activeSelections: clusterSelections,
                selection: selection,
                slot: slot,
                currentExerciseId: currentExerciseId,
                entries: setEntries,
                preferences: clusterExercisePreferences,
                overrides: clusterExerciseOverrides,
                modelContext: modelContext
            )
            try replaceDraftResistanceProfile(
                sessionId: sessionId,
                fromExerciseId: currentExerciseId,
                with: canonical
            )
            try insertClusterDraftEntries(
                exercise: canonical,
                session: session,
                selection: selection,
                slot: slot,
                fallbackSetCount: oldCount
            )
            try modelContext.save()
            scheduleDraftExport()
        } catch {
            modelContext.rollback()
            errorMessage = error.localizedDescription
        }
    }

    private func replaceDraftResistanceProfile(
        sessionId: UUID,
        fromExerciseId: UUID,
        with replacement: Exercise
    ) throws {
        var profiles = try modelContext.fetch(FetchDescriptor<ExerciseResistanceProfile>())
        if let old = try ResistanceProfileService.profile(
            workoutKind: .fixed,
            sessionId: sessionId,
            exerciseId: fromExerciseId,
            occurrenceId: nil,
            in: profiles
        ) {
            modelContext.delete(old)
            profiles.removeAll { $0.id == old.id }
        }
        guard replacement.equipment.supportsResistanceProfile,
              let value = FixedCycleClusterProgramService.initialResistanceProfile(
                  forExerciseNamed: replacement.name,
                  exerciseId: replacement.id,
                  existingProfiles: profiles
              ) else { return }
        _ = try ResistanceProfileService.create(
            workoutKind: .fixed,
            sessionId: sessionId,
            exerciseId: replacement.id,
            value: value,
            profiles: profiles,
            modelContext: modelContext
        )
    }

    private func insertClusterDraftEntries(
        exercise: Exercise,
        session: Session,
        selection: FixedCycleClusterProgramService.Selection,
        slot: CycleSlot,
        fallbackSetCount: Int
    ) throws {
        let key = FixedCycleClusterProgramService.progressionKey(
            selection: selection,
            slotPosition: slot.position
        )
        let effort = prefillEffort(
            exerciseId: exercise.id,
            session: session,
            progressionKey: key
        )
        let setCount = FixedCycleWorkoutService.draftSetCount(defaultSetCount: fallbackSetCount,
            effort: effort)
        for setIndex in 1...setCount {
            let values = prefillValues(
                exerciseId: exercise.id,
                setIndex: setIndex,
                effort: effort,
                allowGlobalFallback: false
            )
            let entry = SetEntry(
                sessionId: session.id,
                exerciseId: exercise.id,
                setIndex: setIndex,
                weight: values.weight,
                reps: 0,
                loadExerciseName: exercise.name
            )
            try entry.validate()
            modelContext.insert(entry)
        }
    }

    @ViewBuilder
    private func fixedReadinessEntry(
        session: Session,
        template: CycleTemplate,
        day: CycleDay
    ) -> some View {
        ReadinessEntrySections(
            title: "1 · Readiness",
            muscles: FixedCycleWorkoutService.readinessMuscles(
                for: template,
                targeting: day
            ),
            sorenessSelection: sorenessBinding,
            painSelection: painBinding,
            eagernessSelection: $systemicEagerness,
            submitLabel: "Submit Readiness",
            submitAccessibilityIdentifier: "fixed.submitReadiness",
            accessibilityPrefix: "fixed",
            onSubmit: {
                submitReadiness(session: session, template: template, day: day)
            },
            onCancel: nil,
            showsSubmit: false
        )
        .onAppear {
            prefillFixedReadinessInputs(template: template, day: day)
        }
    }

    private func sorenessBinding(_ muscle: MuscleGroup) -> Binding<SorenessLevel> {
        Binding(
            get: { readinessInputs[muscle]?.soreness ?? .none },
            set: { readinessInputs[muscle, default: FixedCycleWorkoutService.allClear].soreness = $0 }
        )
    }

    private func painBinding(_ muscle: MuscleGroup) -> Binding<ConnectiveTissuePainLevel> {
        Binding(
            get: { readinessInputs[muscle]?.connectiveTissuePain ?? .none },
            set: { readinessInputs[muscle, default: FixedCycleWorkoutService.allClear].connectiveTissuePain = $0 }
        )
    }

    private func submitReadiness(
        session: Session,
        template: CycleTemplate,
        day: CycleDay
    ) {
        do {
            let observation = try FixedCycleWorkoutService.makeReadinessObservation(
                sessionId: session.id,
                template: template,
                day: day,
                inputs: readinessInputs,
                eagerness: systemicEagerness,
                existing: fixedReadiness
            )
            modelContext.insert(observation)
            try modelContext.save()
            scheduleDraftExport()
        } catch {
            modelContext.rollback()
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    private func refreshLocalDate(_ now: Date) -> Bool {
        let current = FixedCycleWorkoutService.localDateKey(for: now)
        guard current != observedLocalDateKey else { return false }
        observedLocalDateKey = current
        if let activeTemplate, let readinessDay {
            readinessInputs = Dictionary(
                uniqueKeysWithValues: FixedCycleWorkoutService
                    .readinessMuscles(for: activeTemplate, targeting: readinessDay)
                    .map { ($0, FixedCycleWorkoutService.allClear) }
            )
        } else {
            readinessInputs = [:]
        }
        return true
    }

    private func handleDateRefresh(_ now: Date) {
        guard refreshLocalDate(now), trainingMode == .rotation else { return }
        Task { @MainActor in
            await prepareWorkoutState(now: now)
        }
    }

    private func prefillFixedReadinessInputs(
        template: CycleTemplate,
        day: CycleDay
    ) {
        readinessInputs = Dictionary(
            uniqueKeysWithValues: FixedCycleWorkoutService
                .readinessMuscles(for: template, targeting: day)
                .map { ($0, readinessInputs[$0] ?? FixedCycleWorkoutService.allClear) }
        )
        if let latest = fixedReadiness.max(by: {
            ($0.createdAt, $0.revision) < ($1.createdAt, $1.revision)
        }) {
            systemicEagerness = ReadinessEagernessResolver.resolve(latest)
        }
    }

    /// Every on-screen lookup excludes the draft itself, so its rows stay out
    /// of the index and the workout body never observes the draft's edits.
    private func makeHistoryIndex(excludingDraft draftSessionId: UUID) -> ExerciseEffortHistoryIndex {
        ExerciseEffortHistoryIndex(
            adaptiveSetEntries: adaptiveSetEntries,
            rotationSetEntries: setEntries,
            resistanceProfiles: resistanceProfiles,
            exercises: exercises,
            excludingSessionId: draftSessionId
        )
    }

    /// Draft rows for one session grouped by exercise, so each rendered
    /// section reads its rows without rescanning every stored set.
    private func draftEntriesByExercise(sessionId: UUID) -> [UUID: [SetEntry]] {
        Dictionary(grouping: setEntries.filter { $0.sessionId == sessionId }, by: \.exerciseId)
            .mapValues { $0.sorted { $0.setIndex < $1.setIndex } }
    }

    private func prefillEffort(
        exerciseId: UUID,
        session: Session,
        progressionKey: String? = nil,
        historyIndex: ExerciseEffortHistoryIndex? = nil
    ) -> ExerciseEffortLookupResult? {
        return FixedCycleWorkoutService.prefillEffort(
            exerciseId: exerciseId,
            session: session,
            adaptiveSessions: adaptiveSessions,
            adaptiveSetEntries: adaptiveSetEntries,
            rotationSessions: sessions,
            rotationSetEntries: setEntries,
            progressionKey: progressionKey,
            progressionOccurrences: clusterOccurrences,
            resistanceRequirement: resistanceRequirement(
                exerciseId: exerciseId,
                sessionId: session.id
            ),
            resistanceProfiles: resistanceProfiles,
            exercises: exercises,
            historyIndex: historyIndex
        )
    }

    private func resistanceRequirement(
        exerciseId: UUID,
        sessionId: UUID?
    ) -> ResistanceProfileLookupRequirement {
        guard exercises.first(where: { $0.id == exerciseId })?
            .equipment.supportsResistanceProfile == true else {
            return .notApplicable
        }
        let current = sessionId.flatMap { currentSessionId in
            (try? ResistanceProfileService.profile(
                workoutKind: .fixed,
                sessionId: currentSessionId,
                exerciseId: exerciseId,
                occurrenceId: nil,
                in: resistanceProfiles
            )).flatMap(ResistanceProfileService.value)
        } ?? ResistanceProfileService.lastUsedValue(
            exerciseId: exerciseId,
            profiles: resistanceProfiles
        )
        return .cable(current)
    }

    @MainActor
    private func ensureResistanceProfilesForDraft() throws {
        guard let session = draftSession else { return }
        var currentProfiles = try modelContext.fetch(FetchDescriptor<ExerciseResistanceProfile>())
        let cableExerciseIds = Set(setEntries.filter { $0.sessionId == session.id }.compactMap { entry in
            exercises.first(where: { $0.id == entry.exerciseId })?
                .equipment.supportsResistanceProfile == true ? entry.exerciseId : nil
        })
        for exerciseId in cableExerciseIds {
            guard try ResistanceProfileService.profile(
                workoutKind: .fixed,
                sessionId: session.id,
                exerciseId: exerciseId,
                occurrenceId: nil,
                in: currentProfiles
            ) == nil else { continue }
            let exercise = exercises.first(where: { $0.id == exerciseId })
            let defaultValue = activeTemplate.flatMap {
                FixedCycleClusterProgramService.isProgramTemplate($0)
                    ? exercise.flatMap {
                        FixedCycleClusterProgramService.initialResistanceProfile(
                            forExerciseNamed: $0.name,
                            exerciseId: $0.id,
                            existingProfiles: currentProfiles
                        )
                    }
                    : nil
            } ?? ResistanceProfileService.lastUsedValue(
                exerciseId: exerciseId,
                profiles: currentProfiles
            )
            guard let defaultValue else { continue }
            let created = try ResistanceProfileService.create(
                workoutKind: .fixed,
                sessionId: session.id,
                exerciseId: exerciseId,
                value: defaultValue,
                profiles: currentProfiles,
                modelContext: modelContext
            )
            currentProfiles.append(created)
        }
        if modelContext.hasChanges { try modelContext.save() }
    }

    private func skipExerciseToday(
        _ slot: CycleSlot,
        sessionId: UUID,
        reasonCode: String
    ) {
        do {
            guard isFixedExecutionEnabled else { throw FixedCycleWorkoutError.readinessRequired }
            FixedCycleWorkoutService.skipExercise(
                slot: slot,
                sessionId: sessionId,
                reasonCode: reasonCode,
                entries: setEntries,
                existingOverrides: fixedOverrides,
                modelContext: modelContext
            )
            try modelContext.save()
            scheduleDraftExport()
        } catch {
            modelContext.rollback()
            errorMessage = error.localizedDescription
        }
    }

    private func applyPendingSkip(_ context: SkipContext, reasonCode: String) {
        pendingSkipContext = nil
        switch context.scope {
        case .exercise:
            skipExerciseToday(
                context.slot,
                sessionId: context.sessionId,
                reasonCode: reasonCode
            )
        case .muscle:
            skipMuscleToday(
                context.slot.muscle,
                day: context.day,
                sessionId: context.sessionId,
                reasonCode: reasonCode
            )
        }
    }

    private func skipMuscleToday(
        _ muscle: MuscleGroup,
        day: CycleDay,
        sessionId: UUID,
        reasonCode: String
    ) {
        do {
            guard isFixedExecutionEnabled else { throw FixedCycleWorkoutError.readinessRequired }
            FixedCycleWorkoutService.skipMuscle(
                muscle: muscle,
                day: day,
                sessionId: sessionId,
                reasonCode: reasonCode,
                entries: setEntries,
                existingOverrides: fixedOverrides,
                modelContext: modelContext
            )
            try modelContext.save()
            scheduleDraftExport()
        } catch {
            modelContext.rollback()
            errorMessage = error.localizedDescription
        }
    }

    private func restoreSkip(
        _ item: FixedCycleOccurrenceOverride,
        day: CycleDay,
        sessionId: UUID
    ) {
        do {
            guard isFixedExecutionEnabled else {
                throw FixedCycleWorkoutError.readinessRequired
            }
            guard entryBufferCoordinator.flushAll() else { return }
            let slots: [CycleSlot]
            switch item.kind {
            case .skipExercise:
                slots = day.slots.filter { $0.position == item.slotPosition }
            case .skipMuscle:
                slots = day.slots.filter { $0.muscle == item.muscle }
            }
            guard let session = sessions.first(where: { $0.id == sessionId }) else { return }
            modelContext.delete(item)
            // Skip/restore belongs to the editable legacy Fixed Cycle path. Clustered
            // sections never create these overrides, so the canonical slot ID is the
            // correct bootstrap identity here rather than a clustered overlay lookup.
            for slot in slots where entries(for: slot.exerciseId, sessionId: sessionId).isEmpty {
                let effort = FixedCycleWorkoutService.prefillEffort(
                    exerciseId: slot.exerciseId,
                    session: session,
                    adaptiveSessions: adaptiveSessions,
                    adaptiveSetEntries: adaptiveSetEntries,
                    rotationSessions: sessions,
                    rotationSetEntries: setEntries,
                    exercises: exercises
                )
                for index in 1...max(1, effort?.rows.count ?? slot.defaultSetCount) {
                    let value = prefillValues(
                        exerciseId: slot.exerciseId,
                        setIndex: index,
                        effort: effort
                    )
                    modelContext.insert(
                        SetEntry(
                            sessionId: sessionId,
                            exerciseId: slot.exerciseId,
                            setIndex: index,
                            weight: value.weight,
                            reps: 0,
                            loadExerciseName: exercises.first(where: { $0.id == slot.exerciseId })?.name
                        )
                    )
                }
            }
            try modelContext.save()
            scheduleDraftExport()
        } catch {
            modelContext.rollback()
            errorMessage = error.localizedDescription
        }
    }

    private func skippedLabel(_ item: FixedCycleOccurrenceOverride) -> String {
        if item.kind == .skipMuscle {
            return "\(item.muscle?.displayName ?? "Muscle") · \(item.reasonCode)"
        }
        let name = item.exerciseId.flatMap { id in
            exercises.first(where: { $0.id == id })?.name
        } ?? "Exercise"
        return "\(name) · \(item.reasonCode)"
    }

    private func addPersistentMovement(_ exercise: Exercise, day: CycleDay, sessionId: UUID) {
        do {
            guard isFixedExecutionEnabled else { throw FixedCycleWorkoutError.readinessRequired }
            guard let session = sessions.first(where: { $0.id == sessionId }) else { return }
            if exercise.equipment.supportsResistanceProfile,
               let value = ResistanceProfileService.lastUsedValue(
                   exerciseId: exercise.id,
                   profiles: resistanceProfiles
               ) {
                _ = try ResistanceProfileService.create(
                    workoutKind: .fixed,
                    sessionId: sessionId,
                    exerciseId: exercise.id,
                    value: value,
                    profiles: resistanceProfiles,
                    modelContext: modelContext
                )
            }
            let effort = prefillEffort(exerciseId: exercise.id, session: session)
            let comparableCount = effort?.isComparable == true ? effort!.rows.count : nil
            let slot = try FixedCycleWorkoutService.addMovement(
                exercise: exercise,
                to: day,
                sessionId: sessionId,
                defaultSetCount: comparableCount ?? 3,
                modelContext: modelContext
            )
            for index in 1...max(1, comparableCount ?? slot.defaultSetCount) {
                let value = prefillValues(exerciseId: exercise.id, setIndex: index, effort: effort)
                modelContext.insert(
                    SetEntry(
                        sessionId: sessionId,
                        exerciseId: exercise.id,
                        setIndex: index,
                        weight: value.weight,
                        reps: 0,
                        loadExerciseName: exercise.name
                    )
                )
            }
            try modelContext.save()
            scheduleDraftExport()
        } catch {
            modelContext.rollback()
            errorMessage = error.localizedDescription
        }
    }

    private func createExerciseAndAdd(
        name: String,
        muscle: MuscleGroup,
        type: ExerciseType,
        equipment: EquipmentType,
        day: CycleDay,
        sessionId: UUID
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let existing = exercises.first(where: {
            $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            addPersistentMovement(existing, day: day, sessionId: sessionId)
            return
        }
        let exercise = Exercise(
            name: trimmed,
            primaryMuscle: muscle,
            type: type,
            equipment: equipment
        )
        modelContext.insert(exercise)
        addPersistentMovement(exercise, day: day, sessionId: sessionId)
    }

    private func applyPendingFixedMutation(_ mutation: PendingFixedMutation) {
        pendingFixedMutation = nil
        do {
            guard isFixedExecutionEnabled else { throw FixedCycleWorkoutError.readinessRequired }
            guard entryBufferCoordinator.flushAll() else { return }
            switch mutation {
            case .removeExercise(let day, let slot, let sessionId, _):
                if FixedCycleWorkoutService.hasQualifyingSet(
                    sessionId: sessionId,
                    exerciseIds: Set([slot.exerciseId]),
                    entries: setEntries
                ) {
                    FixedCycleWorkoutService.stageOccurrenceSnapshotsIfNeeded(
                        sessionId: sessionId,
                        day: day,
                        exercises: exercises,
                        existingSnapshots: fixedSnapshots,
                        modelContext: modelContext
                    )
                }
                FixedCycleWorkoutService.removeExercisePersistently(
                    slot: slot,
                    from: day,
                    sessionId: sessionId,
                    entries: setEntries,
                    modelContext: modelContext
                )
            case .removeMuscle(let day, let muscle, let sessionId):
                let exerciseIds = Set(day.slots.filter { $0.muscle == muscle }.map(\.exerciseId))
                if FixedCycleWorkoutService.hasQualifyingSet(
                    sessionId: sessionId,
                    exerciseIds: exerciseIds,
                    entries: setEntries
                ) {
                    FixedCycleWorkoutService.stageOccurrenceSnapshotsIfNeeded(
                        sessionId: sessionId,
                        day: day,
                        exercises: exercises,
                        existingSnapshots: fixedSnapshots,
                        modelContext: modelContext
                    )
                }
                FixedCycleWorkoutService.removeMusclePersistently(
                    muscle: muscle,
                    from: day,
                    sessionId: sessionId,
                    entries: setEntries,
                    modelContext: modelContext
                )
            }
            try modelContext.save()
            scheduleDraftExport()
        } catch {
            modelContext.rollback()
            errorMessage = error.localizedDescription
        }
    }

    private func scheduleDraftExport() {
        draftExportGeneration += 1
        let scheduledGeneration = draftExportGeneration
        guard let scheduledSessionId = draftSession?.id else {
            draftExportTask?.cancel()
            draftExportTask = nil
            return
        }
        draftExportTask?.cancel()
        draftExportTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            let currentDraftSessionId = draftSession.flatMap {
                $0.status == .draft ? $0.id : nil
            }
            guard FixedCycleDraftExportEligibility.canWrite(
                scheduledGeneration: scheduledGeneration,
                currentGeneration: draftExportGeneration,
                scheduledSessionId: scheduledSessionId,
                currentDraftSessionId: currentDraftSessionId,
                isCancelled: Task.isCancelled
            ) else { return }
            guard let snapshot = makeDraftExportSnapshot() else { return }
            let sessionBeforeWrite = draftSession.flatMap {
                $0.status == .draft ? $0.id : nil
            }
            guard FixedCycleDraftExportEligibility.canWrite(
                scheduledGeneration: scheduledGeneration,
                currentGeneration: draftExportGeneration,
                scheduledSessionId: scheduledSessionId,
                currentDraftSessionId: sessionBeforeWrite,
                isCancelled: Task.isCancelled
            ) else { return }
            do {
                try await FixedCycleDraftExportWriter.shared.write(snapshot)
            } catch is CancellationError {
                return
            } catch {
                errorMessage = "Draft backup failed: \(error.localizedDescription)"
            }
        }
    }

    @MainActor
    private func makeDraftExportSnapshot() -> SessionExportService.DraftSnapshot? {
        guard let session = draftSession, let template = activeTemplate else { return nil }
        let exerciseSnapshots = exercises.map {
            SessionExportService.ExerciseSnapshot(
                id: $0.id,
                name: $0.name,
                muscle: $0.primaryMuscle.rawValue
            )
        }
        let entrySnapshots = setEntries
            .filter { $0.sessionId == session.id }
            .map {
                SessionExportService.SetEntrySnapshot(
                    exerciseId: $0.exerciseId,
                    setIndex: $0.setIndex,
                    weight: $0.weight,
                    reps: $0.reps
                )
            }
        return SessionExportService.DraftSnapshot(
            sessionId: session.id,
            cycleName: template.name,
            cycleDayIndex: session.cycleDayIndex,
            date: .now,
            exercises: exerciseSnapshots,
            entries: entrySnapshots,
            fixedCycleMetadata: (activeDay ?? CycleOrdering.sortedDays(template.days).first).map {
                SessionExportService.fixedCycleMetadata(
                    session: session,
                    template: template,
                    day: $0,
                    exercises: exercises,
                    setEntries: setEntries,
                    readiness: fixedReadiness,
                    overrides: fixedOverrides,
                    snapshots: fixedSnapshots,
                    clusterOccurrences: clusterOccurrences,
                    clusterRotationStates: clusterRotationStates,
                    clusterExercisePreferences: clusterExercisePreferences,
                    clusterExerciseOverrides: clusterExerciseOverrides
                )
            }
        )
    }

    private func recentEfforts(exerciseId: UUID, exerciseName: String) -> [ExerciseEffort] {
        if let group = ExerciseConsolidation.group(containing: exerciseId),
           var merged = ExerciseConsolidation.historyEfforts(for: exerciseId, exercises: exercises,
            sessions: sessions, entries: setEntries, adaptiveSessions: adaptiveSessions,
            adaptiveEntries: adaptiveSetEntries, profiles: resistanceProfiles) {
            let localSessions = Set(merged.compactMap { $0.id.split(separator: "|").first.map { String($0).lowercased() } })
            var exportIDs = Set<String>()
            for name in group.names {
                for item in exportedEfforts(exerciseName: name) where !localSessions.contains(item.id.lowercased()) {
                    let identity = "\(item.id.lowercased())|\(name)"
                    if exportIDs.insert(identity).inserted {
                        merged.append(ExerciseEffort(id: identity, date: item.date, cycleName: item.cycleName,
                            dayLabel: item.dayLabel, resistanceProfile: item.resistanceProfile, sets: item.sets))
                    }
                }
            }
            return merged.sorted { $0.date > $1.date }
        }
        var efforts: [ExerciseEffort] = []

        let completed = sessions
            .filter { $0.status == .completed || $0.finishedAt != nil || $0.exportStatus == .success }
            .sorted { ($0.finishedAt ?? $0.createdAt) > ($1.finishedAt ?? $1.createdAt) }

        // One pass over stored sets instead of one full scan per session.
        let rowsBySession = Dictionary(grouping: setEntries.filter {
            $0.exerciseId == exerciseId && $0.reps > 0 && $0.isLocked
        }, by: \.sessionId)

        for session in completed {
            let sets = (rowsBySession[session.id] ?? [])
                .sorted { $0.setIndex < $1.setIndex }
                .map { ExerciseEffortSet(setIndex: $0.setIndex, weight: $0.weight, reps: $0.reps) }
            guard !sets.isEmpty else { continue }

            efforts.append(
                ExerciseEffort(
                    id: session.id.uuidString,
                    date: session.finishedAt ?? session.createdAt,
                    cycleName: cycleName(for: session),
                    dayLabel: dayLabel(for: session),
                    resistanceProfile: resistanceProfiles.first(where: {
                        $0.sessionId == session.id && $0.exerciseId == exerciseId
                    }).flatMap(ResistanceProfileService.value),
                    sets: sets
                )
            )
        }

        let existingIds = Set(efforts.map(\.id))
        for exported in exportedEfforts(exerciseName: exerciseName) where !existingIds.contains(exported.id) {
            efforts.append(exported)
        }

        return efforts
            .sorted { $0.date > $1.date }
            .prefix(8)
            .map { $0 }
    }

    private func cycleName(for session: Session) -> String {
        OpenLiftStateResolver.cycleName(
            for: session,
            activeCycles: activeCycles,
            templates: templates
        )
    }

    private func dayLabel(for session: Session) -> String {
        OpenLiftStateResolver.dayLabel(
            for: session,
            activeCycles: activeCycles,
            templates: templates
        )
    }

    private func exportedEfforts(exerciseName: String) -> [ExerciseEffort] {
        let directories = SessionExportService.ExportEnvironment.live().exportDirectories

        var efforts: [ExerciseEffort] = []
        let targetName = exerciseName.lowercased()

        for payload in SessionExportService.exportPayloadCache.values(in: directories) {
            guard let date = SessionExportService.parseExportDate(payload.date),
                  let exercise = payload.exercises.first(where: { $0.exercise_name.lowercased() == targetName }) else {
                continue
            }

            efforts.append(
                ExerciseEffort(
                    id: payload.session_id,
                    date: date,
                    cycleName: payload.cycle_name,
                    dayLabel: "Day \(payload.cycle_day_index + 1)",
                    resistanceProfile: exercise.resistance_profile?.value,
                    sets: exercise.sets.map {
                        ExerciseEffortSet(setIndex: $0.set_index, weight: $0.weight, reps: $0.reps)
                    }
                )
            )
        }

        let deduped = Dictionary(grouping: efforts, by: \.id).compactMap { _, grouped in
            grouped.max(by: { $0.date < $1.date })
        }
        return deduped.sorted { $0.date > $1.date }
    }
}

private func dismissKeyboard() {
    #if canImport(UIKit)
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    #endif
}

extension WorkoutView {
    fileprivate func repairKnownMalformedStoredEntries() throws {
        let exerciseNamesById = Dictionary(uniqueKeysWithValues: exercises.map { ($0.id, $0.name) })
        var hasChanges = false
        var repairedDraftSessionIds: Set<UUID> = []

        for entry in setEntries {
            guard let exerciseName = exerciseNamesById[entry.exerciseId] else { continue }
            let didRepair = WorkoutEntryEditing.repairKnownMalformedEntry(
                exerciseName: exerciseName,
                setIndex: entry.setIndex,
                weight: &entry.weight,
                reps: &entry.reps
            )
            hasChanges = didRepair || hasChanges
            if didRepair {
                repairedDraftSessionIds.insert(entry.sessionId)
            }
        }

        if hasChanges {
            try modelContext.save()
            if let draftSession, repairedDraftSessionIds.contains(draftSession.id) {
                scheduleDraftExport()
            }
        }
    }
}

private struct ResolvedWorkoutSlot: Identifiable {
    let slot: CycleSlot
    let exerciseId: UUID

    var id: String {
        "\(slot.position)-\(slot.muscle.rawValue)"
    }
}

private struct SwapContext: Identifiable {
    let sessionId: UUID
    let slot: CycleSlot
    let currentExerciseId: UUID
    let dayLabel: String
    let clusterSelection: FixedCycleClusterProgramService.Selection?

    var id: String {
        "\(sessionId.uuidString)-\(slot.position)"
    }
}

private struct PendingClusterSwap: Identifiable {
    let sessionId: UUID
    let selection: FixedCycleClusterProgramService.Selection
    let slot: CycleSlot
    let currentExerciseId: UUID
    let replacementExerciseId: UUID
    let replacementName: String

    var id: String {
        "\(sessionId.uuidString)-\(selection.day.position)-\(slot.position)-\(replacementExerciseId.uuidString)"
    }
}

private struct AddMovementContext: Identifiable {
    let id = UUID()
    let day: CycleDay
    let sessionId: UUID
    let defaultMuscle: MuscleGroup
}

private struct SkipContext: Identifiable {
    enum Scope: String {
        case exercise
        case muscle
    }

    let sessionId: UUID
    let day: CycleDay
    let slot: CycleSlot
    let exerciseName: String
    let scope: Scope

    var id: String {
        "\(sessionId.uuidString)-\(slot.position)-\(scope.rawValue)"
    }

    var title: String {
        switch scope {
        case .exercise:
            return "Skip \(ExerciseDisplayName.label(exerciseName)) for Today?"
        case .muscle:
            return "Skip \(slot.muscle.displayName) for Today?"
        }
    }

    var message: String {
        switch scope {
        case .exercise:
            return "This skips only \(ExerciseDisplayName.label(exerciseName)), not the entire \(slot.muscle.displayName) group, for this \(day.label) workout. Choose a reason."
        case .muscle:
            return "This skips the entire \(slot.muscle.displayName) group for this \(day.label) workout. Choose a reason."
        }
    }
}

private enum PendingFixedMutation {
    case removeExercise(day: CycleDay, slot: CycleSlot, sessionId: UUID, exerciseName: String)
    case removeMuscle(day: CycleDay, muscle: MuscleGroup, sessionId: UUID)

    var title: String {
        switch self {
        case .removeExercise(let day, _, _, let exerciseName):
            return "Remove \(ExerciseDisplayName.label(exerciseName)) from future \(day.label) workouts?"
        case .removeMuscle(let day, let muscle, _):
            return "Remove \(muscle.displayName) from future \(day.label) workouts?"
        }
    }

    var message: String {
        switch self {
        case .removeExercise(let day, _, _, let exerciseName):
            return "\(ExerciseDisplayName.label(exerciseName)) will be removed only from \(day.label). Completed history and the exercise catalog remain unchanged."
        case .removeMuscle(let day, let muscle, _):
            return "The \(muscle.displayName) block will be removed only from \(day.label). Completed history remains unchanged."
        }
    }

    var confirmationLabel: String {
        switch self {
        case .removeExercise(let day, _, _, _):
            return "Remove from Future \(day.label)"
        case .removeMuscle(let day, _, _):
            return "Remove Muscle from Future \(day.label)"
        }
    }
}

struct ExerciseHistoryContext: Identifiable {
    let exerciseId: UUID
    let exerciseName: String

    var id: UUID {
        exerciseId
    }
}

struct ExerciseEffort: Identifiable {
    let id: String
    let date: Date
    let cycleName: String
    let dayLabel: String
    let resistanceProfile: ResistanceProfileValue?
    let sets: [ExerciseEffortSet]

    init(
        id: String,
        date: Date,
        cycleName: String,
        dayLabel: String,
        resistanceProfile: ResistanceProfileValue? = nil,
        sets: [ExerciseEffortSet]
    ) {
        self.id = id
        self.date = date
        self.cycleName = cycleName
        self.dayLabel = dayLabel
        self.resistanceProfile = resistanceProfile
        self.sets = sets
    }
}

struct ExerciseEffortSet {
    let setIndex: Int
    let weight: Double
    let reps: Int
}

struct ExerciseLoggingHint: Identifiable, Equatable {
    /// Accessibility identifier; also the stable list identity.
    let id: String
    let text: String
    let systemImage: String
    /// The full instruction, read by VoiceOver in place of the short chip.
    let accessibilityLabel: String
}

private struct ExerciseSection: View {
    @Environment(\.modelContext) private var modelContext

    let slot: CycleSlot
    let exercise: Exercise?
    let entries: [SetEntry]
    let isExecutionEnabled: Bool
    let prefillSource: String?
    let resistanceProfile: ResistanceProfileSnapshot?
    let resistanceProfiles: [ResistanceProfileSnapshot]
    let sessionId: UUID
    let bufferCoordinator: FixedCycleEntryBufferCoordinator
    let allowsProgramEdits: Bool
    var allowsExerciseSwap: Bool = false
    var swapAccessibilityID: String? = nil
    let onAddSet: () -> Void
    let onRemoveSet: () -> Void
    let onSwap: () -> Void
    let onHistory: () -> Void
    let onSkipToday: () -> Void
    let onSkipMuscleToday: () -> Void
    let onRemoveFuture: () -> Void
    let onRemoveMuscleFuture: () -> Void
    var onResetToProgramDefault: (() -> Void)? = nil
    /// Short per-exercise logging guidance shown directly under the name.
    var loggingHints: [ExerciseLoggingHint] = []
    /// Last comparable performance, used only to flag a beaten set.
    var previousRows: [ComparableSetRow]? = nil
    let onEntryUpdated: () -> Void
    let onError: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var usesAssistanceLoad: Bool {
        exercise?.usesAssistanceLoad ?? false
    }
    private var bufferRegistrationKey: String {
        "\(sessionId.uuidString)|\(String(describing: slot.persistentModelID))"
    }

    @State private var textBuffer = WorkoutTextBuffer()
    @State private var registeredBufferKey: String?

    private var isCategoricalLoad: Bool {
        GripperLoadPresentation.applies(exerciseId: exercise?.id, name: exercise?.name)
    }

    /// Only comparable, load-is-better history can be "beaten".
    private func improvement(for entry: SetEntry) -> SetImprovement? {
        guard entry.isLocked, !usesAssistanceLoad, !isCategoricalLoad,
              let previous = previousRows?.first(where: { $0.setIndex == entry.setIndex }) else { return nil }
        return SetImprovement.evaluate(
            weight: entry.weight, reps: entry.reps,
            previousWeight: previous.weight, previousReps: previous.reps
        )
    }

    private var improvedSetCount: Int {
        entries.filter { improvement(for: $0) != nil }.count
    }

    private var nextUpEntryID: UUID? {
        entries.first(where: { !$0.isLocked })?.id
    }

    var body: some View {
        Section {
            headerRow
            if let exercise, exercise.equipment.supportsResistanceProfile {
                CableResistanceProfileControl(
                    workoutKind: .fixed,
                    sessionId: sessionId,
                    exerciseId: exercise.id,
                    occurrenceId: nil,
                    profile: resistanceProfile,
                    profiles: resistanceProfiles,
                    baseWeights: entries.map(\.weight),
                    onError: onError
                )
                .accessibilityIdentifier("fixed.resistanceProfile.\(exercise.name)")
            }
            ForEach(entries) { entry in
                setRow(entry)
            }
            setCountRow
        }
        .listSectionSpacing(.compact)
        .sensoryFeedback(.increase, trigger: improvedSetCount) { old, new in new > old }
        .onAppear {
            registerBufferFlusher()
        }
        .onChange(of: entries.map(\.id)) { _, _ in
            registerBufferFlusher()
        }
        .onDisappear {
            _ = commitBufferedEntries()
            if let registeredBufferKey {
                bufferCoordinator.unregister(key: registeredBufferKey)
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.willResignActiveNotification
        )) { _ in
            _ = commitBufferedEntries()
        }
    }

    private var headerRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 4) {
                Text(exercise?.displayName ?? "Unknown Exercise")
                    .font(.headline)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if allowsProgramEdits || allowsExerciseSwap {
                    Button(action: onSwap) {
                        Image(systemName: "arrow.left.arrow.right")
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier(
                        swapAccessibilityID ?? "workout.swap.\(slot.position)"
                    )
                    .accessibilityLabel("Swap \(exercise?.displayName ?? "exercise")")
                    .disabled(!isExecutionEnabled)
                }
                Button(action: onHistory) {
                    Image(systemName: "chart.line.uptrend.xyaxis")
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("\(exercise?.displayName ?? "Exercise") history")

                if allowsProgramEdits || onResetToProgramDefault != nil {
                    Menu {
                        if allowsProgramEdits {
                            Button("Skip Exercise for Today", action: onSkipToday)
                            Button("Skip \(slot.muscle.displayName) for Today", action: onSkipMuscleToday)
                            Divider()
                            Button("Remove Exercise from Future Workouts", role: .destructive, action: onRemoveFuture)
                            Button("Remove \(slot.muscle.displayName) from Future Workouts", role: .destructive, action: onRemoveMuscleFuture)
                        }
                        if let onResetToProgramDefault {
                            Button("Reset to Program Default", action: onResetToProgramDefault)
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier(
                        (swapAccessibilityID ?? "workout.swap.\(slot.position)")
                            .replacingOccurrences(
                                of: "workout.swap.",
                                with: "workout.more."
                            )
                    )
                    .disabled(!isExecutionEnabled)
                }
            }

            ForEach(loggingHints) { hint in
                // A single Text keeps this a static text for VoiceOver and UI tests.
                Text("\(Image(systemName: hint.systemImage)) \(hint.text)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Theme.accent.opacity(0.14), in: Capsule())
                    .accessibilityLabel(hint.accessibilityLabel)
                    .accessibilityIdentifier(hint.id)
            }

            if let prefillSource {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Last time")
                        .eyebrowStyle()
                        .accessibilityHidden(true)
                    Text(prefillSource)
                        .numericStyle(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Previous: \(prefillSource)")
                }
            }

            if let exercise {
                ExerciseNotesControl(exercise: exercise)
            }
        }
        .padding(.vertical, 2)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder
    private func setRow(_ entry: SetEntry) -> some View {
        let gain = improvement(for: entry)
        VStack(alignment: .trailing, spacing: 2) {
            HStack(spacing: 10) {
                Text("\(entry.setIndex)")
                    .numericStyle(.subheadline.weight(.bold))
                    .foregroundStyle(
                        entry.isLocked ? Theme.done
                            : entry.id == nextUpEntryID ? Color.white
                            : Color.secondary
                    )
                    .frame(width: 26, height: 26)
                    .background {
                        if !entry.isLocked && entry.id == nextUpEntryID {
                            Circle().fill(Theme.accent)
                        }
                    }
                    .accessibilityLabel("Set \(entry.setIndex)")

                if isCategoricalLoad {
                    Text("Model").font(.caption).foregroundStyle(.secondary)
                    GripperModelPicker(value: Binding(get: { entry.weight },
                        set: { value in
                            guard !entry.isLocked else { return }
                            textBuffer.set(String(value), for: .init(entryID: entry.id, kind: .weight))
                            _ = commitBufferedEntries()
                        }))
                        .disabled(!isExecutionEnabled || entry.isLocked)
                        .accessibilityIdentifier("fixed.model.\(exercise?.name ?? "unknown").\(entry.setIndex)")
                    Spacer(minLength: 0)
                } else {
                    numericField(entry, kind: .weight)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                }

                Image(systemName: "multiply")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)

                numericField(entry, kind: .reps)
                    .frame(width: 84, height: 44)

                Button {
                    _ = toggleComplete(entry)
                } label: {
                    Image(systemName: entry.isLocked ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 30))
                        .foregroundStyle(entry.isLocked ? Theme.done : Color.secondary.opacity(0.55))
                        .contentTransition(.symbolEffect(.replace))
                        .symbolEffect(.bounce, value: reduceMotion ? false : entry.isLocked)
                        .frame(width: 48, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(
                    "fixed.lock.\(exercise?.name ?? "unknown").\(entry.setIndex)"
                )
                .accessibilityLabel(entry.isLocked ? "Edit set \(entry.setIndex)" : "Complete set \(entry.setIndex)")
                .disabled(!isExecutionEnabled)
            }
            if let gain {
                // A plain HStack: a List row gives Label a wide icon column.
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.right.circle.fill")
                    Text("\(gain.label) vs last time")
                }
                .accessibilityElement(children: .combine)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.gold)
                .padding(.trailing, 4)
                .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .trailing)))
            }
        }
        .animation(reduceMotion ? nil : Theme.snappy, value: gain)
        // Tight vertical insets keep a whole exercise on screen at once.
        .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 12))
        .listRowSeparator(.hidden)
        .listRowBackground(
            ZStack {
                Color(uiColor: .secondarySystemGroupedBackground)
                if entry.isLocked { Theme.lockedRowBackground }
            }
        )
    }

    private var setCountRow: some View {
        HStack {
            Button(action: onAddSet) {
                Label("Add set", systemImage: "plus.circle")
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            Spacer()
            Button(action: onRemoveSet) {
                Label("Remove set", systemImage: "minus.circle")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .font(.subheadline)
        .disabled(!isExecutionEnabled)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 2, trailing: 12))
        .sensoryFeedback(.selection, trigger: entries.count)
    }

    private func numericField(_ entry: SetEntry, kind: WorkoutTextBuffer.Kind) -> some View {
        WorkoutNumericField(
            key: .init(entryID: entry.id, kind: kind), buffer: textBuffer,
            value: kind == .weight
                ? (entry.weight == 0 ? "" : entry.weight.formatted(WeightFormatting.style))
                : (entry.reps == 0 ? "" : String(entry.reps)),
            placeholder: kind == .weight ? (usesAssistanceLoad ? "Assist" : "Weight") : "Reps",
            identifier: "fixed.\(kind == .weight ? "weight" : "reps").\(exercise?.name ?? "unknown").\(entry.setIndex)",
            isEnabled: isExecutionEnabled && !entry.isLocked,
            onChange: { textBuffer.scheduleCommit { _ = commitBufferedEntries(reportErrors: false) } },
            onCommit: { commitBufferedEntries() },
            onComplete: { entry.isLocked || toggleComplete(entry) }
        )
    }

    private func registerBufferFlusher() {
        if let registeredBufferKey, registeredBufferKey != bufferRegistrationKey {
            bufferCoordinator.unregister(key: registeredBufferKey)
        }
        bufferCoordinator.register(key: bufferRegistrationKey) { commitBufferedEntries() }
        registeredBufferKey = bufferRegistrationKey
    }

    @discardableResult
    private func toggleComplete(_ entry: SetEntry) -> Bool {
        guard isExecutionEnabled else { onError(FixedCycleWorkoutError.readinessRequired.localizedDescription); return false }
        guard commitBufferedEntries() else { return false }
        do {
            let requiresProfile = exercise?.equipment.supportsResistanceProfile == true
            let profile = requiresProfile ? try modelContext.fetch(FetchDescriptor<ExerciseResistanceProfile>())
                .first { $0.id == resistanceProfile?.id } : nil
            try WorkoutInputPersistence.toggleComplete(entry, profile: profile,
                requiresProfile: requiresProfile, context: modelContext)
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            // Impact frame: confirm the lock the instant it saves, without
            // adding the row's lock state to any view's dependencies.
            if entry.isLocked {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            } else {
                UISelectionFeedbackGenerator().selectionChanged()
            }
            onEntryUpdated()
            return true
        } catch {
            onError(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    private func commitBufferedEntries(reportErrors: Bool = true) -> Bool {
        textBuffer.cancelCommit()
        guard !textBuffer.edits.isEmpty else { return true }
        do {
            let changed = try WorkoutInputPersistence.commit(textBuffer, entries: entries, context: modelContext)
            if changed { onEntryUpdated() }
            return true
        } catch {
            // Raw text survives rollback and can be corrected/retried, rather than
            // displaying the old stored value as though the attempted edit saved.
            if reportErrors { onError(error.localizedDescription) }
            return false
        }
    }
}

struct ExerciseHistorySheet: View {
    let exerciseName: String
    let showsResistanceProfile: Bool
    let efforts: [ExerciseEffort]

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if efforts.isEmpty {
                    Text("No recent efforts found for this exercise yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(efforts) { effort in
                        Section {
                            ForEach(effort.sets, id: \.setIndex) { set in
                                HStack {
                                    Text("Set \(set.setIndex)")
                                    Spacer()
                                    Text(GripperLoadPresentation.set(set.weight, reps: set.reps, name: exerciseName, separator: "x"))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } header: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(effort.date, style: .date)
                                Text("\(effort.cycleName) · \(effort.dayLabel)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if showsResistanceProfile || effort.resistanceProfile != nil {
                                    Text(effort.resistanceProfile?.displayName ?? "Resistance profile unknown")
                                        .font(.caption2)
                                        .foregroundStyle(effort.resistanceProfile == nil ? Theme.caution : Color.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("\(ExerciseDisplayName.label(exerciseName)) History")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct ExerciseSwapSheet: View {
    let currentExercise: Exercise?
    let exercises: [Exercise]
    let slotMuscle: MuscleGroup
    let navigationTitle: String?
    let onSelect: (Exercise) -> Void
    let onCreate: (_ name: String, _ muscle: MuscleGroup, _ type: ExerciseType, _ equipment: EquipmentType) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedMuscle: MuscleGroup
    @State private var newExerciseName: String = ""
    @State private var newExerciseType: ExerciseType = .isolation
    @State private var newExerciseEquipment: EquipmentType = .dumbbell

    private let exerciseTypes: [ExerciseType] = [.compound, .isolation]
    private let equipmentTypes: [EquipmentType] = [.machine, .barbell, .dumbbell, .cable, .bodyweight]

    init(
        currentExercise: Exercise?,
        exercises: [Exercise],
        slotMuscle: MuscleGroup,
        navigationTitle: String? = nil,
        onSelect: @escaping (Exercise) -> Void,
        onCreate: @escaping (_ name: String, _ muscle: MuscleGroup, _ type: ExerciseType, _ equipment: EquipmentType) -> Void
    ) {
        self.currentExercise = currentExercise
        self.exercises = exercises
        self.slotMuscle = slotMuscle
        self.navigationTitle = navigationTitle
        self.onSelect = onSelect
        self.onCreate = onCreate
        _selectedMuscle = State(
            initialValue: ExerciseSwapService.initialMuscleSelection(
                currentExercise: currentExercise,
                slotMuscle: slotMuscle
            )
        )
    }

    private var candidates: [Exercise] {
        if let currentExercise {
            return ExerciseSwapService.swapCandidates(
                exercises: exercises,
                selectedMuscle: selectedMuscle,
                currentExerciseId: currentExercise.id
            )
        }
        return exercises
            .filter { $0.isActive && !ExerciseDisplayName.isHiddenFromPickers($0.name) && $0.primaryMuscle == selectedMuscle }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List {
                if let currentExercise {
                    Section("Current") {
                        Text(currentExercise.displayName)
                            .foregroundStyle(.secondary)

                        HStack {
                            Text("Slot Muscle")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(slotMuscle.displayName)
                        }
                    }
                }

                Section(currentExercise == nil ? "Add" : "Swap To") {
                    Picker("Muscle", selection: $selectedMuscle) {
                        ForEach(MuscleGroup.allCases, id: \.self) { muscle in
                            Text(muscle.displayName).tag(muscle)
                        }
                    }
                    .pickerStyle(.navigationLink)
                    .accessibilityIdentifier("swap.musclePicker")

                    if candidates.isEmpty {
                        Text("No exercises available for \(selectedMuscle.displayName).")
                            .foregroundStyle(.secondary)
                    }

                    ForEach(candidates) { exercise in
                        Button(exercise.displayName) {
                            onSelect(exercise)
                            dismiss()
                        }
                        .accessibilityIdentifier("swap.candidate.\(exercise.name)")
                    }
                }

                Section("Create New") {
                    TextField("Exercise name", text: $newExerciseName)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()

                    HStack {
                        Text("Muscle")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(selectedMuscle.displayName)
                    }

                    Picker("Type", selection: $newExerciseType) {
                        ForEach(exerciseTypes, id: \.self) { type in
                            Text(type.displayName).tag(type)
                        }
                    }

                    Picker("Equipment", selection: $newExerciseEquipment) {
                        ForEach(equipmentTypes, id: \.self) { equipment in
                            Text(equipment.displayName).tag(equipment)
                        }
                    }

                    Button(currentExercise == nil ? "Create & Add" : "Create & Swap") {
                        onCreate(newExerciseName, selectedMuscle, newExerciseType, newExerciseEquipment)
                        dismiss()
                    }
                    .disabled(newExerciseName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle(
                navigationTitle ?? (currentExercise == nil ? "Add Movement" : "Swap Exercise")
            )
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private extension ExerciseType {
    var displayName: String {
        rawValue.capitalized
    }
}

private extension EquipmentType {
    var displayName: String {
        switch self {
        case .bodyweight: return "Bodyweight"
        default: return rawValue.capitalized
        }
    }
}

private extension Exercise {
    var usesAssistanceLoad: Bool {
        let normalized = name.lowercased()
        return normalized.contains("assisted pull-up") || normalized.contains("assisted dips")
    }
}

enum WorkoutEntryEditing {
    struct EntryState {
        let setIndex: Int
        var weight: Double
        var reps: Int
        var isLocked: Bool

        init(setIndex: Int, weight: Double, reps: Int, isLocked: Bool) {
            self.setIndex = setIndex
            self.weight = weight
            self.reps = reps
            self.isLocked = isLocked
        }

        init(entry: SetEntry) {
            self.setIndex = entry.setIndex
            self.weight = entry.weight
            self.reps = entry.reps
            self.isLocked = entry.isLocked
        }
    }

    private struct KnownMalformedCorrection {
        let exerciseNames: Set<String>
        let setIndex: Int
        let invalidWeight: Double?
        let invalidReps: Int?
        let correctedWeight: Double?
        let correctedReps: Int?
    }

    static func displayWeight(_ weight: Double) -> Double? {
        weight == 0 ? nil : WeightFormatting.normalized(weight)
    }

    static func displayReps(_ reps: Int) -> Int? {
        reps == 0 ? nil : reps
    }

    static func setLocked(_ isLocked: Bool, entry: SetEntry, at date: Date = .now) {
        guard entry.isLocked != isLocked else { return }
        entry.isLocked = isLocked
        entry.lockedAt = isLocked ? date : nil
    }

    static func setLocked(_ isLocked: Bool, entry: AdaptiveSetEntry, at date: Date = .now) {
        guard entry.isLocked != isLocked else { return }
        entry.isLocked = isLocked
        entry.lockedAt = isLocked ? date : nil
    }

    static func applyWeightEdit(to entries: inout [EntryState], setIndex: Int, newWeight: Double?) {
        guard let entryIndex = entries.firstIndex(where: { $0.setIndex == setIndex }) else { return }
        guard !entries[entryIndex].isLocked else { return }

        let previousWeight = entries[entryIndex].weight
        let clampedWeight = max(0, WeightFormatting.normalized(newWeight ?? 0))
        entries[entryIndex].weight = clampedWeight

        for index in entries.indices where entries[index].setIndex > setIndex && !entries[index].isLocked {
            let shouldAutofill = entries[index].weight == 0 || entries[index].weight == previousWeight
            guard shouldAutofill else { continue }
            entries[index].weight = clampedWeight
        }
    }

    static func applyRepsEdit(to entries: inout [EntryState], setIndex: Int, newReps: Int?) {
        guard let entryIndex = entries.firstIndex(where: { $0.setIndex == setIndex }) else { return }
        guard !entries[entryIndex].isLocked else { return }
        entries[entryIndex].reps = max(0, newReps ?? 0)
    }

    static func repairKnownMalformedEntry(
        exerciseName: String,
        setIndex: Int,
        weight: inout Double,
        reps: inout Int
    ) -> Bool {
        let normalizedName = normalizeExerciseName(exerciseName)

        for correction in knownMalformedCorrections {
            guard correction.exerciseNames.contains(normalizedName), correction.setIndex == setIndex else { continue }

            let weightMatches = correction.invalidWeight == nil || correction.invalidWeight == weight
            let repsMatches = correction.invalidReps == nil || correction.invalidReps == reps
            guard weightMatches, repsMatches else { continue }

            if let correctedWeight = correction.correctedWeight {
                weight = correctedWeight
            }
            if let correctedReps = correction.correctedReps {
                reps = correctedReps
            }
            return true
        }

        return false
    }

    private static let knownMalformedCorrections: [KnownMalformedCorrection] = [
        KnownMalformedCorrection(
            exerciseNames: [normalizeExerciseName("Cable Crossover Lateral Raise"), normalizeExerciseName("Cable Lateral Raise")],
            setIndex: 2,
            invalidWeight: nil,
            invalidReps: 68,
            correctedWeight: nil,
            correctedReps: 8
        ),
        KnownMalformedCorrection(
            exerciseNames: [normalizeExerciseName("Dumbbell Skullcrusher"), normalizeExerciseName("Dumbell Skullcrusher")],
            setIndex: 1,
            invalidWeight: nil,
            invalidReps: 910,
            correctedWeight: 22.5,
            correctedReps: 9
        ),
        KnownMalformedCorrection(
            exerciseNames: [normalizeExerciseName("Dumbbell Skullcrusher"), normalizeExerciseName("Dumbell Skullcrusher")],
            setIndex: 2,
            invalidWeight: nil,
            invalidReps: 98,
            correctedWeight: 22.5,
            correctedReps: 8
        ),
        KnownMalformedCorrection(
            exerciseNames: [normalizeExerciseName("Incline Curl")],
            setIndex: 1,
            invalidWeight: nil,
            invalidReps: 19,
            correctedWeight: 22.5,
            correctedReps: 9
        ),
        KnownMalformedCorrection(
            exerciseNames: [normalizeExerciseName("Incline Curl")],
            setIndex: 2,
            invalidWeight: nil,
            invalidReps: 68,
            correctedWeight: 22.5,
            correctedReps: 8
        )
    ]

    private static func normalizeExerciseName(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: "dumbell", with: "dumbbell")
    }
}

enum WeightFormatting {
    static let style = FloatingPointFormatStyle<Double>.number
        .precision(.fractionLength(0 ... 1))

    static func normalized(_ weight: Double) -> Double {
        (weight * 10).rounded() / 10
    }
}

#Preview {
    WorkoutView()
}
