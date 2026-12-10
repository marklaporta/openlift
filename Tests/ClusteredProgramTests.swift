import SwiftData
import XCTest
@testable import OpenLift

final class ClusteredProgramTests: XCTestCase {
    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "openlift.lastActivatedTemplateId")
        UserDefaults.standard.removeObject(forKey: "openlift.lastActivatedTemplateName")
        super.tearDown()
    }

    private func program() throws -> (
        [Exercise], CycleTemplate, ActiveCycleInstance, [ClusterRotationState]
    ) {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let exercises = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: exercises)
        let cycle = ActiveCycleInstance(templateId: template.id)
        return (
            exercises,
            template,
            cycle,
            FixedCycleClusterProgramService.makeRotationStates(
                cycleInstanceId: cycle.id,
                templateId: template.id
            )
        )
    }

    private func clusteredExport(
        sessionID: UUID = UUID(),
        occurrenceID: UUID = UUID(),
        template: CycleTemplate,
        cycle: ActiveCycleInstance,
        exercise: Exercise,
        cluster: FixedCycleClusterProgramService.Cluster = .cluster1,
        absoluteStep: Int,
        pointerCount: Int,
        date: Date
    ) -> SessionExportService.ExportPayload {
        let effectiveStep = absoluteStep % cluster.rotationLength
        let dayPosition = cluster.templateBasePosition + effectiveStep
        let dayLabel = "\(cluster.displayName) · \(FixedCycleClusterProgramService.variantLabel(effectiveStep))"
        let snapshot = SessionExportService.ClusterExerciseOccurrencePayload(
            position: 0,
            exercise_id: exercise.id.uuidString,
            exercise_name: exercise.name,
            muscle: exercise.primaryMuscle.rawValue,
            prescribed_set_count: 3,
            progression_key: FixedCycleClusterProgramService.progressionKey(
                cluster: cluster,
                effectiveStep: effectiveStep,
                slotPosition: 0
            ),
            resistance_profile: nil,
            completion_status: ClusterExerciseCompletionStatus.performed.rawValue
        )
        let occurrence = SessionExportService.ClusterOccurrencePayload(
            occurrence_id: occurrenceID.uuidString,
            program_version_id: FixedCycleClusterProgramService.programVersionID,
            cluster_id: cluster.rawValue,
            position_index: absoluteStep,
            template_day_position: dayPosition,
            day_label: dayLabel,
            completed_at: ISO8601DateFormatter().string(from: date),
            exercises: [snapshot]
        )
        let pointer = SessionExportService.ClusterRotationStatePayload(
            program_version_id: FixedCycleClusterProgramService.programVersionID,
            cluster_id: cluster.rawValue,
            position_index: pointerCount,
            updated_at: ISO8601DateFormatter().string(from: date),
            last_completed_occurrence_id: occurrenceID.uuidString,
            is_derived: false
        )
        let metadata = SessionExportService.FixedCycleMetadata(
            schema_version: 4,
            template_id: template.id.uuidString,
            cycle_instance_id: cycle.id.uuidString,
            day_label: dayLabel,
            ordered_exercises: [],
            readiness: [],
            skips: [],
            program_identifier: FixedCycleClusterProgramService.programIdentifier,
            program_version: FixedCycleClusterProgramService.structureVersion,
            cluster_key: cluster.rawValue,
            absolute_cluster_step: absoluteStep,
            cluster_occurrences: [occurrence],
            cluster_rotation_states: [pointer]
        )
        return SessionExportService.ExportPayload(
            session_id: sessionID.uuidString,
            cycle_name: template.name,
            cycle_day_index: dayPosition,
            date: ISO8601DateFormatter().string(from: date),
            exercises: [],
            workout_kind: "rotation",
            fixed_cycle: metadata
        )
    }

    func testProgramContainsLockedThreeSixSixRotations() throws {
        let (exercises, template, cycle, states) = try program()
        let names = Dictionary(uniqueKeysWithValues: exercises.map { ($0.id, $0.name) })
        let selections = try FixedCycleClusterProgramService.selections(
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )

        XCTAssertEqual(template.days.count, 15)
        XCTAssertEqual(selections.map(\.effectiveStep), [0, 0, 0])
        XCTAssertEqual(
            template.days.sorted { $0.position < $1.position }.map { day in
                CycleOrdering.sortedSlots(day.slots).compactMap { names[$0.exerciseId] }
            },
            [
                ["Incline DB Press", "Lat Pulldown"],
                ["Flat DB Press", "Lat Prayer"],
                ["Incline Press-Flye", "CS Row"],
                ["Belt Squat", "Overhead Cable Extension", "Incline Curl"],
                ["Stiff-Leg Deadlift", "Cable Pushdown", "DB Preacher Curl"],
                ["Sumo Belt Squat", "DB Skullcrusher", "Bayesian Curl"],
                ["Back Extension", "Overhead Cable Extension", "Incline Curl"],
                ["Bulgarian Split Squat", "Cable Pushdown", "DB Preacher Curl"],
                ["Leg Curl", "DB Skullcrusher", "Bayesian Curl"],
                ["Super ROM DB Lateral Raise", "Stair Calves"],
                ["Cable Lateral Raise", "Bench-Supported Cable Wrist Curl (Supinated)"],
                ["Super ROM DB Lateral Raise", "Stair Calves"],
                ["Cable Lateral Raise", "Bench-Supported Cable Wrist Extension (Pronated)"],
                ["Super ROM DB Lateral Raise", "Stair Calves"],
                ["Cable Lateral Raise", "Captain of Crush"]
            ]
        )
        XCTAssertTrue(template.days.flatMap(\.slots).allSatisfy { $0.defaultSetCount == 3 })
        let approvedDefault = ResistanceProfileValue.voltra(
            chainType: .inverseChains,
            chainPercent: 70,
            eccentricPercent: 30
        )
        XCTAssertEqual(
            FixedCycleClusterProgramService.defaultResistanceProfile(
                forExerciseNamed: "Bench-Supported Cable Wrist Curl (Supinated)"
            ),
            approvedDefault
        )
        XCTAssertEqual(
            FixedCycleClusterProgramService.defaultResistanceProfile(
                forExerciseNamed: "Bench-Supported Cable Wrist Extension (Pronated)"
            ),
            approvedDefault
        )
        XCTAssertNil(
            FixedCycleClusterProgramService.defaultResistanceProfile(
                forExerciseNamed: "Cable Lateral Raise"
            )
        )

        let wristExtension = try XCTUnwrap(
            exercises.first { $0.name == "Bench-Supported Cable Wrist Extension (Pronated)" }
        )
        let otherCable = ExerciseResistanceProfile(
            workoutKind: .fixed,
            sessionId: UUID(),
            exerciseId: UUID(),
            resistanceSource: .voltra,
            chainType: .inverseChains,
            chainPercent: 25,
            eccentricPercent: 25
        )
        XCTAssertEqual(
            FixedCycleClusterProgramService.initialResistanceProfile(
                forExerciseNamed: wristExtension.name,
                exerciseId: wristExtension.id,
                existingProfiles: [otherCable]
            ),
            approvedDefault,
            "The approved new-movement default must win over unrelated cable history"
        )
    }

    func testCompletingOneClusterAdvancesOnlyThatPointerAndAllowsAllSkippedSets() throws {
        let (exercises, template, cycle, states) = try program()
        let selection = try FixedCycleClusterProgramService.selection(
            cluster: .cluster2,
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)

        let occurrence = try FixedCycleClusterProgramService.makeOccurrence(
            session: session,
            selection: selection,
            exercises: exercises,
            entries: [],
            resistanceProfiles: []
        )
        XCTAssertEqual(occurrence.exerciseSnapshots.map(\.completionStatus), [
            .skipped, .skipped, .skipped
        ])
        _ = try FixedCycleClusterProgramService.advanceCompletedCluster(
            selection: selection,
            occurrence: occurrence,
            states: states
        )

        let next = try FixedCycleClusterProgramService.selections(
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        XCTAssertEqual(next.map(\.absoluteStep), [0, 1, 0])
        XCTAssertEqual(states.map(\.positionIndex), [0, 1, 0])
    }

    func testClusteredSwapResolutionUsesOccurrenceThenExactDayPreferenceThenCanonical() throws {
        let (exercises, template, cycle, states) = try program()
        let selection = try FixedCycleClusterProgramService.selection(
            cluster: .cluster2,
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        let slot = try XCTUnwrap(CycleOrdering.sortedSlots(selection.day.slots).first {
            $0.position == 1
        })
        let canonicalID = slot.exerciseId
        let persistentExercise = try XCTUnwrap(exercises.first { $0.name == "Cable Pushdown" })
        let todayExercise = try XCTUnwrap(exercises.first { $0.name == "DB Skullcrusher" })
        let sessionID = UUID()
        let preference = ClusterExercisePreference(
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            templateDayPosition: selection.day.position,
            slotPosition: slot.position,
            exerciseId: persistentExercise.id
        )
        let override = ClusterExerciseOccurrenceOverride(
            sessionId: sessionID,
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            templateDayPosition: selection.day.position,
            slotPosition: slot.position,
            exerciseId: todayExercise.id
        )

        XCTAssertEqual(
            FixedCycleClusterProgramService.resolvedSlots(
                selection: selection,
                sessionId: sessionID,
                preferences: [preference],
                overrides: [override]
            ).first { $0.slot.position == slot.position }?.exerciseId,
            todayExercise.id
        )
        XCTAssertEqual(
            FixedCycleClusterProgramService.resolvedSlots(
                selection: selection,
                sessionId: UUID(),
                preferences: [preference],
                overrides: []
            ).first { $0.slot.position == slot.position }?.exerciseId,
            persistentExercise.id
        )

        states.first { $0.clusterID == selection.cluster.rawValue }?.positionIndex = 3
        let sharedIdentityDifferentDay = try FixedCycleClusterProgramService.selection(
            cluster: .cluster2,
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        XCTAssertEqual(
            FixedCycleClusterProgramService.progressionKey(
                cluster: selection.cluster,
                effectiveStep: selection.effectiveStep,
                slotPosition: slot.position
            ),
            FixedCycleClusterProgramService.progressionKey(
                cluster: sharedIdentityDifferentDay.cluster,
                effectiveStep: sharedIdentityDifferentDay.effectiveStep,
                slotPosition: slot.position
            )
        )
        XCTAssertEqual(
            FixedCycleClusterProgramService.resolvedSlots(
                selection: sharedIdentityDifferentDay,
                sessionId: UUID(),
                preferences: [preference],
                overrides: []
            ).first { $0.slot.position == slot.position }?.exerciseId,
            canonicalID,
            "A preference must not leak to a different raw day sharing the progression identity"
        )
        XCTAssertEqual(slot.exerciseId, canonicalID, "The reserved template must remain unchanged")
    }

    func testClusteredSwapMutationPersistsResetsAndRefusesLockedWork() throws {
        let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)
        let container = OpenLiftModelContainerFactory.makeInMemory(schema: schema)
        let context = ModelContext.forTest(container)
        let exercises = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: exercises)
        let cycle = ActiveCycleInstance(templateId: template.id)
        let states = FixedCycleClusterProgramService.makeRotationStates(
            cycleInstanceId: cycle.id,
            templateId: template.id
        )
        let selection = try FixedCycleClusterProgramService.selection(
            cluster: .cluster1,
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        let slot = try XCTUnwrap(CycleOrdering.sortedSlots(selection.day.slots).first)
        let originalExerciseID = slot.exerciseId
        let replacement = try XCTUnwrap(exercises.first { $0.name == "Flat DB Press" })
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        context.insert(template)
        context.insert(cycle)
        context.insert(session)
        states.forEach(context.insert)
        try context.save()

        try FixedCycleWorkoutService.applyClusterSubstitution(
            scope: .exactSlotGoingForward,
            sessionId: session.id,
            template: template,
            activeSelections: try FixedCycleClusterProgramService.selections(
                template: template,
                cycleInstanceId: cycle.id,
                states: states
            ),
            selection: selection,
            slot: slot,
            currentExerciseId: slot.exerciseId,
            replacementExerciseId: replacement.id,
            entries: [],
            preferences: [],
            overrides: [],
            modelContext: context
        )
        try context.save()
        let preferences = try context.fetch(FetchDescriptor<ClusterExercisePreference>())
        XCTAssertEqual(preferences.count, 1)
        XCTAssertEqual(preferences.first?.exerciseId, replacement.id)
        XCTAssertEqual(slot.exerciseId, originalExerciseID)

        let locked = SetEntry(
            sessionId: session.id,
            exerciseId: replacement.id,
            setIndex: 1,
            weight: 50,
            reps: 10,
            isLocked: true
        )
        context.insert(locked)
        XCTAssertThrowsError(try FixedCycleWorkoutService.resetClusterSlotToProgramDefault(
            sessionId: session.id,
            template: template,
            activeSelections: try FixedCycleClusterProgramService.selections(
                template: template,
                cycleInstanceId: cycle.id,
                states: states
            ),
            selection: selection,
            slot: slot,
            currentExerciseId: replacement.id,
            entries: [locked],
            preferences: preferences,
            overrides: [],
            modelContext: context
        )) { error in
            XCTAssertEqual(error as? FixedCycleWorkoutError, .cannotReplacePerformedExercise)
        }
        context.delete(locked)
        try context.save()
        try FixedCycleWorkoutService.resetClusterSlotToProgramDefault(
            sessionId: session.id,
            template: template,
            activeSelections: try FixedCycleClusterProgramService.selections(
                template: template,
                cycleInstanceId: cycle.id,
                states: states
            ),
            selection: selection,
            slot: slot,
            currentExerciseId: replacement.id,
            entries: [],
            preferences: preferences,
            overrides: [],
            modelContext: context
        )
        try context.save()
        XCTAssertTrue(try context.fetch(FetchDescriptor<ClusterExercisePreference>()).isEmpty)

        try FixedCycleWorkoutService.applyClusterSubstitution(
            scope: .workoutOnly,
            sessionId: session.id,
            template: template,
            activeSelections: try FixedCycleClusterProgramService.selections(
                template: template,
                cycleInstanceId: cycle.id,
                states: states
            ),
            selection: selection,
            slot: slot,
            currentExerciseId: slot.exerciseId,
            replacementExerciseId: replacement.id,
            entries: [],
            preferences: [],
            overrides: [],
            modelContext: context
        )
        try context.save()
        let occurrenceOverrides = try context.fetch(
            FetchDescriptor<ClusterExerciseOccurrenceOverride>()
        )
        XCTAssertEqual(occurrenceOverrides.first?.exerciseId, replacement.id)
        try FixedCycleWorkoutService.resetClusterSlotToProgramDefault(
            sessionId: session.id,
            template: template,
            activeSelections: try FixedCycleClusterProgramService.selections(
                template: template,
                cycleInstanceId: cycle.id,
                states: states
            ),
            selection: selection,
            slot: slot,
            currentExerciseId: replacement.id,
            entries: [],
            preferences: [],
            overrides: occurrenceOverrides,
            modelContext: context
        )
        try context.save()
        XCTAssertTrue(
            try context.fetch(FetchDescriptor<ClusterExerciseOccurrenceOverride>()).isEmpty
        )
    }

    func testPersistentClusterSwapRefusesCollisionWithFutureIndependentClusterDay() throws {
        let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)
        let container = OpenLiftModelContainerFactory.makeInMemory(schema: schema)
        let context = ModelContext.forTest(container)
        let exercises = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: exercises)
        let cycle = ActiveCycleInstance(templateId: template.id)
        let states = FixedCycleClusterProgramService.makeRotationStates(
            cycleInstanceId: cycle.id,
            templateId: template.id
        )
        let selections = try FixedCycleClusterProgramService.selections(
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        let selection = try XCTUnwrap(selections.first { $0.cluster == .cluster1 })
        let slot = try XCTUnwrap(CycleOrdering.sortedSlots(selection.day.slots).first)
        let futureCluster2Exercise = try XCTUnwrap(
            exercises.first { $0.name == "Stiff-Leg Deadlift" }
        )
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        context.insert(template)
        context.insert(cycle)
        context.insert(session)
        states.forEach(context.insert)
        try context.save()

        XCTAssertThrowsError(try FixedCycleWorkoutService.applyClusterSubstitution(
            scope: .exactSlotGoingForward,
            sessionId: session.id,
            template: template,
            activeSelections: selections,
            selection: selection,
            slot: slot,
            currentExerciseId: slot.exerciseId,
            replacementExerciseId: futureCluster2Exercise.id,
            entries: [],
            preferences: [],
            overrides: [],
            modelContext: context
        )) { error in
            XCTAssertEqual(error as? FixedCycleWorkoutError, .exerciseAlreadyExists)
        }
        XCTAssertTrue(try context.fetch(FetchDescriptor<ClusterExercisePreference>()).isEmpty)
    }

    func testResetPersistentClusterSwapRefusesReintroducedFutureCollision() throws {
        let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)
        let container = OpenLiftModelContainerFactory.makeInMemory(schema: schema)
        let context = ModelContext.forTest(container)
        let exercises = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: exercises)
        let cycle = ActiveCycleInstance(templateId: template.id)
        let states = FixedCycleClusterProgramService.makeRotationStates(
            cycleInstanceId: cycle.id,
            templateId: template.id
        )
        let selections = try FixedCycleClusterProgramService.selections(
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        let selection = try XCTUnwrap(selections.first { $0.cluster == .cluster1 })
        let slot = try XCTUnwrap(CycleOrdering.sortedSlots(selection.day.slots).first)
        let canonicalExerciseID = slot.exerciseId
        let sameClusterReplacement = try XCTUnwrap(
            exercises.first { $0.name == "Flat DB Press" }
        )
        let cluster2FutureDay = try XCTUnwrap(template.days.first { $0.position == 4 })
        let cluster2FutureSlot = try XCTUnwrap(
            CycleOrdering.sortedSlots(cluster2FutureDay.slots).first
        )
        let maskingPreference = ClusterExercisePreference(
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            templateDayPosition: selection.day.position,
            slotPosition: slot.position,
            exerciseId: sameClusterReplacement.id
        )
        let futureCollisionPreference = ClusterExercisePreference(
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            templateDayPosition: cluster2FutureDay.position,
            slotPosition: cluster2FutureSlot.position,
            exerciseId: canonicalExerciseID
        )
        let preferences = [maskingPreference, futureCollisionPreference]
        context.insert(template)
        context.insert(cycle)
        preferences.forEach(context.insert)
        states.forEach(context.insert)
        try context.save()

        XCTAssertNoThrow(try FixedCycleClusterProgramService.validatePersistentExercisePreferences(
            template: template,
            exerciseIDsByPreferenceKey: FixedCycleClusterProgramService
                .persistentExerciseIDsByKey(preferences: preferences)
        ))
        XCTAssertThrowsError(try FixedCycleWorkoutService.resetClusterSlotToProgramDefault(
            sessionId: UUID(),
            template: template,
            activeSelections: selections,
            selection: selection,
            slot: slot,
            currentExerciseId: sameClusterReplacement.id,
            entries: [],
            preferences: preferences,
            overrides: [],
            modelContext: context
        )) { error in
            XCTAssertEqual(error as? FixedCycleWorkoutError, .exerciseAlreadyExists)
        }
        XCTAssertEqual(
            try context.fetchCount(FetchDescriptor<ClusterExercisePreference>()),
            2
        )
    }

    func testClusterOccurrenceFreezesReplacementExerciseWithStructuralProgressionKey() throws {
        let (exercises, template, cycle, states) = try program()
        let selection = try FixedCycleClusterProgramService.selection(
            cluster: .cluster1,
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        let slot = try XCTUnwrap(CycleOrdering.sortedSlots(selection.day.slots).first)
        let replacement = try XCTUnwrap(exercises.first { $0.name == "Flat DB Press" })
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        let override = ClusterExerciseOccurrenceOverride(
            sessionId: session.id,
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            templateDayPosition: selection.day.position,
            slotPosition: slot.position,
            exerciseId: replacement.id
        )
        let entry = SetEntry(
            sessionId: session.id,
            exerciseId: replacement.id,
            setIndex: 1,
            weight: 55,
            reps: 9,
            isLocked: true
        )
        let occurrence = try FixedCycleClusterProgramService.makeOccurrence(
            session: session,
            selection: selection,
            exercises: exercises,
            entries: [entry],
            resistanceProfiles: [],
            overrides: [override]
        )
        let snapshot = try XCTUnwrap(occurrence.exerciseSnapshots.first {
            $0.position == slot.position
        })
        XCTAssertEqual(snapshot.exerciseId, replacement.id)
        XCTAssertEqual(snapshot.exerciseName, replacement.name)
        XCTAssertEqual(snapshot.completionStatus, .performed)
        XCTAssertEqual(snapshot.progressionKey, FixedCycleClusterProgramService.progressionKey(
            cluster: selection.cluster,
            effectiveStep: selection.effectiveStep,
            slotPosition: slot.position
        ))
    }

    func testEveryWorkoutSelectsAllThreeCurrentClustersWithoutUsingCurrentDayIndex() throws {
        let (_, template, cycle, states) = try program()
        cycle.currentDayIndex = 14
        states.first { $0.clusterID == "cluster-1" }?.positionIndex = 2
        states.first { $0.clusterID == "cluster-2" }?.positionIndex = 4
        states.first { $0.clusterID == "cluster-3" }?.positionIndex = 5

        let selections = try FixedCycleClusterProgramService.selections(
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )

        XCTAssertEqual(selections.map(\.cluster), [.cluster1, .cluster2, .cluster3])
        XCTAssertEqual(selections.map(\.absoluteStep), [2, 4, 5])
        XCTAssertEqual(selections.map(\.day.position), [2, 7, 14])
    }

    func testClusteredFinishRejectsEnteredWorkInUncompletedClusterBeforeDiscardingIt() throws {
        let (exercises, template, cycle, states) = try program()
        let selections = try FixedCycleClusterProgramService.selections(
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        let selection = try FixedCycleClusterProgramService.selection(
            cluster: .cluster2,
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        let performedExercise = try XCTUnwrap(selection.day.slots.first?.exerciseId)
        let uncompletedSelection = try FixedCycleClusterProgramService.selection(
            cluster: .cluster3,
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        let uncompletedExercise = try XCTUnwrap(uncompletedSelection.day.slots.first?.exerciseId)
        let performedEntry = SetEntry(
            sessionId: session.id,
            exerciseId: performedExercise,
            setIndex: 1,
            weight: 100,
            reps: 10,
            isLocked: true
        )
        let strayUncompletedEntry = SetEntry(
            sessionId: session.id,
            exerciseId: uncompletedExercise,
            setIndex: 1,
            weight: 25,
            reps: 12,
            isLocked: true
        )
        let occurrence = try FixedCycleClusterProgramService.makeOccurrence(
            session: session,
            selection: selection,
            exercises: exercises,
            entries: [performedEntry, strayUncompletedEntry],
            resistanceProfiles: []
        )
        _ = try FixedCycleClusterProgramService.advanceCompletedCluster(
            selection: selection,
            occurrence: occurrence,
            states: states
        )

        XCTAssertTrue(FixedCycleWorkoutService.canIntentionallyComplete(
            sessionId: session.id,
            entries: [performedEntry, strayUncompletedEntry],
            isClusteredProgram: true,
            hasCompletedCluster: true
        ))
        let pointerPositions = states.map(\.positionIndex)
        XCTAssertThrowsError(try FixedCycleWorkoutService.validateClusteredFinish(
            sessionId: session.id,
            entries: [performedEntry, strayUncompletedEntry],
            selections: selections,
            occurrences: [occurrence]
        )) { error in
            XCTAssertEqual(
                error as? FixedCycleWorkoutError,
                .uncompletedClusterWork([.cluster3])
            )
            XCTAssertEqual(
                error.localizedDescription,
                "Complete or clear the entered work in Cluster 3 before finishing the workout."
            )
        }

        XCTAssertEqual(session.status, .draft)
        XCTAssertNil(session.finishedAt)
        XCTAssertEqual(performedEntry.reps, 10)
        XCTAssertTrue(performedEntry.isLocked)
        XCTAssertEqual(strayUncompletedEntry.reps, 12)
        XCTAssertTrue(strayUncompletedEntry.isLocked)
        XCTAssertEqual(states.map(\.positionIndex), pointerPositions)
        XCTAssertEqual(states.map(\.positionIndex), [0, 1, 0])

        XCTAssertEqual(
            FixedCycleWorkoutService.completedClusterExerciseIds(
                sessionId: session.id,
                occurrences: [occurrence]
            ),
            [performedExercise]
        )
        XCTAssertEqual(
            FixedCycleWorkoutService.retainedCompletedClusterEntries(
                sessionId: session.id,
                entries: [performedEntry, strayUncompletedEntry],
                occurrences: [occurrence],
                uncompletedClusterExerciseIds: Set(uncompletedSelection.day.slots.map(\.exerciseId))
            ).map(\.id),
            [performedEntry.id]
        )
    }

    func testClusteredFinishAllowsUntouchedClustersAndUnlockedPrefills() throws {
        let (exercises, template, cycle, states) = try program()
        let selections = try FixedCycleClusterProgramService.selections(
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        let completedSelection = try XCTUnwrap(
            selections.first { $0.cluster == .cluster1 }
        )
        let untouchedSelection = try XCTUnwrap(
            selections.first { $0.cluster == .cluster3 }
        )
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        let unlockedPrefill = SetEntry(
            sessionId: session.id,
            exerciseId: try XCTUnwrap(untouchedSelection.day.slots.first?.exerciseId),
            setIndex: 1,
            weight: 25,
            reps: 12,
            isLocked: false
        )
        let occurrence = try FixedCycleClusterProgramService.makeOccurrence(
            session: session,
            selection: completedSelection,
            exercises: exercises,
            entries: [unlockedPrefill],
            resistanceProfiles: []
        )

        XCTAssertNoThrow(try FixedCycleWorkoutService.validateClusteredFinish(
            sessionId: session.id,
            entries: [unlockedPrefill],
            selections: selections,
            occurrences: [occurrence]
        ))
        XCTAssertEqual(
            FixedCycleWorkoutService.uncompletedClustersWithEnteredWork(
                sessionId: session.id,
                entries: [unlockedPrefill],
                selections: selections,
                occurrences: [occurrence]
            ),
            []
        )
    }

    func testClusteredFinishValidationAndExportRetainOnlyPerformedOccurrenceWork() throws {
        let (exercises, template, cycle, states) = try program()
        let selections = try FixedCycleClusterProgramService.selections(
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        let selection = try XCTUnwrap(
            selections.first { $0.cluster == .cluster3 }
        )
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        let entry = SetEntry(
            sessionId: session.id,
            exerciseId: try XCTUnwrap(selection.day.slots.first?.exerciseId),
            setIndex: 1,
            weight: 25,
            reps: 12,
            isLocked: true
        )
        let occurrence = try FixedCycleClusterProgramService.makeOccurrence(
            session: session,
            selection: selection,
            exercises: exercises,
            entries: [entry],
            resistanceProfiles: []
        )
        _ = try FixedCycleClusterProgramService.advanceCompletedCluster(
            selection: selection,
            occurrence: occurrence,
            states: states
        )

        XCTAssertNoThrow(try FixedCycleWorkoutService.validateClusteredFinish(
            sessionId: session.id,
            entries: [entry],
            selections: selections,
            occurrences: [occurrence]
        ))
        XCTAssertEqual(
            FixedCycleWorkoutService.retainedCompletedClusterEntries(
                sessionId: session.id,
                entries: [entry],
                occurrences: [occurrence]
            ).map(\.id),
            [entry.id]
        )
        XCTAssertEqual(states.map(\.positionIndex), [0, 0, 1])

        let metadata = SessionExportService.fixedCycleMetadata(
            session: session,
            template: template,
            day: selection.day,
            exercises: exercises,
            setEntries: [entry],
            readiness: [],
            overrides: [],
            clusterOccurrences: [occurrence],
            clusterRotationStates: states
        )
        XCTAssertEqual(
            SessionExportService.exportableSetEntries(
                [entry],
                fixedCycleMetadata: metadata
            ).map(\.id),
            [entry.id]
        )
    }

    func testClusteredDraftCarriesForwardManualSetCountReduction() {
        let effort = ExerciseEffortLookupResult(
            sessionId: UUID(),
            completedAt: Date(timeIntervalSince1970: 100),
            sourceKind: .fixedCycle,
            matchKind: .sameProgressionIdentity,
            cycleName: FixedCycleClusterProgramService.templateName,
            dayLabel: "Cluster 1 · A",
            rows: [
                ComparableSetRow(setIndex: 1, weight: 20, reps: 12, isLocked: true),
                ComparableSetRow(setIndex: 2, weight: 20, reps: 10, isLocked: true)
            ],
            resistanceProfile: nil,
            profileComparison: .unknown
        )

        XCTAssertEqual(
            FixedCycleWorkoutService.draftSetCount(defaultSetCount: 3, effort: effort),
            2
        )
        XCTAssertEqual(
            FixedCycleWorkoutService.draftSetCount(defaultSetCount: 3, effort: nil),
            3
        )
    }

    func testDraftSetCountDoesNotCopyIneligibleProfileHistory() {
        let effort = ExerciseEffortLookupResult(
            sessionId: UUID(), completedAt: Date(timeIntervalSince1970: 100),
            sourceKind: .fixedCycle, matchKind: .globalLatest,
            cycleName: nil, dayLabel: nil,
            rows: (1...3).map { ComparableSetRow(setIndex: $0, weight: 20, reps: 12, isLocked: true) },
            resistanceProfile: nil, profileComparison: .unknown
        )
        XCTAssertFalse(effort.isProgressionPrefillEligible)
        XCTAssertEqual(FixedCycleWorkoutService.draftSetCount(defaultSetCount: 2, effort: effort), 2)
    }

    func testTemplateReusesExistingCatalogIdentitiesBeforeFreshFallbacks() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let existingFlye = Exercise(
            name: "Incline Press-Flye",
            primaryMuscle: .chest,
            type: .isolation,
            equipment: .dumbbell
        )
        let existingGripper = Exercise(
            name: "Captain of Crush",
            primaryMuscle: .forearms,
            type: .isolation,
            equipment: .machine
        )
        let existingDumbbellWristCurl = Exercise(
            name: "Bench-Supported Wrist Curl",
            primaryMuscle: .forearms,
            type: .isolation,
            equipment: .dumbbell
        )
        context.insert(existingFlye)
        context.insert(existingGripper)
        context.insert(existingDumbbellWristCurl)
        try context.save()
        let catalog = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: catalog)

        XCTAssertEqual(
            template.days.first { $0.position == 2 }?.slots.first?.exerciseId,
            existingFlye.id
        )
        XCTAssertEqual(
            template.days.first { $0.position == 14 }?.slots.last?.exerciseId,
            existingGripper.id
        )
        XCTAssertNotEqual(
            template.days.first { $0.position == 10 }?.slots.last?.exerciseId,
            existingDumbbellWristCurl.id
        )
        XCTAssertFalse(catalog.contains { $0.name == "Incline DB Press-Flye" })
        XCTAssertFalse(catalog.contains { $0.name == "Captains of Crush" })
    }

    func testCatalogDoesNotDuplicateEstablishedNamesAfterPartialPatchSeeding() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let partialPatchFlye = Exercise(
            name: "Incline DB Press-Flye",
            primaryMuscle: .chest,
            type: .compound,
            equipment: .dumbbell
        )
        let partialPatchGripper = Exercise(
            name: "Captains of Crush",
            primaryMuscle: .forearms,
            type: .isolation,
            equipment: .bodyweight
        )
        context.insert(partialPatchFlye)
        context.insert(partialPatchGripper)
        try context.save()

        let catalog = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: catalog)

        XCTAssertFalse(catalog.contains { $0.name == "Incline Press-Flye" })
        XCTAssertFalse(catalog.contains { $0.name == "Captain of Crush" })
        XCTAssertEqual(
            template.days.first { $0.position == 2 }?.slots.first?.exerciseId,
            partialPatchFlye.id
        )
        XCTAssertEqual(
            template.days.first { $0.position == 14 }?.slots.last?.exerciseId,
            partialPatchGripper.id
        )
    }

    func testResolvingDraftSelectionsDoesNotAdvanceAnyPointer() throws {
        let (_, template, cycle, states) = try program()
        _ = try FixedCycleClusterProgramService.selections(
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        _ = try FixedCycleClusterProgramService.selections(
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        XCTAssertEqual(states.map(\.positionIndex), [0, 0, 0])
        XCTAssertFalse(FixedCycleWorkoutService.canIntentionallyComplete(
            sessionId: UUID(),
            entries: [],
            isClusteredProgram: true,
            hasCompletedCluster: false
        ))
        XCTAssertTrue(FixedCycleWorkoutService.canIntentionallyComplete(
            sessionId: UUID(),
            entries: [],
            isClusteredProgram: true,
            hasCompletedCluster: true
        ))
    }

    func testProgressionKeysShareOnlyTheSpecifiedModuloIdentity() {
        func key(
            _ cluster: FixedCycleClusterProgramService.Cluster,
            _ step: Int,
            _ slot: Int
        ) -> String {
            FixedCycleClusterProgramService.progressionKey(
                cluster: cluster,
                effectiveStep: step,
                slotPosition: slot
            )
        }
        XCTAssertEqual(
            key(.cluster1, 0, 0),
            key(.cluster1, 3, 0)
        )
        XCTAssertEqual(
            key(.cluster2, 0, 1),
            key(.cluster2, 3, 1)
        )
        XCTAssertNotEqual(
            key(.cluster2, 0, 0),
            key(.cluster2, 2, 0)
        )
        XCTAssertEqual(
            key(.cluster3, 0, 0),
            key(.cluster3, 2, 0)
        )
        XCTAssertNotEqual(
            key(.cluster3, 0, 1),
            key(.cluster3, 2, 1)
        )
        XCTAssertTrue(key(.cluster2, 0, 0).contains(".v1."))
        let cycleID = UUID()
        XCTAssertNotEqual(
            ClusterRotationState.key(
                cycleInstanceId: cycleID,
                programVersionID: "program.v1",
                clusterID: "cluster-1"
            ),
            ClusterRotationState.key(
                cycleInstanceId: cycleID,
                programVersionID: "program.v2",
                clusterID: "cluster-1"
            )
        )
    }

    func testOccurrenceFreezesExactVOLTRAProfileAndProgressionIdentity() throws {
        try assertFrozenVOLTRAProfile(.voltra(chainType: .inverseChains, chainPercent: 70, eccentricPercent: 30))
    }

    func testOccurrenceFreezesAbsoluteVOLTRAProfileAndProgressionIdentity() throws {
        try assertFrozenVOLTRAProfile(.voltra(chainType: .inverseChains, chainPounds: 35, eccentricPounds: 35))
    }

    private func assertFrozenVOLTRAProfile(_ profileValue: ResistanceProfileValue) throws {
        let (exercises, template, cycle, states) = try program()
        let selection = try FixedCycleClusterProgramService.selection(
            cluster: .cluster3,
            template: template,
            cycleInstanceId: cycle.id,
            states: states.map {
                $0.clusterID == FixedCycleClusterProgramService.Cluster.cluster3.rawValue
                    ? ClusterRotationState(
                        cycleInstanceId: cycle.id,
                        templateId: template.id,
                        programVersionID: $0.programVersionID,
                        clusterID: $0.clusterID,
                        positionIndex: 3
                    )
                    : $0
            }
        )
        let wrist = try XCTUnwrap(selection.day.slots.last)
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        let profile = ExerciseResistanceProfile(
            workoutKind: .fixed,
            sessionId: session.id,
            exerciseId: wrist.exerciseId,
            resistanceSource: profileValue.resistanceSource,
            chainType: profileValue.chainType,
            chainPercent: profileValue.chainPercent,
            eccentricPercent: profileValue.eccentricPercent,
            chainPounds: profileValue.chainPounds,
            eccentricPounds: profileValue.eccentricPounds
        )
        let entry = SetEntry(
            sessionId: session.id,
            exerciseId: wrist.exerciseId,
            setIndex: 1,
            weight: 20,
            reps: 12,
            isLocked: true
        )

        let occurrence = try FixedCycleClusterProgramService.makeOccurrence(
            session: session,
            selection: selection,
            exercises: exercises,
            entries: [entry],
            resistanceProfiles: [profile]
        )
        let snapshot = try XCTUnwrap(occurrence.exerciseSnapshots.last)
        XCTAssertEqual(snapshot.resistanceProfile, profileValue)
        profile.chainPounds = 99
        profile.eccentricPounds = 99
        XCTAssertEqual(occurrence.exerciseSnapshots.last?.resistanceProfile, profileValue)
        let encoded = try JSONEncoder().encode(occurrence.exerciseSnapshots)
        XCTAssertEqual(try JSONDecoder().decode([ClusterExerciseProgressionSnapshot].self, from: encoded).last?.resistanceProfile, profileValue)
        XCTAssertEqual(snapshot.completionStatus, .performed)
        XCTAssertEqual(
            snapshot.progressionKey,
            FixedCycleClusterProgramService.progressionKey(
                cluster: .cluster3,
                effectiveStep: 3,
                slotPosition: wrist.position
            )
        )

        let skippedOccurrence = try FixedCycleClusterProgramService.makeOccurrence(
            session: Session(cycleInstanceId: cycle.id, cycleDayIndex: 0),
            selection: selection,
            exercises: exercises,
            entries: [],
            resistanceProfiles: []
        )
        XCTAssertNil(skippedOccurrence.exerciseSnapshots.last?.resistanceProfile)

        let unprofiledSession = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        let unprofiledEntry = SetEntry(
            sessionId: unprofiledSession.id,
            exerciseId: wrist.exerciseId,
            setIndex: 1,
            weight: 20,
            reps: 12,
            isLocked: true
        )
        let unprofiledOccurrence = try FixedCycleClusterProgramService.makeOccurrence(
            session: unprofiledSession,
            selection: selection,
            exercises: exercises,
            entries: [unprofiledEntry],
            resistanceProfiles: []
        )
        let unprofiledSnapshot = try XCTUnwrap(unprofiledOccurrence.exerciseSnapshots.last)
        XCTAssertEqual(unprofiledSnapshot.completionStatus, .performed)
        XCTAssertNil(unprofiledSnapshot.resistanceProfile)
    }

    func testPrefillPrioritizesExactKeyAndProfileThenSameKeyAnyProfileThenGlobal() throws {
        let exerciseID = UUID()
        let cycleID = UUID()
        let templateID = UUID()
        let key = "program.v1.cluster-2.biceps.a"
        let exactProfile = ResistanceProfileValue.voltra(
            chainType: .inverseChains,
            chainPercent: 70,
            eccentricPercent: 30
        )
        let otherProfile = ResistanceProfileValue.voltra(
            chainType: .inverseChains,
            chainPercent: 25,
            eccentricPercent: 25
        )
        func completed(_ time: TimeInterval) -> Session {
            Session(
                cycleInstanceId: cycleID,
                cycleDayIndex: 0,
                finishedAt: Date(timeIntervalSince1970: time),
                status: .completed
            )
        }
        let exact = completed(100)
        let sameKeyOtherProfile = completed(200)
        let global = completed(300)
        let otherKey = completed(400)
        func row(_ session: Session, _ weight: Double, setIndex: Int = 1) -> SetEntry {
            SetEntry(
                sessionId: session.id,
                exerciseId: exerciseID,
                setIndex: setIndex,
                weight: weight,
                reps: 10,
                isLocked: true
            )
        }
        func occurrence(_ session: Session, _ profile: ResistanceProfileValue) throws -> ClusterOccurrenceRecord {
            try ClusterOccurrenceRecord(
                sessionId: session.id,
                cycleInstanceId: cycleID,
                templateId: templateID,
                programVersionID: "program.v1",
                clusterID: "cluster-2",
                positionIndex: 0,
                templateDayPosition: 3,
                dayLabel: "Cluster 2 · A",
                exerciseSnapshots: [
                    ClusterExerciseProgressionSnapshot(
                        position: 2,
                        exerciseId: exerciseID,
                        exerciseName: "Curl",
                        muscle: .biceps,
                        prescribedSetCount: 3,
                        progressionKey: key,
                        resistanceProfile: profile,
                        completionStatus: .performed
                    )
                ]
            )
        }
        let otherKeyOccurrence = try ClusterOccurrenceRecord(
            sessionId: otherKey.id,
            cycleInstanceId: cycleID,
            templateId: templateID,
            programVersionID: "program.v1",
            clusterID: "cluster-2",
            positionIndex: 1,
            templateDayPosition: 4,
            dayLabel: "Cluster 2 · B",
            exerciseSnapshots: [
                ClusterExerciseProgressionSnapshot(
                    position: 2,
                    exerciseId: exerciseID,
                    exerciseName: "Curl",
                    muscle: .biceps,
                    prescribedSetCount: 3,
                    progressionKey: "program.v1.cluster-2.biceps.b",
                    resistanceProfile: exactProfile,
                    completionStatus: .performed
                )
            ]
        )
        let occurrences = try [
            occurrence(exact, exactProfile),
            occurrence(sameKeyOtherProfile, otherProfile),
            otherKeyOccurrence
        ]
        let sessions = [exact, sameKeyOtherProfile, global, otherKey]
        let entries = (1...3).map { row(exact, 70, setIndex: $0) }
            + [row(sameKeyOtherProfile, 25)]
            + (1...4).map { row(global, 99, setIndex: $0) }
            + (1...5).map { row(otherKey, 400, setIndex: $0) }

        let exactResult = ExerciseEffortLookupService.fixedCycleEffort(
            exerciseId: exerciseID,
            cycleInstanceId: cycleID,
            cycleDayIndex: 0,
            adaptiveSessions: [],
            adaptiveSetEntries: [],
            rotationSessions: sessions,
            rotationSetEntries: entries,
            progressionKey: key,
            progressionOccurrences: occurrences,
            resistanceRequirement: .cable(exactProfile)
        )
        XCTAssertEqual(exactResult?.sessionId, exact.id)
        XCTAssertEqual(exactResult?.rows.first?.weight, 70)
        XCTAssertEqual(FixedCycleWorkoutService.draftSetCount(defaultSetCount: 2, effort: exactResult), 3,
            "Exact-profile history wins over newer counts from other profiles or keys")

        let sameKeyFallback = ExerciseEffortLookupService.fixedCycleEffort(
            exerciseId: exerciseID,
            cycleInstanceId: cycleID,
            cycleDayIndex: 0,
            adaptiveSessions: [],
            adaptiveSetEntries: [],
            rotationSessions: sessions,
            rotationSetEntries: entries,
            progressionKey: key,
            progressionOccurrences: occurrences,
            resistanceRequirement: .cable(.weightStack)
        )
        XCTAssertEqual(sameKeyFallback?.sessionId, sameKeyOtherProfile.id)
        XCTAssertTrue(sameKeyFallback?.isProgressionPrefillEligible == true)
        XCTAssertEqual(FixedCycleWorkoutService.draftSetCount(defaultSetCount: 2, effort: sameKeyFallback), 1,
            "The same-key alternate-profile fallback keeps its own literal count")

        let globalFallback = ExerciseEffortLookupService.fixedCycleEffort(
            exerciseId: exerciseID,
            cycleInstanceId: cycleID,
            cycleDayIndex: 0,
            adaptiveSessions: [],
            adaptiveSetEntries: [],
            rotationSessions: sessions,
            rotationSetEntries: entries,
            progressionKey: "fresh-versioned-key",
            progressionOccurrences: occurrences
        )
        XCTAssertEqual(globalFallback?.sessionId, global.id)
        XCTAssertEqual(globalFallback?.matchKind, .globalLatest)
        XCTAssertEqual(FixedCycleWorkoutService.draftSetCount(defaultSetCount: 2, effort: globalFallback), 4,
            "Safe unkeyed history supplies its count without pooling versioned efforts")
    }

    func testFreshProgressionKeyFallbackExcludesEveryVersionedSession() throws {
        let exerciseID = UUID()
        let cycleID = UUID()
        let templateID = UUID()
        let legacy = Session(
            cycleInstanceId: cycleID,
            cycleDayIndex: 0,
            finishedAt: Date(timeIntervalSince1970: 100),
            status: .completed
        )
        let beltSquatC = Session(
            cycleInstanceId: cycleID,
            cycleDayIndex: 2,
            finishedAt: Date(timeIntervalSince1970: 300),
            status: .completed
        )
        let versionedAdaptiveID = UUID()
        let versionedAdaptive = AdaptiveWorkoutSession(
            id: versionedAdaptiveID,
            generatedPlanId: UUID(),
            finishedAt: Date(timeIntervalSince1970: 400),
            status: .completed
        )

        func occurrence(
            sessionId: UUID,
            key: String,
            clusterID: String
        ) throws -> ClusterOccurrenceRecord {
            try ClusterOccurrenceRecord(
                sessionId: sessionId,
                cycleInstanceId: cycleID,
                templateId: templateID,
                programVersionID: "program.v1",
                clusterID: clusterID,
                positionIndex: 0,
                templateDayPosition: 0,
                dayLabel: "Versioned Belt Squat",
                exerciseSnapshots: [
                    ClusterExerciseProgressionSnapshot(
                        position: 0,
                        exerciseId: exerciseID,
                        exerciseName: "Belt Squat",
                        muscle: .quads,
                        prescribedSetCount: 3,
                        progressionKey: key,
                        resistanceProfile: nil,
                        completionStatus: .performed
                    )
                ]
            )
        }

        let result = ExerciseEffortLookupService.fixedCycleEffort(
            exerciseId: exerciseID,
            cycleInstanceId: cycleID,
            cycleDayIndex: 0,
            adaptiveSessions: [versionedAdaptive],
            adaptiveSetEntries: [
                AdaptiveSetEntry(
                    adaptiveSessionId: versionedAdaptive.id,
                    occurrenceId: UUID(),
                    exerciseId: exerciseID,
                    setIndex: 1,
                    weight: 400,
                    reps: 10,
                    isLocked: true
                )
            ],
            rotationSessions: [legacy, beltSquatC],
            rotationSetEntries: [
                SetEntry(
                    sessionId: legacy.id,
                    exerciseId: exerciseID,
                    setIndex: 1,
                    weight: 100,
                    reps: 10,
                    isLocked: true
                ),
                SetEntry(
                    sessionId: beltSquatC.id,
                    exerciseId: exerciseID,
                    setIndex: 1,
                    weight: 300,
                    reps: 10,
                    isLocked: true
                )
            ],
            progressionKey: "program.v1.cluster-1.quads.a",
            progressionOccurrences: [
                try occurrence(
                    sessionId: beltSquatC.id,
                    key: "program.v1.cluster-1.quads.c",
                    clusterID: "cluster-1"
                ),
                try occurrence(
                    sessionId: versionedAdaptiveID,
                    key: "program.v1.cluster-1.quads.d",
                    clusterID: "cluster-2"
                )
            ]
        )

        XCTAssertEqual(result?.sessionId, legacy.id)
        XCTAssertEqual(result?.rows.first?.weight, 100)
        XCTAssertEqual(result?.matchKind, .globalLatest)
    }

    func testClusterMetadataRoundTripsOccurrenceAndExplicitPointers() throws {
        let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)
        let sourceContainer = OpenLiftModelContainerFactory.makeInMemory(schema: schema)
        let sourceContext = ModelContext.forTest(sourceContainer)
        let catalog = try BootstrapDataService.ensureExerciseCatalog(modelContext: sourceContext)
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: catalog)
        let cycle = ActiveCycleInstance(templateId: template.id)
        let states = FixedCycleClusterProgramService.makeRotationStates(
            cycleInstanceId: cycle.id,
            templateId: template.id
        )
        let session = Session(
            cycleInstanceId: cycle.id,
            cycleDayIndex: 0,
            cycleNameSnapshot: template.name,
            dayLabelSnapshot: "Cluster 1",
            finishedAt: Date(timeIntervalSince1970: 500),
            status: .completed
        )
        let selection = try FixedCycleClusterProgramService.selection(
            cluster: .cluster1,
            template: template,
            cycleInstanceId: cycle.id,
            states: states
        )
        let first = try XCTUnwrap(selection.day.slots.first)
        let entry = SetEntry(
            sessionId: session.id,
            exerciseId: first.exerciseId,
            setIndex: 1,
            weight: 60,
            reps: 10,
            isLocked: true
        )
        let occurrence = try FixedCycleClusterProgramService.makeOccurrence(
            session: session,
            selection: selection,
            exercises: catalog,
            entries: [entry],
            resistanceProfiles: []
        )
        _ = try FixedCycleClusterProgramService.advanceCompletedCluster(
            selection: selection,
            occurrence: occurrence,
            states: states
        )
        let durableExercise = try XCTUnwrap(catalog.first { $0.name == "Flat DB Press" })
        let preference = ClusterExercisePreference(
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            templateDayPosition: 1,
            slotPosition: 0,
            exerciseId: durableExercise.id,
            updatedAt: Date(timeIntervalSince1970: 490)
        )
        let occurrenceOverride = ClusterExerciseOccurrenceOverride(
            sessionId: session.id,
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            templateDayPosition: selection.day.position,
            slotPosition: 1,
            exerciseId: durableExercise.id,
            createdAt: Date(timeIntervalSince1970: 495)
        )
        let metadata = SessionExportService.fixedCycleMetadata(
            session: session,
            template: template,
            day: selection.day,
            exercises: catalog,
            setEntries: [entry],
            readiness: [],
            overrides: [],
            clusterOccurrences: [occurrence],
            clusterRotationStates: states,
            clusterExercisePreferences: [preference],
            clusterExerciseOverrides: [occurrenceOverride]
        )
        XCTAssertEqual(metadata.schema_version, 4)
        XCTAssertEqual(metadata.ordered_exercises.map(\.exercise_id), [first.exerciseId.uuidString])
        XCTAssertEqual(metadata.cluster_occurrences?.first?.exercises.count, 2)
        XCTAssertEqual(
            metadata.cluster_occurrences?.first?.exercises.map(\.completion_status),
            [ClusterExerciseCompletionStatus.performed.rawValue,
             ClusterExerciseCompletionStatus.skipped.rawValue]
        )
        XCTAssertEqual(metadata.cluster_occurrences?.first?.exercises.first?.progression_key,
                       occurrence.exerciseSnapshots.first?.progressionKey)
        XCTAssertEqual(metadata.cluster_exercise_preferences?.first?.template_day_position, 1)
        XCTAssertEqual(metadata.cluster_exercise_overrides?.first?.session_id, session.id.uuidString)

        let destinationContainer = OpenLiftModelContainerFactory.makeInMemory(schema: schema)
        let destinationContext = ModelContext.forTest(destinationContainer)
        let destinationCatalog = try BootstrapDataService.ensureExerciseCatalog(modelContext: destinationContext)
        let destinationTemplate = try FixedCycleClusterProgramService.makeTemplate(exercises: destinationCatalog)
        destinationTemplate.id = template.id
        let destinationCycle = ActiveCycleInstance(id: cycle.id, templateId: destinationTemplate.id)
        destinationContext.insert(destinationTemplate)
        destinationContext.insert(destinationCycle)
        try destinationContext.save()
        let exercise = try XCTUnwrap(catalog.first { $0.id == first.exerciseId })
        let payload = SessionExportService.ExportPayload(
            session_id: session.id.uuidString,
            cycle_name: template.name,
            cycle_day_index: 0,
            date: ISO8601DateFormatter().string(from: session.finishedAt!),
            exercises: [
                .init(
                    exercise_id: exercise.id.uuidString,
                    exercise_name: exercise.name,
                    muscle: exercise.primaryMuscle.rawValue,
                    sets: [.init(set_index: 1, weight: 60, reps: 10)]
                )
            ],
            workout_kind: "rotation",
            fixed_cycle: metadata
        )
        _ = try BootstrapDataService.reconcileWorkoutExports(
            [payload],
            cycle: destinationCycle,
            modelContext: destinationContext
        )

        let hydrated = try destinationContext.fetch(FetchDescriptor<ClusterOccurrenceRecord>())
        let hydratedStates = try destinationContext.fetch(FetchDescriptor<ClusterRotationState>())
        XCTAssertEqual(hydrated.count, 1)
        XCTAssertEqual(hydrated.first?.exerciseSnapshots.first?.progressionKey,
                       occurrence.exerciseSnapshots.first?.progressionKey)
        XCTAssertEqual(hydratedStates.first { $0.clusterID == "cluster-1" }?.positionIndex, 1)
        XCTAssertFalse(hydratedStates.first { $0.clusterID == "cluster-1" }?.isDerived ?? true)
        let hydratedPreferences = try destinationContext.fetch(FetchDescriptor<ClusterExercisePreference>())
        let hydratedOverrides = try destinationContext.fetch(FetchDescriptor<ClusterExerciseOccurrenceOverride>())
        let destinationDurableExercise = try XCTUnwrap(
            destinationCatalog.first { $0.name == durableExercise.name }
        )
        XCTAssertEqual(hydratedPreferences.first?.exerciseId, destinationDurableExercise.id)
        XCTAssertEqual(hydratedPreferences.first?.templateDayPosition, 1)
        XCTAssertEqual(hydratedOverrides.first?.exerciseId, destinationDurableExercise.id)
    }

    func testRecoveryResetsInvalidPersistentClusterCollisionAndKeepsHistory() throws {
        let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)
        let sourceContainer = OpenLiftModelContainerFactory.makeInMemory(schema: schema)
        let sourceContext = ModelContext.forTest(sourceContainer)
        let sourceCatalog = try BootstrapDataService.ensureExerciseCatalog(
            modelContext: sourceContext
        )
        let sourceTemplate = try FixedCycleClusterProgramService.makeTemplate(
            exercises: sourceCatalog
        )
        let sourceCycle = ActiveCycleInstance(templateId: sourceTemplate.id)
        let states = FixedCycleClusterProgramService.makeRotationStates(
            cycleInstanceId: sourceCycle.id,
            templateId: sourceTemplate.id
        )
        let selection = try FixedCycleClusterProgramService.selection(
            cluster: .cluster1,
            template: sourceTemplate,
            cycleInstanceId: sourceCycle.id,
            states: states
        )
        let slot = try XCTUnwrap(CycleOrdering.sortedSlots(selection.day.slots).first)
        let futureCluster2Exercise = try XCTUnwrap(
            sourceCatalog.first { $0.name == "Stiff-Leg Deadlift" }
        )
        let sourceCanonicalExercise = try XCTUnwrap(
            sourceCatalog.first { $0.id == slot.exerciseId }
        )
        let preference = ClusterExercisePreference(
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            templateDayPosition: selection.day.position,
            slotPosition: slot.position,
            exerciseId: futureCluster2Exercise.id,
            updatedAt: Date(timeIntervalSince1970: 900)
        )
        let finishedAt = Date(timeIntervalSince1970: 1_000)
        let sourceSession = Session(
            cycleInstanceId: sourceCycle.id,
            cycleDayIndex: selection.day.position,
            cycleNameSnapshot: sourceTemplate.name,
            dayLabelSnapshot: selection.day.label,
            finishedAt: finishedAt,
            status: .completed
        )
        let completedSet = SetEntry(
            sessionId: sourceSession.id,
            exerciseId: slot.exerciseId,
            setIndex: 1,
            weight: 55,
            reps: 9,
            isLocked: true
        )
        let metadata = SessionExportService.fixedCycleMetadata(
            session: sourceSession,
            template: sourceTemplate,
            day: selection.day,
            exercises: sourceCatalog,
            setEntries: [completedSet],
            readiness: [],
            overrides: [],
            clusterExercisePreferences: [preference]
        )
        let payload = SessionExportService.ExportPayload(
            session_id: sourceSession.id.uuidString,
            cycle_name: sourceTemplate.name,
            cycle_day_index: selection.day.position,
            date: ISO8601DateFormatter().string(from: finishedAt),
            exercises: [
                .init(
                    exercise_id: slot.exerciseId.uuidString,
                    exercise_name: sourceCanonicalExercise.name,
                    muscle: slot.muscle.rawValue,
                    sets: [.init(set_index: 1, weight: 55, reps: 9)]
                )
            ],
            workout_kind: "rotation",
            fixed_cycle: metadata
        )

        let destinationContainer = OpenLiftModelContainerFactory.makeInMemory(schema: schema)
        let destinationContext = ModelContext.forTest(destinationContainer)
        let destinationCatalog = try BootstrapDataService.ensureExerciseCatalog(
            modelContext: destinationContext
        )
        let destinationTemplate = try FixedCycleClusterProgramService.makeTemplate(
            exercises: destinationCatalog
        )
        let destinationCanonicalExercise = try XCTUnwrap(
            destinationCatalog.first { $0.name == sourceCanonicalExercise.name }
        )
        destinationTemplate.id = sourceTemplate.id
        let destinationCycle = ActiveCycleInstance(
            id: sourceCycle.id,
            templateId: destinationTemplate.id
        )
        let unrelatedVersionPreference = ClusterExercisePreference(
            programVersionID: "unrelated-program.v9",
            templateDayPosition: 99,
            slotPosition: 99,
            exerciseId: futureCluster2Exercise.id
        )
        let newerOrphanedCurrentPreference = ClusterExercisePreference(
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            templateDayPosition: 99,
            slotPosition: 99,
            exerciseId: destinationCanonicalExercise.id,
            updatedAt: finishedAt.addingTimeInterval(100)
        )
        destinationContext.insert(destinationTemplate)
        destinationContext.insert(destinationCycle)
        destinationContext.insert(unrelatedVersionPreference)
        destinationContext.insert(newerOrphanedCurrentPreference)
        try destinationContext.save()

        let result = try BootstrapDataService.reconcileWorkoutExports(
            [payload],
            cycle: destinationCycle,
            modelContext: destinationContext
        )
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.resetInvalidClusterExercisePreferences, 2)
        XCTAssertEqual(
            try destinationContext.fetchCount(FetchDescriptor<Session>()),
            1
        )
        let recoveredSet = try XCTUnwrap(
            try destinationContext.fetch(FetchDescriptor<SetEntry>()).first {
                $0.sessionId == sourceSession.id
                    && $0.exerciseId == destinationCanonicalExercise.id
            }
        )
        XCTAssertEqual(recoveredSet.weight, 55)
        XCTAssertEqual(recoveredSet.reps, 9)
        XCTAssertTrue(recoveredSet.isLocked)
        let recoveredPreferences = try destinationContext.fetch(
            FetchDescriptor<ClusterExercisePreference>()
        )
        XCTAssertFalse(recoveredPreferences.contains {
            $0.programVersionID == FixedCycleClusterProgramService.programVersionID
        })
        XCTAssertEqual(
            recoveredPreferences.first {
                $0.programVersionID == unrelatedVersionPreference.programVersionID
            }?.id,
            unrelatedVersionPreference.id
        )
        XCTAssertNoThrow(try FixedCycleClusterProgramService.validatePersistentExercisePreferences(
            template: destinationTemplate,
            exerciseIDsByPreferenceKey: [:]
        ))
        XCTAssertFalse(destinationContext.hasChanges)
    }

    func testRecoveryIngestsOldCustomSwapDefinitionAfterNewerResetSnapshot() throws {
        let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)
        let sourceContainer = OpenLiftModelContainerFactory.makeInMemory(schema: schema)
        let sourceContext = ModelContext.forTest(sourceContainer)
        let sourceCatalog = try BootstrapDataService.ensureExerciseCatalog(
            modelContext: sourceContext
        )
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: sourceCatalog)
        let cycle = ActiveCycleInstance(templateId: template.id)
        let selection = try FixedCycleClusterProgramService.selection(
            cluster: .cluster1,
            template: template,
            cycleInstanceId: cycle.id,
            states: FixedCycleClusterProgramService.makeRotationStates(
                cycleInstanceId: cycle.id,
                templateId: template.id
            )
        )
        let slot = try XCTUnwrap(CycleOrdering.sortedSlots(selection.day.slots).first)
        let custom = Exercise(
            name: "Recovery Custom Press",
            primaryMuscle: .chest,
            type: .compound,
            equipment: .dumbbell
        )
        try custom.validate()
        let oldDate = Date(timeIntervalSince1970: 1_000)
        let oldSession = Session(
            cycleInstanceId: cycle.id,
            cycleDayIndex: 0,
            cycleNameSnapshot: template.name,
            dayLabelSnapshot: selection.day.label,
            finishedAt: oldDate,
            status: .completed
        )
        let oldEntry = SetEntry(
            sessionId: oldSession.id,
            exerciseId: custom.id,
            setIndex: 1,
            weight: 42.5,
            reps: 9,
            isLocked: true
        )
        let occurrence = try ClusterOccurrenceRecord(
            sessionId: oldSession.id,
            cycleInstanceId: cycle.id,
            templateId: template.id,
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            clusterID: FixedCycleClusterProgramService.Cluster.cluster1.rawValue,
            absoluteStep: 0,
            templateDayPosition: selection.day.position,
            dayLabel: selection.day.label,
            completedAt: oldDate,
            exerciseSnapshots: [
                ClusterExerciseProgressionSnapshot(
                    position: slot.position,
                    exerciseId: custom.id,
                    exerciseName: custom.name,
                    muscle: slot.muscle,
                    prescribedSetCount: slot.defaultSetCount,
                    progressionKey: FixedCycleClusterProgramService.progressionKey(
                        cluster: .cluster1,
                        effectiveStep: 0,
                        slotPosition: slot.position
                    ),
                    resistanceProfile: nil,
                    completionStatus: .performed
                )
            ]
        )
        let oldPreference = ClusterExercisePreference(
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            templateDayPosition: selection.day.position,
            slotPosition: slot.position,
            exerciseId: custom.id,
            updatedAt: oldDate.addingTimeInterval(-10)
        )
        let oldMetadata = SessionExportService.fixedCycleMetadata(
            session: oldSession,
            template: template,
            day: selection.day,
            exercises: sourceCatalog + [custom],
            setEntries: [oldEntry],
            readiness: [],
            overrides: [],
            clusterOccurrences: [occurrence],
            clusterExercisePreferences: [oldPreference]
        )
        let oldExport = SessionExportService.ExportPayload(
            session_id: oldSession.id.uuidString,
            cycle_name: template.name,
            cycle_day_index: 0,
            date: ISO8601DateFormatter().string(from: oldDate),
            exercises: [
                .init(
                    exercise_id: custom.id.uuidString,
                    exercise_name: custom.name,
                    muscle: custom.primaryMuscle.rawValue,
                    sets: [.init(set_index: 1, weight: 42.5, reps: 9)]
                )
            ],
            workout_kind: "rotation",
            fixed_cycle: oldMetadata
        )

        let resetDate = oldDate.addingTimeInterval(100)
        let resetSession = Session(
            cycleInstanceId: cycle.id,
            cycleDayIndex: 0,
            cycleNameSnapshot: template.name,
            dayLabelSnapshot: selection.day.label,
            finishedAt: resetDate,
            status: .completed
        )
        let resetMetadata = SessionExportService.fixedCycleMetadata(
            session: resetSession,
            template: template,
            day: selection.day,
            exercises: sourceCatalog,
            setEntries: [],
            readiness: [],
            overrides: [],
            clusterExercisePreferences: []
        )
        let resetExport = SessionExportService.ExportPayload(
            session_id: resetSession.id.uuidString,
            cycle_name: template.name,
            cycle_day_index: 0,
            date: ISO8601DateFormatter().string(from: resetDate),
            exercises: [],
            workout_kind: "rotation",
            fixed_cycle: resetMetadata
        )

        let destinationContainer = OpenLiftModelContainerFactory.makeInMemory(schema: schema)
        let destinationContext = ModelContext.forTest(destinationContainer)
        let destinationCatalog = try BootstrapDataService.ensureExerciseCatalog(
            modelContext: destinationContext
        )
        let destinationTemplate = try FixedCycleClusterProgramService.makeTemplate(
            exercises: destinationCatalog
        )
        destinationTemplate.id = template.id
        let destinationCycle = ActiveCycleInstance(id: cycle.id, templateId: template.id)
        destinationContext.insert(destinationTemplate)
        destinationContext.insert(destinationCycle)
        try destinationContext.save()

        _ = try BootstrapDataService.reconcileWorkoutExports(
            [resetExport, oldExport],
            cycle: destinationCycle,
            modelContext: destinationContext
        )

        let recoveredCustom = try XCTUnwrap(
            try destinationContext.fetch(FetchDescriptor<Exercise>()).first {
                $0.name == custom.name
            }
        )
        XCTAssertEqual(recoveredCustom.id, custom.id)
        XCTAssertTrue(
            try destinationContext.fetch(FetchDescriptor<ClusterExercisePreference>()).isEmpty,
            "The newer reset snapshot is authoritative for current preference state"
        )
        let recoveredOccurrence = try XCTUnwrap(
            try destinationContext.fetch(FetchDescriptor<ClusterOccurrenceRecord>()).first {
                $0.sessionId == oldSession.id
            }
        )
        XCTAssertEqual(recoveredOccurrence.exerciseSnapshots.first?.exerciseId, custom.id)
        let recoveredSet = try XCTUnwrap(
            try destinationContext.fetch(FetchDescriptor<SetEntry>()).first {
                $0.sessionId == oldSession.id && $0.exerciseId == custom.id
            }
        )
        XCTAssertEqual(recoveredSet.weight, 42.5)
        XCTAssertEqual(recoveredSet.reps, 9)
        XCTAssertTrue(recoveredSet.isLocked)
    }

    func testClusteredRetryMetadataUsesFrozenOccurrenceAfterTemplateDeletion() throws {
        let templateID = UUID()
        let cycle = ActiveCycleInstance(templateId: templateID)
        let session = Session(
            cycleInstanceId: cycle.id,
            cycleDayIndex: 14,
            cycleNameSnapshot: "A Later Renamed Template",
            dayLabelSnapshot: "Cluster 2 · D",
            finishedAt: Date(timeIntervalSince1970: 800),
            status: .completed
        )
        let occurrence = try ClusterOccurrenceRecord(
            sessionId: session.id,
            cycleInstanceId: cycle.id,
            templateId: templateID,
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            clusterID: FixedCycleClusterProgramService.Cluster.cluster2.rawValue,
            positionIndex: 3,
            templateDayPosition: 6,
            dayLabel: "Cluster 2 · D",
            exerciseSnapshots: [
                ClusterExerciseProgressionSnapshot(
                    position: 1,
                    exerciseId: UUID(),
                    exerciseName: "Frozen Arm A",
                    muscle: .triceps,
                    prescribedSetCount: 3,
                    progressionKey: "openlift.clustered-hypertrophy.v1.cluster-2.triceps.a",
                    resistanceProfile: .voltra(
                        chainType: .inverseChains,
                        chainPercent: 70,
                        eccentricPercent: 30
                    ),
                    completionStatus: .performed
                )
            ]
        )
        let currentState = ClusterRotationState(
            cycleInstanceId: cycle.id,
            templateId: templateID,
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            clusterID: FixedCycleClusterProgramService.Cluster.cluster2.rawValue,
            positionIndex: 4
        )
        let futureState = ClusterRotationState(
            cycleInstanceId: cycle.id,
            templateId: templateID,
            programVersionID: "openlift.clustered-hypertrophy.v2",
            clusterID: FixedCycleClusterProgramService.Cluster.cluster2.rawValue,
            positionIndex: 99
        )

        let metadata = try XCTUnwrap(SessionExportService.resolvedFixedCycleMetadata(
            session: session,
            activeCycles: [cycle],
            templates: [],
            exercises: [],
            setEntries: [],
            readiness: [],
            overrides: [],
            snapshots: [],
            clusterOccurrences: [occurrence],
            clusterRotationStates: [futureState, currentState]
        ))

        XCTAssertEqual(metadata.schema_version, 4)
        XCTAssertEqual(metadata.template_id, templateID.uuidString)
        XCTAssertEqual(metadata.day_label, "Cluster 2 · D")
        XCTAssertEqual(metadata.ordered_exercises.map(\.exercise_name), ["Frozen Arm A"])
        XCTAssertEqual(metadata.cluster_occurrences?.first?.position_index, 3)
        XCTAssertEqual(metadata.cluster_rotation_states?.map(\.position_index), [4])
        XCTAssertEqual(metadata.program_identifier, FixedCycleClusterProgramService.programIdentifier)
        XCTAssertEqual(metadata.program_version, 1)
    }

    func testExplicitRolloutPreservesLegacyHistoryAndCreatesFreshPointers() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let catalog = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let legacyExercise = try XCTUnwrap(catalog.first)
        let legacyTemplate = CycleTemplate(
            name: "Legacy Program",
            days: [
                CycleDay(
                    label: "Legacy Day",
                    slots: [
                        CycleSlot(
                            position: 0,
                            muscle: legacyExercise.primaryMuscle,
                            exerciseId: legacyExercise.id,
                            defaultSetCount: 3
                        )
                    ],
                    position: 0
                )
            ]
        )
        let legacyCycle = ActiveCycleInstance(templateId: legacyTemplate.id)
        let legacySession = Session(
            cycleInstanceId: legacyCycle.id,
            cycleDayIndex: 0,
            finishedAt: Date(timeIntervalSince1970: 100),
            status: .completed
        )
        let legacyEntry = SetEntry(
            sessionId: legacySession.id,
            exerciseId: legacyExercise.id,
            setIndex: 1,
            weight: 50,
            reps: 10,
            isLocked: true
        )
        context.insert(legacyTemplate)
        context.insert(legacyCycle)
        context.insert(legacySession)
        context.insert(legacyEntry)
        try context.save()

        let result = try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)

        XCTAssertTrue(result.didApply)
        XCTAssertNotNil(try context.fetch(FetchDescriptor<Session>()).first { $0.id == legacySession.id })
        XCTAssertNotNil(try context.fetch(FetchDescriptor<SetEntry>()).first { $0.id == legacyEntry.id })
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<ClusterRotationState>()).map(\.positionIndex),
            [0, 0, 0]
        )
        XCTAssertTrue(try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>()).isEmpty)
    }

    func testExportRecoveryThenRolloutAdoptsPointersWithoutRewinding() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let exercises = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: exercises)
        let cycle = ActiveCycleInstance(templateId: template.id)
        context.insert(template)
        context.insert(cycle)
        try context.save()

        let exercisesByID = Dictionary(uniqueKeysWithValues: exercises.map { ($0.id, $0) })
        let recoveredPositions: [FixedCycleClusterProgramService.Cluster: Int] = [
            .cluster1: 2,
            .cluster2: 4,
            .cluster3: 5
        ]
        var exports: [SessionExportService.ExportPayload] = []
        var timestamp: TimeInterval = 2_000
        for cluster in FixedCycleClusterProgramService.Cluster.allCases {
            for absoluteStep in 0..<recoveredPositions[cluster, default: 0] {
                let effectiveStep = absoluteStep % cluster.rotationLength
                let dayPosition = cluster.templateBasePosition + effectiveStep
                let day = try XCTUnwrap(template.days.first { $0.position == dayPosition })
                let slot = try XCTUnwrap(day.slots.first { $0.position == 0 })
                let exercise = try XCTUnwrap(exercisesByID[slot.exerciseId])
                timestamp += 1
                exports.append(
                    clusteredExport(
                        template: template,
                        cycle: cycle,
                        exercise: exercise,
                        cluster: cluster,
                        absoluteStep: absoluteStep,
                        pointerCount: absoluteStep + 1,
                        date: Date(timeIntervalSince1970: timestamp)
                    )
                )
            }
        }

        _ = try BootstrapDataService.reconcileWorkoutExports(
            exports,
            cycle: cycle,
            modelContext: context
        )
        let recovered = try context.fetch(FetchDescriptor<ClusterRotationState>())
            .sorted { $0.clusterID < $1.clusterID }
        XCTAssertEqual(recovered.map(\.positionIndex), [2, 4, 5])
        XCTAssertFalse(try context.fetch(FetchDescriptor<TrainingPreference>()).contains {
            $0.key == BootstrapDataService.clusteredProgramRolloutMarkerKey
        })

        let result = try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)

        XCTAssertTrue(result.didApply)
        XCTAssertEqual(result.templateId, template.id)
        XCTAssertEqual(result.cycleId, cycle.id)
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<ClusterRotationState>())
                .sorted { $0.clusterID < $1.clusterID }
                .map(\.positionIndex),
            [2, 4, 5]
        )

        let retry = try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)
        XCTAssertFalse(retry.didApply)
        XCTAssertEqual(result.templateId, retry.templateId)
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<ClusterRotationState>())
                .sorted { $0.clusterID < $1.clusterID }
                .map(\.positionIndex),
            [2, 4, 5]
        )
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<TrainingPreference>()).filter {
                $0.key == BootstrapDataService.clusteredProgramRolloutMarkerKey
            }.count,
            1
        )
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<TrainingPreference>()).first {
                $0.key == BootstrapDataService.clusteredProgramRolloutMarkerKey
            }?.modeRawValue,
            "\(template.id.uuidString)|\(cycle.id.uuidString)"
        )
    }

    func testExplicitRolloutRejectsUnknownRecoveredPointerState() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let catalog = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: catalog)
        let cycle = ActiveCycleInstance(templateId: template.id)
        context.insert(template)
        context.insert(cycle)
        let states = FixedCycleClusterProgramService.makeRotationStates(
            cycleInstanceId: cycle.id, templateId: template.id
        )
        XCTAssertEqual(states.count, 3)
        // Complete owned roster: only the version is unknown, so this reaches
        // version validation rather than failing the earlier partial-roster guard.
        states[0].programVersionID = "openlift.clustered-hypertrophy.v999"
        states.forEach(context.insert)
        try context.save()

        XCTAssertThrowsError(
            try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)
        ) { error in
            XCTAssertEqual(
                error as? BootstrapDataService.ClusteredProgramRolloutError,
                .existingRotationStateConflict
            )
        }
    }

    func testExplicitRolloutRejectsPartialRecoveredPointerState() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        context.insert(
            ClusterRotationState(
                cycleInstanceId: UUID(),
                templateId: UUID(),
                programVersionID: FixedCycleClusterProgramService.programVersionID,
                clusterID: FixedCycleClusterProgramService.Cluster.cluster1.rawValue,
                positionIndex: 3,
                isDerived: true
            )
        )
        try context.save()

        XCTAssertThrowsError(
            try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)
        ) { error in
            XCTAssertEqual(
                error as? BootstrapDataService.ClusteredProgramRolloutError,
                .existingRotationStateConflict
            )
        }
    }

    func testClusteredRolloutRequiresBackupConfirmationForUnlockedPrefillWithoutMutation() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let template = CycleTemplate(name: "Legacy", days: [])
        let cycle = ActiveCycleInstance(templateId: template.id)
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        context.insert(template)
        context.insert(cycle)
        context.insert(session)
        for setIndex in 1...13 {
            context.insert(
                SetEntry(
                    sessionId: session.id,
                    exerciseId: UUID(),
                    setIndex: setIndex,
                    weight: Double(10 + setIndex),
                    reps: 8,
                    isLocked: false
                )
            )
        }
        try context.save()

        XCTAssertThrowsError(
            try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)
        ) { error in
            XCTAssertEqual(
                error as? BootstrapDataService.ClusteredProgramRolloutError,
                .draftBackupConfirmationRequired(sessionId: session.id)
            )
        }
        XCTAssertNotNil(try context.fetch(FetchDescriptor<Session>()).first { $0.id == session.id })
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<SetEntry>()).filter { $0.sessionId == session.id }.count,
            13
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CycleTemplate>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Exercise>()), 0)
        XCTAssertTrue(try context.fetch(FetchDescriptor<ClusterRotationState>()).isEmpty)
        XCTAssertFalse(try context.fetch(FetchDescriptor<TrainingPreference>()).contains {
            $0.key == BootstrapDataService.clusteredProgramRolloutMarkerKey
        })
    }

    func testClusteredRolloutRetiresUnlockedPrefillWithBackupConfirmation() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let template = CycleTemplate(name: "Legacy", days: [])
        let cycle = ActiveCycleInstance(templateId: template.id)
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        context.insert(template)
        context.insert(cycle)
        context.insert(session)
        for setIndex in 1...13 {
            context.insert(
                SetEntry(
                    sessionId: session.id,
                    exerciseId: UUID(),
                    setIndex: setIndex,
                    weight: Double(10 + setIndex),
                    reps: 8,
                    isLocked: false
                )
            )
        }
        try context.save()

        let result = try BootstrapDataService.prepareClusteredProgramRollout(
            modelContext: context,
            clusteredDraftBackupConfirmed: true
        )

        XCTAssertTrue(result.didApply)
        XCTAssertNil(try context.fetch(FetchDescriptor<Session>()).first { $0.id == session.id })
        XCTAssertTrue(
            try context.fetch(FetchDescriptor<SetEntry>()).filter { $0.sessionId == session.id }.isEmpty
        )
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<ClusterRotationState>()).count,
            FixedCycleClusterProgramService.Cluster.allCases.count
        )
        XCTAssertTrue(try context.fetch(FetchDescriptor<TrainingPreference>()).contains {
            $0.key == BootstrapDataService.clusteredProgramRolloutMarkerKey
        })
    }

    func testMissingRecoveredPointerOwnerRejectsRolloutBeforeDraftRetirement() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let template = CycleTemplate(name: "Legacy", days: [])
        let cycle = ActiveCycleInstance(templateId: template.id)
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        context.insert(template)
        context.insert(cycle)
        context.insert(session)
        for setIndex in 1...13 {
            context.insert(
                SetEntry(
                    sessionId: session.id,
                    exerciseId: UUID(),
                    setIndex: setIndex,
                    weight: Double(10 + setIndex),
                    reps: 8,
                    isLocked: false
                )
            )
        }
        let recoveredCycleID = UUID()
        let recoveredTemplateID = UUID()
        for cluster in FixedCycleClusterProgramService.Cluster.allCases {
            context.insert(
                ClusterRotationState(
                    cycleInstanceId: recoveredCycleID,
                    templateId: recoveredTemplateID,
                    programVersionID: FixedCycleClusterProgramService.programVersionID,
                    clusterID: cluster.rawValue,
                    positionIndex: 0,
                    isDerived: true
                )
            )
        }
        try context.save()

        XCTAssertThrowsError(
            try BootstrapDataService.prepareClusteredProgramRollout(
                modelContext: context,
                clusteredDraftBackupConfirmed: true
            )
        ) { error in
            XCTAssertEqual(
                error as? BootstrapDataService.ClusteredProgramRolloutError,
                .existingRotationStateConflict
            )
        }
        XCTAssertNotNil(try context.fetch(FetchDescriptor<Session>()).first { $0.id == session.id })
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<SetEntry>()).filter { $0.sessionId == session.id }.count,
            13
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CycleTemplate>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Exercise>()), 0)
        XCTAssertFalse(try context.fetch(FetchDescriptor<TrainingPreference>()).contains {
            $0.key == BootstrapDataService.clusteredProgramRolloutMarkerKey
        })
    }

    func testClusteredRolloutBackupConfirmationNeverRetiresLockedFixedCycleWork() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let template = CycleTemplate(name: "Legacy", days: [])
        let cycle = ActiveCycleInstance(templateId: template.id)
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        let entry = SetEntry(
            sessionId: session.id,
            exerciseId: UUID(),
            setIndex: 1,
            weight: 10,
            reps: 8,
            isLocked: true
        )
        context.insert(template)
        context.insert(cycle)
        context.insert(session)
        context.insert(entry)
        try context.save()

        XCTAssertThrowsError(
            try BootstrapDataService.prepareClusteredProgramRollout(
                modelContext: context,
                clusteredDraftBackupConfirmed: true
            )
        ) { error in
            XCTAssertEqual(
                error as? BootstrapDataService.ClusteredProgramRolloutError,
                .nonEmptyDraft(sessionId: session.id)
            )
        }
        XCTAssertNotNil(try context.fetch(FetchDescriptor<Session>()).first { $0.id == session.id })
        XCTAssertNotNil(try context.fetch(FetchDescriptor<SetEntry>()).first { $0.id == entry.id })
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CycleTemplate>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Exercise>()), 0)
        XCTAssertTrue(try context.fetch(FetchDescriptor<ClusterRotationState>()).isEmpty)
    }

    func testClusteredRolloutBackupConfirmationDoesNotAuthorizeAdaptiveDraftRetirement() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let session = AdaptiveWorkoutSession(generatedPlanId: UUID())
        let entry = AdaptiveSetEntry(
            adaptiveSessionId: session.id,
            occurrenceId: UUID(),
            exerciseId: UUID(),
            setIndex: 1,
            weight: 10,
            reps: 8,
            isLocked: false
        )
        context.insert(session)
        context.insert(entry)
        try context.save()

        XCTAssertThrowsError(
            try BootstrapDataService.prepareClusteredProgramRollout(
                modelContext: context,
                clusteredDraftBackupConfirmed: true
            )
        ) { error in
            XCTAssertEqual(
                error as? BootstrapDataService.ClusteredProgramRolloutError,
                .nonEmptyDraft(sessionId: session.id)
            )
        }
        XCTAssertNotNil(
            try context.fetch(FetchDescriptor<AdaptiveWorkoutSession>()).first {
                $0.id == session.id
            }
        )
        XCTAssertNotNil(
            try context.fetch(FetchDescriptor<AdaptiveSetEntry>()).first { $0.id == entry.id }
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Exercise>()), 0)
        XCTAssertTrue(try context.fetch(FetchDescriptor<ClusterRotationState>()).isEmpty)
    }

    func testClusteredRolloutRejectsDraftWithCompletedAllSkippedCluster() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let template = CycleTemplate(name: "Legacy", days: [])
        let cycle = ActiveCycleInstance(templateId: template.id)
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
        let occurrence = try ClusterOccurrenceRecord(
            sessionId: session.id,
            cycleInstanceId: cycle.id,
            templateId: template.id,
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            clusterID: FixedCycleClusterProgramService.Cluster.cluster1.rawValue,
            positionIndex: 0,
            templateDayPosition: 0,
            dayLabel: "Cluster 1 · A",
            exerciseSnapshots: [
                ClusterExerciseProgressionSnapshot(
                    position: 0,
                    exerciseId: UUID(),
                    exerciseName: "Skipped",
                    muscle: .chest,
                    prescribedSetCount: 3,
                    progressionKey: "openlift.clustered-hypertrophy.v1.cluster-1.chest.a",
                    resistanceProfile: nil,
                    completionStatus: .skipped
                )
            ]
        )
        context.insert(template)
        context.insert(cycle)
        context.insert(session)
        context.insert(occurrence)
        try context.save()

        XCTAssertThrowsError(
            try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)
        ) { error in
            XCTAssertEqual(
                error as? BootstrapDataService.ClusteredProgramRolloutError,
                .nonEmptyDraft(sessionId: session.id)
            )
        }
        XCTAssertNotNil(
            try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>()).first {
                $0.id == occurrence.id
            }
        )
        XCTAssertFalse(try context.fetch(FetchDescriptor<TrainingPreference>()).contains {
            $0.key == BootstrapDataService.clusteredProgramRolloutMarkerKey
        })
    }

    func testClusteredRolloutRejectsConflictingNamedTemplate() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let conflicting = CycleTemplate(
            name: FixedCycleClusterProgramService.templateName,
            days: [CycleDay(label: "Not the locked program", slots: [], position: 0)]
        )
        context.insert(conflicting)
        try context.save()

        XCTAssertThrowsError(
            try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)
        ) { error in
            XCTAssertEqual(
                error as? BootstrapDataService.ClusteredProgramRolloutError,
                .existingTemplateConflict
            )
        }
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<CycleTemplate>())
                .first { $0.id == conflicting.id }?.days.first?.label,
            "Not the locked program"
        )
        XCTAssertTrue(try context.fetch(FetchDescriptor<ClusterRotationState>()).isEmpty)
        XCTAssertFalse(try context.fetch(FetchDescriptor<TrainingPreference>()).contains {
            $0.key == BootstrapDataService.clusteredProgramRolloutMarkerKey
        })
        XCTAssertTrue(try context.fetch(FetchDescriptor<Exercise>()).isEmpty)
    }

    func testVersionedIdentityRejectsSameNameAndStructuralMutation() throws {
        let (_, template, _, _) = try program()
        XCTAssertTrue(FixedCycleClusterProgramService.isProgramTemplate(template))

        let sameName = CycleTemplate(
            name: FixedCycleClusterProgramService.templateName,
            days: template.days
        )
        XCTAssertFalse(FixedCycleClusterProgramService.isProgramTemplate(sameName))

        template.days[0].slots[0].muscle = .biceps
        XCTAssertFalse(FixedCycleClusterProgramService.isProgramTemplate(template))
    }

    func testActivationCleanupReplacesOnlyCycleOwnedRotationStates() throws {
        let (_, template, cycle, states) = try program()
        let foreignStates = FixedCycleClusterProgramService.makeRotationStates(
            cycleInstanceId: UUID(), templateId: template.id
        )
        let cleanup = FixedCycleClusterProgramService.activationCleanupPlan(
            existingCycles: [cycle],
            states: states + foreignStates
        )

        XCTAssertEqual(cleanup.pointerIDs, Set(states.map(\.id)))

        let replacementCycle = ActiveCycleInstance(templateId: template.id)
        let replacements = FixedCycleClusterProgramService.makeRotationStates(
            cycleInstanceId: replacementCycle.id,
            templateId: template.id
        )
        XCTAssertEqual(replacements.count, 3)
        XCTAssertTrue(replacements.allSatisfy {
            $0.cycleInstanceId == replacementCycle.id && $0.positionIndex == 0
        })
    }

    func testV4HydrationNeverRewindsAnExistingCycleOwnedPointer() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let catalog = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: catalog)
        let cycle = ActiveCycleInstance(templateId: template.id)
        let pointers = FixedCycleClusterProgramService.makeRotationStates(
            cycleInstanceId: cycle.id,
            templateId: template.id
        )
        pointers.first { $0.clusterID == "cluster-1" }?.positionIndex = 5
        context.insert(template)
        context.insert(cycle)
        pointers.forEach(context.insert)
        try context.save()

        let exercise = try XCTUnwrap(catalog.first { $0.primaryMuscle == .chest })
        _ = try BootstrapDataService.reconcileWorkoutExports(
            [clusteredExport(
                template: template,
                cycle: cycle,
                exercise: exercise,
                absoluteStep: 0,
                pointerCount: 1,
                date: Date(timeIntervalSince1970: 1_000)
            )],
            cycle: cycle,
            modelContext: context
        )

        XCTAssertEqual(
            try context.fetch(FetchDescriptor<ClusterRotationState>())
                .first { $0.clusterID == "cluster-1" }?.positionIndex,
            5
        )
        XCTAssertEqual(try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>()).count, 1)
    }

    func testWorkoutExportReconciliationRefusesDirtyCallerContextWithoutMutation() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let catalog = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: catalog)
        let cycle = ActiveCycleInstance(templateId: template.id)
        context.insert(template)
        context.insert(cycle)
        try context.save()

        let exercise = try XCTUnwrap(catalog.first { $0.primaryMuscle == .chest })
        let sessionID = UUID()
        cycle.currentDayIndex = 4

        XCTAssertThrowsError(try BootstrapDataService.reconcileWorkoutExports(
            [clusteredExport(
                sessionID: sessionID,
                template: template,
                cycle: cycle,
                exercise: exercise,
                absoluteStep: 0,
                pointerCount: 1,
                date: Date(timeIntervalSince1970: 1_050)
            )],
            cycle: cycle,
            modelContext: context
        )) { error in
            XCTAssertEqual(
                error as? BootstrapDataService.WorkoutImportError,
                .pendingModelChanges
            )
        }

        XCTAssertTrue(context.hasChanges)
        XCTAssertEqual(cycle.currentDayIndex, 4)
        XCTAssertTrue(
            try context.fetch(FetchDescriptor<Session>()).allSatisfy { $0.id != sessionID }
        )

        let verificationContext = ModelContext.forTest(container)
        XCTAssertEqual(
            try verificationContext.fetch(FetchDescriptor<ActiveCycleInstance>())
                .first { $0.id == cycle.id }?.currentDayIndex,
            0
        )
        XCTAssertTrue(
            try verificationContext.fetch(FetchDescriptor<Session>()).allSatisfy {
                $0.id != sessionID
            }
        )
        context.rollback()
    }

    func testV4HydrationRejectsOccurrenceGapsAndConflicts() throws {
        func fixture() throws -> (
            ModelContext, [Exercise], CycleTemplate, ActiveCycleInstance
        ) {
            let container = OpenLiftModelContainerFactory.makeInMemory(
                schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
            )
            let context = ModelContext.forTest(container)
            let catalog = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
            let template = try FixedCycleClusterProgramService.makeTemplate(exercises: catalog)
            let cycle = ActiveCycleInstance(templateId: template.id)
            context.insert(template)
            context.insert(cycle)
            try context.save()
            return (context, catalog, template, cycle)
        }

        do {
            let (context, catalog, template, cycle) = try fixture()
            let exercise = try XCTUnwrap(catalog.first { $0.primaryMuscle == .chest })
            let sessionID = UUID()
            let occurrenceID = UUID()
            cycle.currentDayIndex = 4
            XCTAssertTrue(context.hasChanges)
            try context.save()
            XCTAssertFalse(context.hasChanges)
            XCTAssertThrowsError(try BootstrapDataService.reconcileWorkoutExports(
                [clusteredExport(
                    sessionID: sessionID,
                    occurrenceID: occurrenceID,
                    template: template,
                    cycle: cycle,
                    exercise: exercise,
                    absoluteStep: 1,
                    pointerCount: 2,
                    date: Date(timeIntervalSince1970: 1_100)
                )],
                cycle: cycle,
                modelContext: context
            )) { error in
                guard case .occurrenceGap = error as? BootstrapDataService.ClusteredProgramRecoveryError else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }

            XCTAssertFalse(context.hasChanges)
            XCTAssertEqual(cycle.currentDayIndex, 4)
            XCTAssertTrue(
                try context.fetch(FetchDescriptor<Session>()).allSatisfy { $0.id != sessionID }
            )
            XCTAssertTrue(
                try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>()).allSatisfy {
                    $0.id != occurrenceID
                }
            )
            XCTAssertTrue(try context.fetch(FetchDescriptor<ClusterRotationState>()).isEmpty)

            let verificationContext = ModelContext.forTest(context.container)
            XCTAssertEqual(
                try verificationContext.fetch(FetchDescriptor<ActiveCycleInstance>())
                    .first { $0.id == cycle.id }?.currentDayIndex,
                4
            )
            XCTAssertTrue(
                try verificationContext.fetch(FetchDescriptor<Session>()).allSatisfy {
                    $0.id != sessionID
                }
            )

            let retryResult = try BootstrapDataService.reconcileWorkoutExports(
                [clusteredExport(
                    sessionID: sessionID,
                    occurrenceID: occurrenceID,
                    template: template,
                    cycle: cycle,
                    exercise: exercise,
                    absoluteStep: 0,
                    pointerCount: 1,
                    date: Date(timeIntervalSince1970: 1_101)
                )],
                cycle: cycle,
                modelContext: context
            )
            XCTAssertEqual(retryResult.imported, 1)
            XCTAssertFalse(context.hasChanges)
            XCTAssertEqual(
                try context.fetch(FetchDescriptor<Session>()).filter { $0.id == sessionID }.count,
                1
            )
            XCTAssertEqual(
                try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>())
                    .filter { $0.id == occurrenceID }.count,
                1
            )
            XCTAssertEqual(
                try context.fetch(FetchDescriptor<ClusterRotationState>())
                    .first { $0.clusterID == "cluster-1" }?.positionIndex,
                1
            )
        }

        do {
            let (context, catalog, template, cycle) = try fixture()
            let exercise = try XCTUnwrap(catalog.first { $0.primaryMuscle == .chest })
            let firstSessionID = UUID()
            let secondSessionID = UUID()
            let firstOccurrenceID = UUID()
            let secondOccurrenceID = UUID()
            let exports = [
                clusteredExport(
                    sessionID: firstSessionID,
                    occurrenceID: firstOccurrenceID,
                    template: template,
                    cycle: cycle,
                    exercise: exercise,
                    absoluteStep: 0,
                    pointerCount: 1,
                    date: Date(timeIntervalSince1970: 1_200)
                ),
                clusteredExport(
                    sessionID: secondSessionID,
                    occurrenceID: secondOccurrenceID,
                    template: template,
                    cycle: cycle,
                    exercise: exercise,
                    absoluteStep: 0,
                    pointerCount: 1,
                    date: Date(timeIntervalSince1970: 1_201)
                )
            ]
            XCTAssertThrowsError(try BootstrapDataService.reconcileWorkoutExports(
                exports,
                cycle: cycle,
                modelContext: context
            )) { error in
                guard case .occurrenceConflict = error as? BootstrapDataService.ClusteredProgramRecoveryError else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertFalse(context.hasChanges)
            XCTAssertTrue(
                try context.fetch(FetchDescriptor<Session>()).allSatisfy {
                    $0.id != firstSessionID && $0.id != secondSessionID
                }
            )
            XCTAssertTrue(
                try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>()).allSatisfy {
                    $0.id != firstOccurrenceID && $0.id != secondOccurrenceID
                }
            )
            XCTAssertTrue(try context.fetch(FetchDescriptor<ClusterRotationState>()).isEmpty)
        }
    }

    func testExplicitBootstrapChangesSurviveRecoveryFailureWithoutImportRows() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let catalog = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let oldTemplate = CycleTemplate(name: "Legacy Bootstrap Template", days: [])
        let replacementTemplate = try FixedCycleClusterProgramService.makeTemplate(
            exercises: catalog
        )
        let cycle = ActiveCycleInstance(templateId: oldTemplate.id)
        let draft = Session(
            cycleInstanceId: cycle.id,
            cycleDayIndex: 0,
            createdAt: Date(timeIntervalSince1970: 900),
            status: .draft
        )
        let oldPointer = ClusterRotationState(
            cycleInstanceId: cycle.id,
            templateId: oldTemplate.id,
            programVersionID: FixedCycleClusterProgramService.programVersionID,
            clusterID: FixedCycleClusterProgramService.Cluster.cluster1.rawValue,
            positionIndex: 5,
            isDerived: false
        )
        context.insert(oldTemplate)
        context.insert(replacementTemplate)
        context.insert(cycle)
        context.insert(draft)
        context.insert(oldPointer)
        try context.save()

        context.delete(draft)
        context.delete(oldPointer)
        cycle.templateId = replacementTemplate.id
        let replacementPointers = FixedCycleClusterProgramService.makeRotationStates(
            cycleInstanceId: cycle.id,
            templateId: replacementTemplate.id
        )
        replacementPointers.forEach(context.insert)
        XCTAssertTrue(context.hasChanges)
        try context.save()
        XCTAssertFalse(context.hasChanges)

        let exercise = try XCTUnwrap(catalog.first { $0.primaryMuscle == .chest })
        let importedSessionID = UUID()
        let importedOccurrenceID = UUID()
        XCTAssertThrowsError(try BootstrapDataService.reconcileWorkoutExports(
            [clusteredExport(
                sessionID: importedSessionID,
                occurrenceID: importedOccurrenceID,
                template: replacementTemplate,
                cycle: cycle,
                exercise: exercise,
                absoluteStep: 1,
                pointerCount: 2,
                date: Date(timeIntervalSince1970: 1_250)
            )],
            cycle: cycle,
            modelContext: context
        )) { error in
            guard case .occurrenceGap = error as? BootstrapDataService.ClusteredProgramRecoveryError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        XCTAssertFalse(context.hasChanges)
        let verificationContext = ModelContext.forTest(container)
        XCTAssertEqual(
            try verificationContext.fetch(FetchDescriptor<ActiveCycleInstance>())
                .first { $0.id == cycle.id }?.templateId,
            replacementTemplate.id
        )
        XCTAssertTrue(
            try verificationContext.fetch(FetchDescriptor<Session>()).allSatisfy {
                $0.id != draft.id && $0.id != importedSessionID
            }
        )
        XCTAssertTrue(
            try verificationContext.fetch(FetchDescriptor<ClusterRotationState>())
                .allSatisfy { $0.id != oldPointer.id }
        )
        XCTAssertEqual(
            try verificationContext.fetch(FetchDescriptor<ClusterRotationState>())
                .filter { $0.cycleInstanceId == cycle.id }.count,
            3
        )
        XCTAssertTrue(
            try verificationContext.fetch(FetchDescriptor<ClusterOccurrenceRecord>())
                .allSatisfy { $0.id != importedOccurrenceID }
        )
    }

    func testWorkoutExportReconciliationRollsBackAfterFinalSaveFailure() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("openlift-atomic-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)
        let storeURL = root.appendingPathComponent("default.store")
        let configurationName = "AtomicRecoverySaveFailure"
        let cycleID: UUID
        let exerciseID: UUID
        let exerciseName: String

        do {
            let writableConfiguration = ModelConfiguration(
                configurationName,
                schema: schema,
                url: storeURL,
                cloudKitDatabase: .none
            )
            let writableContainer = try ModelContainer(
                for: schema,
                configurations: [writableConfiguration]
            )
            let writableContext = ModelContext.forTest(writableContainer)
            let catalog = try BootstrapDataService.ensureExerciseCatalog(
                modelContext: writableContext
            )
            let exercise = try XCTUnwrap(catalog.first { $0.primaryMuscle == .chest })
            let cycle = ActiveCycleInstance(templateId: UUID(), currentDayIndex: 0)
            writableContext.insert(cycle)
            try writableContext.save()
            cycleID = cycle.id
            exerciseID = exercise.id
            exerciseName = exercise.name
        }

        let readOnlyConfiguration = ModelConfiguration(
            configurationName,
            schema: schema,
            url: storeURL,
            allowsSave: false,
            cloudKitDatabase: .none
        )
        let readOnlyContainer = try ModelContainer(
            for: schema,
            configurations: [readOnlyConfiguration]
        )

        let context = ModelContext.forTest(readOnlyContainer)
        let cycle = try XCTUnwrap(
            try context.fetch(FetchDescriptor<ActiveCycleInstance>()).first { $0.id == cycleID }
        )
        let sessionID = UUID()
        let payload = SessionExportService.ExportPayload(
            session_id: sessionID.uuidString,
            cycle_name: "Atomic Recovery Fixture",
            cycle_day_index: 0,
            date: "2026-08-30T12:00:00Z",
            exercises: [
                .init(
                    exercise_id: exerciseID.uuidString,
                    exercise_name: exerciseName,
                    muscle: MuscleGroup.chest.rawValue,
                    sets: [.init(set_index: 1, weight: 50, reps: 10)]
                )
            ],
            workout_kind: "ad_hoc"
        )

        XCTAssertThrowsError(try BootstrapDataService.reconcileWorkoutExports(
            [payload],
            cycle: cycle,
            modelContext: context
        ))
        XCTAssertFalse(context.hasChanges)

        let verificationContext = ModelContext.forTest(readOnlyContainer)
        XCTAssertTrue(
            try verificationContext.fetch(FetchDescriptor<Session>()).allSatisfy {
                $0.id != sessionID
            }
        )
        XCTAssertTrue(
            try verificationContext.fetch(FetchDescriptor<SetEntry>()).allSatisfy {
                $0.sessionId != sessionID
            }
        )
    }

    func testLegacyV3ExportCannotInventClusterIdentityOrPointers() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext.forTest(container)
        let catalog = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let template = try FixedCycleClusterProgramService.makeTemplate(exercises: catalog)
        let cycle = ActiveCycleInstance(templateId: template.id)
        context.insert(template)
        context.insert(cycle)
        try context.save()
        let exercise = try XCTUnwrap(catalog.first { $0.primaryMuscle == .chest })
        let v4 = clusteredExport(
            template: template,
            cycle: cycle,
            exercise: exercise,
            absoluteStep: 0,
            pointerCount: 1,
            date: Date(timeIntervalSince1970: 1_300)
        )
        let source = try XCTUnwrap(v4.fixed_cycle)
        let legacyMetadata = SessionExportService.FixedCycleMetadata(
            schema_version: 3,
            template_id: source.template_id,
            cycle_instance_id: source.cycle_instance_id,
            day_label: source.day_label,
            ordered_exercises: source.ordered_exercises,
            readiness: [],
            skips: [],
            program_identifier: source.program_identifier,
            program_version: source.program_version,
            cluster_key: source.cluster_key,
            absolute_cluster_step: source.absolute_cluster_step,
            cluster_occurrences: source.cluster_occurrences,
            cluster_rotation_states: source.cluster_rotation_states
        )
        let legacy = SessionExportService.ExportPayload(
            session_id: v4.session_id,
            cycle_name: v4.cycle_name,
            cycle_day_index: v4.cycle_day_index,
            date: v4.date,
            exercises: [],
            workout_kind: v4.workout_kind,
            fixed_cycle: legacyMetadata
        )

        _ = try BootstrapDataService.reconcileWorkoutExports(
            [legacy],
            cycle: cycle,
            modelContext: context
        )

        XCTAssertTrue(try context.fetch(FetchDescriptor<ClusterRotationState>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>()).isEmpty)
    }
}

extension ClusteredProgramTests {
    private func revisionFixture() throws -> (ModelContainer, ModelContext, [Exercise], CycleTemplate, ActiveCycleInstance) {
        let container = OpenLiftModelContainerFactory.makeInMemory(schema: Schema(versionedSchema: OpenLiftSchemaV16.self))
        let context = ModelContext.forTest(container)
        _ = try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)
        let exercises = try context.fetch(FetchDescriptor<Exercise>())
        let template = try XCTUnwrap(try context.fetch(FetchDescriptor<CycleTemplate>()).first)
        let cycle = try XCTUnwrap(try context.fetch(FetchDescriptor<ActiveCycleInstance>()).first)
        let states = try context.fetch(FetchDescriptor<ClusterRotationState>())
        // Twelve complete structural steps exercise every old movement twice.
        for step in 0..<12 {
            let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: step, cycleNameSnapshot: template.name, dayLabelSnapshot: "Clustered Workout", finishedAt: Date(timeIntervalSince1970: Double(1000 + step)), status: .completed)
            context.insert(session)
            for selection in try FixedCycleClusterProgramService.selections(template: template, cycleInstanceId: cycle.id, states: states) {
                let entries = selection.day.slots.flatMap { slot in
                    (1...2).map { SetEntry(sessionId: session.id, exerciseId: slot.exerciseId, setIndex: $0, weight: Double(10 + selection.day.position * 10 + slot.position), reps: 10 - $0, isLocked: true) }
                }
                entries.forEach(context.insert)
                let occurrence = try FixedCycleClusterProgramService.makeOccurrence(session: session, selection: selection, exercises: exercises, entries: entries, resistanceProfiles: [], completedAt: session.finishedAt!)
                context.insert(occurrence)
                try FixedCycleClusterProgramService.advanceCompletedCluster(selection: selection, occurrence: occurrence, states: states)
            }
        }
        // Durable substitution in the retired sumo slot must remain archived,
        // not override the newly requested Prime squat.
        context.insert(ClusterExercisePreference(programVersionID: FixedCycleClusterProgramService.programVersionID, templateDayPosition: 5, slotPosition: 0, exerciseId: exercises.first { $0.name == "Bulgarian Split Squat" }!.id))
        try context.save()
        return (container, context, exercises, template, cycle)
    }

    func testSeptemberRevisionPreservesHistoryPointersAndSemanticProgression() throws {
        let (container, context, exercises, old, cycle) = try revisionFixture()
        _ = container
        let history = try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>())
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let frozen = try encoder.encode(history.sorted { $0.id.uuidString < $1.id.uuidString }.map(\.exerciseSnapshots))
        let oldNames = old.days.sorted { $0.position < $1.position }.flatMap { $0.slots.sorted { $0.position < $1.position }.map(\.exerciseId) }
        let rows = try context.fetch(FetchDescriptor<SetEntry>())
        let result = try BootstrapDataService.prepareSeptember2026ClusterRevision(modelContext: context, backupConfirmed: true)
        XCTAssertTrue(result.didApply)
        XCTAssertEqual(result.cycleId, cycle.id)
        let revised = try XCTUnwrap(try context.fetch(FetchDescriptor<CycleTemplate>()).first { $0.id == result.templateId })
        XCTAssertEqual(oldNames, old.days.sorted { $0.position < $1.position }.flatMap { $0.slots.sorted { $0.position < $1.position }.map(\.exerciseId) })
        XCTAssertEqual(frozen, try encoder.encode(history.sorted { $0.id.uuidString < $1.id.uuidString }.map(\.exerciseSnapshots)))
        XCTAssertEqual(try context.fetch(FetchDescriptor<SetEntry>()).count, rows.count)
        let states = try context.fetch(FetchDescriptor<ClusterRotationState>())
        XCTAssertEqual(states.count, 6)
        XCTAssertTrue(states.allSatisfy { $0.positionIndex == 12 })
        let byID = Dictionary(uniqueKeysWithValues: exercises.map { ($0.id, $0.name) })
        let expected = [
            ["Flat DB Press", "Lat Pulldown"], ["Incline DB Press", "CS Row"], ["Incline Press-Flye", "DB Lat Pullover"],
            ["Leg Curl", "Overhead Cable Extension", "Incline Curl"], ["Belt Squat", "Cable Pushdown", "DB Preacher Curl"], ["Stiff-Leg Deadlift", "DB Skullcrusher", "Bayesian Curl"],
            ["Safety Bar Squat", "Overhead Cable Extension", "Incline Curl"], ["Back Extension", "Cable Pushdown", "DB Preacher Curl"], ["Bulgarian Split Squat", "DB Skullcrusher", "Bayesian Curl"]
        ]
        for day in revised.days where day.position < 9 {
            XCTAssertEqual(day.slots.sorted { $0.position < $1.position }.map { byID[$0.exerciseId]! }, expected[day.position])
        }
        for cluster in FixedCycleClusterProgramService.Cluster.allCases {
            let state = states.first { $0.programVersionID == FixedCycleClusterProgramService.revisionVersionID && $0.clusterID == cluster.rawValue }!
            for step in 0..<cluster.rotationLength {
                state.positionIndex = 12 + step
                let selection = try FixedCycleClusterProgramService.selection(cluster: cluster, template: revised, cycleInstanceId: cycle.id, states: states)
                for slot in selection.day.slots {
                    let key = FixedCycleClusterProgramService.progressionKey(selection: selection, slotPosition: slot.position)
                    let effort = ExerciseEffortLookupService.fixedCycleEffort(exerciseId: slot.exerciseId, cycleInstanceId: cycle.id, cycleDayIndex: selection.day.position, adaptiveSessions: [], adaptiveSetEntries: [], rotationSessions: try context.fetch(FetchDescriptor<Session>()), rotationSetEntries: rows, progressionKey: key, progressionOccurrences: history)
                    let name = byID[slot.exerciseId]!
                    if name == "DB Lat Pullover" || name == "Safety Bar Squat" {
                        XCTAssertNil(effort)
                        XCTAssertEqual(slot.defaultSetCount, 2)
                    } else {
                        XCTAssertEqual(effort?.rows.count, 2, name)
                        let matching = history.filter { $0.exerciseSnapshots.contains { $0.exerciseId == slot.exerciseId && $0.progressionKey == key } }.max { $0.completedAt < $1.completedAt }
                        XCTAssertNotNil(matching, name)
                        let expectedWeight = rows.first { $0.sessionId == matching?.sessionId && $0.exerciseId == slot.exerciseId }?.weight
                        XCTAssertEqual(effort?.rows.first?.weight, expectedWeight, name)
                    }
                }
            }
            state.positionIndex = 12
        }
        try context.save()
        let preferences = try context.fetch(FetchDescriptor<ClusterExercisePreference>())
        XCTAssertEqual(preferences.count, 1)
        XCTAssertEqual(preferences.first?.programVersionID, FixedCycleClusterProgramService.programVersionID)
        XCTAssertFalse(try BootstrapDataService.prepareSeptember2026ClusterRevision(modelContext: context, backupConfirmed: true).didApply)
        XCTAssertFalse(try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context).didApply)
        XCTAssertEqual(try context.fetch(FetchDescriptor<ClusterRotationState>()).count, 6)
    }

    func testSeptemberRevisionRequiresBackupAndRejectsDraftWithoutMutation() throws {
        let (container, context, _, old, cycle) = try revisionFixture()
        _ = container
        XCTAssertThrowsError(try BootstrapDataService.prepareSeptember2026ClusterRevision(modelContext: context))
        XCTAssertEqual(cycle.templateId, old.id)
        let draft = Session(cycleInstanceId: cycle.id, cycleDayIndex: 12, status: .draft)
        context.insert(draft)
        try context.save()
        XCTAssertThrowsError(try BootstrapDataService.prepareSeptember2026ClusterRevision(modelContext: context, backupConfirmed: true))
        XCTAssertEqual(cycle.templateId, old.id)
        XCTAssertEqual(try context.fetch(FetchDescriptor<ClusterRotationState>()).count, 3)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Session>()).filter { $0.status == .draft }.map(\.id), [draft.id])
    }
}

extension ClusteredProgramTests {
    func testSeptemberRevisionMixedVersionExportHydrationKeepsNamespacesAndHistory() throws {
        let (sourceContainer, context, exercises, old, cycle) = try revisionFixture()
        _ = sourceContainer
        let oldOccurrences = try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>())
        let originalSnapshots = Dictionary(uniqueKeysWithValues: oldOccurrences.map {
            ($0.key, $0.exerciseSnapshots)
        })
        let revision = try BootstrapDataService.prepareSeptember2026ClusterRevision(modelContext: context, backupConfirmed: true)
        let revised = try XCTUnwrap(try context.fetch(FetchDescriptor<CycleTemplate>()).first { $0.id == revision.templateId })
        let states = try context.fetch(FetchDescriptor<ClusterRotationState>())
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 12, cycleNameSnapshot: revised.name, dayLabelSnapshot: "Clustered Workout", finishedAt: Date(timeIntervalSince1970: 1100), status: .completed)
        context.insert(session)
        for selection in try FixedCycleClusterProgramService.selections(template: revised, cycleInstanceId: cycle.id, states: states) {
            let entries = selection.day.slots.flatMap { slot in (1...2).map { SetEntry(sessionId: session.id, exerciseId: slot.exerciseId, setIndex: $0, weight: 77, reps: 8, isLocked: true) } }
            entries.forEach(context.insert)
            let occurrence = try FixedCycleClusterProgramService.makeOccurrence(session: session, selection: selection, exercises: exercises, entries: entries, resistanceProfiles: [], completedAt: session.finishedAt!)
            context.insert(occurrence)
            try FixedCycleClusterProgramService.advanceCompletedCluster(selection: selection, occurrence: occurrence, states: states)
        }
        let cable = exercises.first { $0.name == "Cable Lat Pullover" }!
        context.insert(ClusterExercisePreference(programVersionID: FixedCycleClusterProgramService.revisionVersionID, templateDayPosition: 2, slotPosition: 1, exerciseId: cable.id, updatedAt: Date(timeIntervalSince1970: 1090)))
        try context.save()
        let history = try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>())
        let rows = try context.fetch(FetchDescriptor<SetEntry>())
        let prefs = try context.fetch(FetchDescriptor<ClusterExercisePreference>())
        let exports = try context.fetch(FetchDescriptor<Session>()).map { completed in
            let template = completed.id == session.id ? revised : old
            let metadata = SessionExportService.fixedCycleMetadata(session: completed, template: template, day: template.days[0], exercises: exercises, setEntries: rows, readiness: [], overrides: [], clusterOccurrences: history, clusterRotationStates: states, clusterExercisePreferences: prefs)
            let payloadExercises = exercises.compactMap { exercise -> SessionExportService.ExportExercise? in
                let entries = rows.filter { $0.sessionId == completed.id && $0.exerciseId == exercise.id }
                guard !entries.isEmpty else { return nil }
                return SessionExportService.ExportExercise(exercise_id: exercise.id.uuidString, exercise_name: exercise.name, muscle: exercise.primaryMuscle.rawValue, sets: entries.sorted { $0.setIndex < $1.setIndex }.map { SessionExportService.ExportSet(set_index: $0.setIndex, weight: $0.weight, reps: $0.reps) })
            }
            return SessionExportService.ExportPayload(session_id: completed.id.uuidString, cycle_name: template.name, cycle_day_index: completed.cycleDayIndex, date: ISO8601DateFormatter().string(from: completed.finishedAt!), exercises: payloadExercises, workout_kind: "rotation", fixed_cycle: metadata)
        }
        XCTAssertEqual(exports.first { $0.session_id == session.id.uuidString }?.fixed_cycle?.program_version, 2)
        XCTAssertEqual(exports.first { $0.session_id != session.id.uuidString }?.fixed_cycle?.program_version, 1)
        let destination = OpenLiftModelContainerFactory.makeInMemory(schema: Schema(versionedSchema: OpenLiftSchemaV16.self))
        let recovered = ModelContext.forTest(destination)
        _ = try BootstrapDataService.prepareClusteredProgramRollout(modelContext: recovered)
        let destinationCycle = try XCTUnwrap(try recovered.fetch(FetchDescriptor<ActiveCycleInstance>()).first)
        _ = try BootstrapDataService.reconcileWorkoutExports(exports, cycle: destinationCycle, modelContext: recovered)
        let recoveredTemplate = try XCTUnwrap(try recovered.fetch(FetchDescriptor<CycleTemplate>()).first { $0.id == destinationCycle.templateId })
        XCTAssertEqual(FixedCycleClusterProgramService.versionID(for: recoveredTemplate), FixedCycleClusterProgramService.revisionVersionID)
        let recoveredStates = try recovered.fetch(FetchDescriptor<ClusterRotationState>())
        let selections = try FixedCycleClusterProgramService.selections(template: recoveredTemplate, cycleInstanceId: destinationCycle.id, states: recoveredStates)
        XCTAssertEqual(selections.map(\.absoluteStep), [13, 13, 13])
        XCTAssertEqual(try recovered.fetch(FetchDescriptor<SetEntry>()).count, rows.count)
        let recoveredPrefs = try recovered.fetch(FetchDescriptor<ClusterExercisePreference>())
        XCTAssertEqual(Set(recoveredPrefs.map(\.programVersionID)), Set([FixedCycleClusterProgramService.programVersionID, FixedCycleClusterProgramService.revisionVersionID]))
        let hydratedOld = try recovered.fetch(FetchDescriptor<ClusterOccurrenceRecord>()).filter { $0.programVersionID == FixedCycleClusterProgramService.programVersionID }
        // Catalog UUIDs may be resolved by name during recovery, but all frozen
        // original names/keys/dose remain unchanged, including old pairings.
        XCTAssertEqual(hydratedOld.count, oldOccurrences.count)
        XCTAssertEqual(Set(hydratedOld.flatMap(\.exerciseSnapshots).map(\.progressionKey)), Set(oldOccurrences.flatMap(\.exerciseSnapshots).map(\.progressionKey)))
        let recoveredCatalog = try recovered.fetch(FetchDescriptor<Exercise>())
        let recoveredNames = Dictionary(uniqueKeysWithValues: recoveredCatalog.map { ($0.id, $0.name) })
        let sourceNames = Dictionary(uniqueKeysWithValues: exercises.map { ($0.id, $0.name) })
        for original in oldOccurrences {
            let hydrated = try XCTUnwrap(hydratedOld.first {
                $0.sessionId == original.sessionId && $0.clusterID == original.clusterID
            })
            XCTAssertEqual(hydrated.cycleInstanceId, destinationCycle.id)
            XCTAssertEqual(hydrated.programVersionID, original.programVersionID)
            XCTAssertEqual(hydrated.absoluteStep, original.absoluteStep)
            XCTAssertEqual(hydrated.templateDayPosition, original.templateDayPosition)
            XCTAssertEqual(hydrated.dayLabel, original.dayLabel)
            XCTAssertEqual(hydrated.completedAt, original.completedAt)
            let actual = hydrated.exerciseSnapshots.sorted { $0.position < $1.position }
            let expected = try XCTUnwrap(originalSnapshots[original.key]).sorted { $0.position < $1.position }
            XCTAssertEqual(actual.count, expected.count)
            for (restored, source) in zip(actual, expected) {
                // Recovery may map catalog UUIDs, never the occurrence identity,
                // frozen descriptors, progression namespace, status, or dose.
                XCTAssertEqual(recoveredNames[restored.exerciseId], sourceNames[source.exerciseId])
                XCTAssertEqual(restored.position, source.position)
                XCTAssertEqual(restored.exerciseName, source.exerciseName)
                XCTAssertEqual(restored.muscle, source.muscle)
                XCTAssertEqual(restored.prescribedSetCount, source.prescribedSetCount)
                XCTAssertEqual(restored.progressionKey, source.progressionKey)
                XCTAssertEqual(restored.resistanceProfile, source.resistanceProfile)
                XCTAssertEqual(restored.completionStatus, source.completionStatus)
            }
        }
        func normalizedRows(_ entries: [SetEntry], names: [UUID: String]) throws -> [String] {
            try entries.map { row in
                let name = try XCTUnwrap(names[row.exerciseId])
                return "\(row.sessionId)|\(name)|\(row.setIndex)|\(row.weight)|\(row.reps)|\(row.isLocked)"
            }.sorted()
        }
        XCTAssertEqual(
            try normalizedRows(recovered.fetch(FetchDescriptor<SetEntry>()), names: recoveredNames),
            try normalizedRows(rows, names: sourceNames)
        )
        // Replaying v1 alone must not erase v2 preference state.
        _ = try BootstrapDataService.reconcileWorkoutExports(exports.filter { $0.fixed_cycle?.program_version == 1 }, cycle: destinationCycle, modelContext: recovered)
        XCTAssertEqual(try recovered.fetch(FetchDescriptor<ClusterExercisePreference>()).count, 2)
    }
}

extension ClusteredProgramTests {
    func testSeptemberSafetyBarRenamePreservesTodaysLoadAndSeparatesLegCurlHistory() throws {
        let (container, context, exercises, old, cycle) = try revisionFixture()
        _ = container
        let squat = exercises.first { $0.name == "Safety Bar Squat" }!
        squat.name = "Safety Squat Bar Squat"
        let oldOccurrence = try XCTUnwrap(try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>()).first { $0.clusterID == "cluster-2" && $0.absoluteStep == 11 })
        context.delete(oldOccurrence)
        let target = Session(id: BootstrapDataService.september5SafetyBarSessionID, cycleInstanceId: cycle.id, cycleDayIndex: 11, cycleNameSnapshot: old.name, dayLabelSnapshot: "Clustered Workout", finishedAt: Date(timeIntervalSince1970: 1200), status: .completed)
        context.insert(target)
        let rows = [6, 5].enumerated().map { SetEntry(sessionId: target.id, exerciseId: squat.id, setIndex: $0.offset + 1, weight: 225, reps: $0.element, isLocked: true) }
        rows.forEach(context.insert)
        let snapshot = ClusterExerciseProgressionSnapshot(position: 0, exerciseId: squat.id, exerciseName: squat.name, muscle: .hamstrings, prescribedSetCount: 3, progressionKey: FixedCycleClusterProgramService.progressionKey(cluster: .cluster2, effectiveStep: 5, slotPosition: 0), resistanceProfile: nil, completionStatus: .performed)
        let occurrence = try ClusterOccurrenceRecord(sessionId: target.id, cycleInstanceId: cycle.id, templateId: old.id, programVersionID: FixedCycleClusterProgramService.programVersionID, clusterID: "cluster-2", absoluteStep: 11, templateDayPosition: 8, dayLabel: "Cluster 2 · F", completedAt: target.finishedAt!, exerciseSnapshots: [snapshot])
        context.insert(occurrence)
        let ordered = FixedCycleExerciseSnapshot(sessionId: target.id, position: 2, exerciseId: squat.id, exerciseName: squat.name, muscle: .hamstrings, statusRawValue: "performed")
        context.insert(ordered)
        try context.save()
        let revision = try BootstrapDataService.prepareSeptember2026ClusterRevision(modelContext: context, backupConfirmed: true)
        XCTAssertEqual(squat.name, "Safety Bar Squat")
        XCTAssertEqual(occurrence.exerciseSnapshots.first?.exerciseName, "Safety Bar Squat")
        XCTAssertEqual(ordered.exerciseName, "Safety Bar Squat")
        XCTAssertEqual(occurrence.exerciseSnapshots.first?.progressionKey, snapshot.progressionKey)
        XCTAssertEqual(occurrence.exerciseSnapshots.first?.muscle, snapshot.muscle)
        XCTAssertEqual(occurrence.exerciseSnapshots.first?.prescribedSetCount, snapshot.prescribedSetCount)
        XCTAssertEqual(rows.map(\.weight), [225, 225])
        XCTAssertEqual(rows.map(\.reps), [6, 5])
        let revised = try XCTUnwrap(try context.fetch(FetchDescriptor<CycleTemplate>()).first { $0.id == revision.templateId })
        let states = try context.fetch(FetchDescriptor<ClusterRotationState>())
        let state = states.first { $0.clusterID == "cluster-2" && $0.programVersionID == FixedCycleClusterProgramService.revisionVersionID }!
        func effort(step: Int) throws -> ExerciseEffortLookupResult? {
            state.positionIndex = step
            let selection = try FixedCycleClusterProgramService.selection(cluster: .cluster2, template: revised, cycleInstanceId: cycle.id, states: states)
            let slot = selection.day.slots.first { $0.position == 0 }!
            return ExerciseEffortLookupService.fixedCycleEffort(exerciseId: slot.exerciseId, cycleInstanceId: cycle.id, cycleDayIndex: selection.day.position, adaptiveSessions: [], adaptiveSetEntries: [], rotationSessions: try context.fetch(FetchDescriptor<Session>()), rotationSetEntries: try context.fetch(FetchDescriptor<SetEntry>()), progressionKey: FixedCycleClusterProgramService.progressionKey(selection: selection, slotPosition: 0), progressionOccurrences: try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>()))
        }
        XCTAssertEqual(try effort(step: 15)?.rows.map(\.weight), [225, 225])
        XCTAssertEqual(try effort(step: 15)?.rows.map(\.reps), [6, 5])
        XCTAssertEqual(try effort(step: 12)?.rows.map(\.weight), [90, 90])
        try context.save()
        _ = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Exercise>()).filter { $0.name == "Safety Bar Squat" }.map(\.id), [squat.id])
        XCTAssertFalse(try context.fetch(FetchDescriptor<Exercise>()).contains { $0.name == "Safety Squat Bar Squat" })
    }
}

extension ClusteredProgramTests {
    func testOldSafetyBarOverlayAliasHydratesIntoOneCatalogIdentity() throws {
        let container = OpenLiftModelContainerFactory.makeInMemory(schema: Schema(versionedSchema: OpenLiftSchemaV16.self))
        let context = ModelContext.forTest(container)
        _ = try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)
        let template = try XCTUnwrap(try context.fetch(FetchDescriptor<CycleTemplate>()).first)
        let cycle = try XCTUnwrap(try context.fetch(FetchDescriptor<ActiveCycleInstance>()).first)
        let catalog = try context.fetch(FetchDescriptor<Exercise>())
        let safety = try XCTUnwrap(catalog.first { $0.name == "Safety Bar Squat" })
        let source = clusteredExport(template: template, cycle: cycle, exercise: catalog.first { $0.name == "Incline DB Press" }!, absoluteStep: 0, pointerCount: 1, date: Date(timeIntervalSince1970: 1000))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(source)) as? [String: Any])
        var metadata = try XCTUnwrap(object["fixed_cycle"] as? [String: Any])
        metadata["cluster_exercise_overrides"] = [[
            "override_id": UUID().uuidString, "session_id": source.session_id,
            "program_version_id": FixedCycleClusterProgramService.programVersionID,
            "template_day_position": 8, "slot_position": 0,
            "exercise_id": UUID().uuidString, "exercise_name": "Safety Squat Bar Squat",
            "muscle": "quads", "exercise_type": "compound", "equipment": "barbell",
            "created_at": "1970-01-01T00:16:40Z"
        ]]
        object["fixed_cycle"] = metadata
        let export = try JSONDecoder().decode(SessionExportService.ExportPayload.self, from: JSONSerialization.data(withJSONObject: object))
        _ = try BootstrapDataService.reconcileWorkoutExports([export], cycle: cycle, modelContext: context)
        let aliases = try context.fetch(FetchDescriptor<Exercise>()).filter { ["Safety Bar Squat", "Safety Squat Bar Squat"].contains($0.name) }
        XCTAssertEqual(aliases.map(\.id), [safety.id])
        XCTAssertEqual(try context.fetch(FetchDescriptor<ClusterExerciseOccurrenceOverride>()).first?.exerciseId, safety.id)
    }
}
