import SwiftData
import XCTest
@testable import OpenLift

/// Dec 10 2026: Mark entered the CS cable row twice, and "Leg Curl" and
/// "Lying Leg Curl" are the same prone curl. Each pair becomes one exercise
/// with combined history once the explicit merge has run.
@MainActor
final class DuplicateExerciseMergeTests: XCTestCase {
    private let cable = ExerciseConsolidation.csCableRow
    private let curl = ExerciseConsolidation.lyingLegCurl
    private var cableLegacyID: UUID { cable.legacyIDs.first! }
    private var curlLegacyID: UUID { curl.legacyIDs.first! }

    /// The four phone rows (Dec 9 2026 backup), all active before the merge.
    private func phoneRows() -> [Exercise] {
        [Exercise(id: cable.canonicalID, name: "Chest-Supported Cable Row", primaryMuscle: .back, type: .compound, equipment: .cable),
         Exercise(id: cableLegacyID, name: "Chest Supported Cable Row", primaryMuscle: .back, type: .compound, equipment: .cable),
         Exercise(id: curl.canonicalID, name: "Leg Curl", primaryMuscle: .hamstrings, type: .isolation, equipment: .machine),
         Exercise(id: curlLegacyID, name: "Lying Leg Curl", primaryMuscle: .hamstrings, type: .isolation, equipment: .machine)]
    }

    private func merged(_ rows: [Exercise]) -> [Exercise] {
        for row in rows where ExerciseConsolidation.duplicateMerge2026_12_10.contains(where: { $0.legacyIDs.contains(row.id) }) {
            row.isActive = false
        }
        return rows
    }

    private func session(_ time: Double, label: String = "Day A") -> Session {
        Session(cycleInstanceId: UUID(), cycleDayIndex: 0, cycleNameSnapshot: "Program", dayLabelSnapshot: label,
            createdAt: Date(timeIntervalSince1970: time), finishedAt: Date(timeIntervalSince1970: time), status: .completed)
    }

    func testGroupsMatchThePhoneBackupAndStayInertUntilTheMergeRuns() {
        XCTAssertEqual(cable.legacyIDs, [UUID(uuidString: "87A21249-FE4B-4C3E-8F5B-E02944C57263")!])
        XCTAssertEqual(curl.legacyIDs, [UUID(uuidString: "82968C47-48C4-45FD-99B0-9E4582695298")!])
        XCTAssertEqual(Set(ExerciseConsolidation.all.map(\.marker)).count, 3)
        XCTAssertTrue(Set(ExerciseConsolidation.all.flatMap(\.ids)).count == 7, "Groups never share an exercise")

        let before = phoneRows()
        XCTAssertTrue(ExerciseConsolidation.applied(in: before).isEmpty)
        XCTAssertNil(ExerciseConsolidation.resolve(id: curlLegacyID, name: nil, exercises: before))
        XCTAssertNil(ExerciseConsolidation.resolve(id: nil, name: "Lying Leg Curl", exercises: before))
        XCTAssertEqual(ExerciseConsolidation.historicalIDs(for: curl.canonicalID, exercises: before), [curl.canonicalID])

        let after = merged(phoneRows())
        XCTAssertEqual(ExerciseConsolidation.applied(in: after).map(\.marker), [cable.marker, curl.marker])
        XCTAssertEqual(ExerciseConsolidation.resolve(id: curlLegacyID, name: nil, exercises: after)?.id, curl.canonicalID)
        XCTAssertEqual(ExerciseConsolidation.resolve(id: nil, name: "Chest Supported Cable Row", exercises: after)?.id, cable.canonicalID)
        XCTAssertEqual(ExerciseConsolidation.historicalIDs(for: cableLegacyID, exercises: after), cable.ids)
        XCTAssertNil(ExerciseConsolidation.resolve(id: nil, name: "Seated Leg Curl", exercises: after))
        XCTAssertNil(ExerciseConsolidation.resolve(id: nil, name: "SA CS Cable Row", exercises: after))
        XCTAssertNil(ExerciseConsolidation.resolve(id: UUID(), name: nil, exercises: after))
        XCTAssertNil(CSDBRowIdentity.resolve(id: curl.canonicalID, name: "Leg Curl", exercises: after),
                     "The CS DB Row identity stays its own group")
        XCTAssertThrowsError(try ExerciseCatalogService.makeExercise(name: "Lying Leg Curl", primaryMuscle: .hamstrings,
            type: .isolation, equipment: .machine, existingExercises: after)) { error in
            XCTAssertEqual(error as? ExerciseCatalogError, .duplicateName("Leg Curl"))
        }
    }

    func testCombinedHistoryKeepsEachRowsLiteralSetsAndCableProfiles() throws {
        let rows = merged(phoneRows())
        let older = session(100), newer = session(200)
        let entries = [
            SetEntry(sessionId: older.id, exerciseId: cable.canonicalID, setIndex: 1, weight: 70, reps: 12, isLocked: true),
            SetEntry(sessionId: newer.id, exerciseId: cableLegacyID, setIndex: 1, weight: 80, reps: 10, isLocked: true),
            SetEntry(sessionId: newer.id, exerciseId: cableLegacyID, setIndex: 2, weight: 80, reps: 9, isLocked: true)
        ]
        let profile = ExerciseResistanceProfile(workoutKind: .fixed, sessionId: newer.id, exerciseId: cableLegacyID,
            resistanceSource: .voltra, chainType: .inverseChains, chainPounds: 7, eccentricPounds: 3, frozenAt: newer.finishedAt)
        let value = try XCTUnwrap(ResistanceProfileService.value(profile))

        let latest = try XCTUnwrap(ExerciseEffortLookupService.globalEffort(exerciseId: cable.canonicalID,
            adaptiveSessions: [], adaptiveSetEntries: [], rotationSessions: [older, newer], rotationSetEntries: entries,
            resistanceRequirement: .cable(value), resistanceProfiles: [profile], exercises: rows))
        XCTAssertEqual(latest.sessionId, newer.id)
        XCTAssertEqual(latest.rows.map(\.weight), [80, 80])
        XCTAssertEqual(latest.profileComparison, .exact, "Same equipment: the legacy cable profile still compares")

        let sheets = try XCTUnwrap(ExerciseConsolidation.historyEfforts(for: cable.canonicalID, exercises: rows,
            sessions: [older, newer], entries: entries, adaptiveSessions: [], adaptiveEntries: [], profiles: [profile]))
        XCTAssertEqual(sheets.map(\.sets.count), [2, 1])
        XCTAssertEqual(sheets.first?.resistanceProfile, value)
        XCTAssertNil(ExerciseConsolidation.historyEfforts(for: cable.canonicalID, exercises: phoneRows(),
            sessions: [older, newer], entries: entries, adaptiveSessions: [], adaptiveEntries: [], profiles: [profile]),
            "No combined sheet before the merge")

        let movements = MovementHistoryService.movements(sessions: [older, newer], setEntries: entries,
            adaptiveSessions: [], adaptiveSetEntries: [], exercises: rows)
        XCTAssertEqual(movements.count, 1)
        XCTAssertEqual(movements[0].exerciseID, cable.canonicalID)
        XCTAssertEqual(movements[0].workoutCount, 2)
        XCTAssertEqual(MovementHistoryService.movements(sessions: [older, newer], setEntries: entries,
            adaptiveSessions: [], adaptiveSetEntries: [], exercises: phoneRows()).count, 2)

        let search = HistoryExerciseSearchService.results(query: "Chest Supported Cable", sessions: [older, newer],
            setEntries: entries, adaptiveSessions: [], adaptiveSetEntries: [], exercises: rows)
        XCTAssertEqual(search.count, 2)
        XCTAssertEqual(Set(search.map(\.exerciseName)), ["Chest-Supported Cable Row"])
    }

    func testLyingLegCurlInTheLegCurlSlotIsTheSameProgressionAfterTheMerge() throws {
        typealias Program = FixedCycleClusterProgramService
        let key = Program.balancedMovementKey(role: "legs", exerciseId: curl.canonicalID)
        let legacyKey = Program.balancedMovementKey(role: "legs", exerciseId: curlLegacyID)
        let september = session(100), october = session(200)
        func record(_ session: Session, _ id: UUID, _ key: String) throws -> ClusterOccurrenceRecord {
            try ClusterOccurrenceRecord(sessionId: session.id, cycleInstanceId: session.cycleInstanceId, templateId: UUID(),
                programVersionID: "\(Program.programIdentifier).v8", clusterID: Program.Cluster.cluster2.rawValue,
                absoluteStep: 30, templateDayPosition: 10, dayLabel: "Cluster 2 · G", completedAt: session.finishedAt!,
                exerciseSnapshots: [.init(position: 0, exerciseId: id, exerciseName: "curl", muscle: .hamstrings,
                    prescribedSetCount: 2, progressionKey: key, resistanceProfile: nil, completionStatus: .performed)])
        }
        let occurrences = [try record(september, curl.canonicalID, key), try record(october, curlLegacyID, legacyKey)]
        let entries = [
            SetEntry(sessionId: september.id, exerciseId: curl.canonicalID, setIndex: 1, weight: 90, reps: 10, isLocked: true),
            SetEntry(sessionId: october.id, exerciseId: curlLegacyID, setIndex: 1, weight: 100, reps: 8, isLocked: true),
            SetEntry(sessionId: october.id, exerciseId: curlLegacyID, setIndex: 2, weight: 100, reps: 7, isLocked: true)
        ]
        func lookup(_ exercises: [Exercise]) -> ExerciseEffortLookupResult? {
            ExerciseEffortLookupService.fixedCycleEffort(exerciseId: curl.canonicalID, cycleInstanceId: september.cycleInstanceId,
                cycleDayIndex: 0, adaptiveSessions: [], adaptiveSetEntries: [], rotationSessions: [september, october],
                rotationSetEntries: entries, progressionKey: key, progressionOccurrences: occurrences, exercises: exercises)
        }
        XCTAssertEqual(lookup(phoneRows())?.sessionId, september.id, "Before the merge the swap is another identity")
        let after = try XCTUnwrap(lookup(merged(phoneRows())))
        XCTAssertEqual(after.sessionId, october.id)
        XCTAssertEqual(after.rows.map(\.weight), [100, 100], "Literal rows, never concatenated across identities")

        XCTAssertFalse(Program.acceptsConsolidatedMovementKey(requestedKey: key, exerciseId: curl.canonicalID,
            snapshotKey: Program.balancedMovementKey(role: "shoulders", exerciseId: curlLegacyID), historicalIDs: curl.ids),
            "Only the same role carries over")
        XCTAssertFalse(Program.acceptsConsolidatedMovementKey(requestedKey: key, exerciseId: curl.canonicalID,
            snapshotKey: Program.balancedMovementKey(role: "legs", exerciseId: UUID()), historicalIDs: curl.ids))
    }

    // MARK: - Explicit rollout against a persistent store

    private func open(_ url: URL) throws -> ModelContainer {
        let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)
        return try ModelContainer(for: schema, migrationPlan: OpenLiftSchemaMigrationPlan.self,
            configurations: [ModelConfiguration("DuplicateMerge", schema: schema, url: url, cloudKitDatabase: .none)])
    }

    func testMergeBacksUpRemapsOnlyFutureSelectionsAndRerunsAsANoOp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DuplicateMerge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("default.store")
        let context = ModelContext.forTest(try open(url))
        phoneRows().forEach(context.insert)
        let completed = session(100)
        context.insert(completed)
        let legacySet = SetEntry(sessionId: completed.id, exerciseId: curlLegacyID, setIndex: 1, weight: 100, reps: 8, isLocked: true)
        context.insert(legacySet)
        context.insert(ExerciseResistanceProfile(workoutKind: .fixed, sessionId: completed.id, exerciseId: cableLegacyID,
            resistanceSource: .voltra, chainType: .inverseChains, chainPounds: 7, eccentricPounds: 3))
        let override = ClusterExerciseOccurrenceOverride(sessionId: completed.id, programVersionID: "v8",
            templateDayPosition: 4, slotPosition: 0, exerciseId: curlLegacyID)
        context.insert(override)
        let preference = ClusterExercisePreference(programVersionID: "openlift.clustered-hypertrophy.v3",
            templateDayPosition: 1, slotPosition: 1, exerciseId: cableLegacyID)
        context.insert(preference)
        let selection = AdaptiveExerciseSelectionPreference(muscle: .hamstrings, mode: .rotateRecent,
            pinnedExerciseId: curlLegacyID, eligibleExerciseIds: [curlLegacyID, curl.canonicalID])
        context.insert(selection)
        // Mark's phone has an open clustered draft without either legacy row.
        let draft = Session(cycleInstanceId: UUID(), cycleDayIndex: 0)
        context.insert(draft)
        let draftLegacyRow = SetEntry(sessionId: draft.id, exerciseId: curlLegacyID, setIndex: 1, weight: 0, reps: 0)
        context.insert(draftLegacyRow)
        context.insert(SetEntry(sessionId: draft.id, exerciseId: curl.canonicalID, setIndex: 1, weight: 0, reps: 0))
        try context.save()

        XCTAssertThrowsError(try BootstrapDataService.consolidateDuplicateExercises(modelContext: context, backupDirectory: root)) {
            XCTAssertEqual(($0 as? BootstrapDataService.ClusterRevisionError).map { "\($0)" }, "draftHasWork")
        }
        context.delete(draftLegacyRow)
        try context.save()
        XCTAssertThrowsError(try BootstrapDataService.consolidateDuplicateExercises(modelContext: context, backupDirectory: root,
            snapshot: { _, _ in throw NSError(domain: "backup", code: 1) }))
        XCTAssertTrue(try context.fetch(FetchDescriptor<Exercise>()).allSatisfy(\.isActive), "No backup, no change")

        let result = try BootstrapDataService.consolidateDuplicateExercises(modelContext: context, backupDirectory: root)
        XCTAssertEqual(result.appliedMarkers, [cable.marker, curl.marker])
        XCTAssertTrue(StoreBackupService.isValidSnapshot(at: try XCTUnwrap(result.backupURL)))

        let reopened = ModelContext.forTest(try open(url))
        let exercises = try reopened.fetch(FetchDescriptor<Exercise>())
        XCTAssertEqual(Set(exercises.filter { !$0.isActive }.map(\.id)), [cableLegacyID, curlLegacyID])
        XCTAssertEqual(Set(exercises.map(\.name)), ["Chest-Supported Cable Row", "Chest Supported Cable Row", "Leg Curl", "Lying Leg Curl"],
                       "Stored names are identity keys and never change")
        XCTAssertEqual(ExerciseConsolidation.applied(in: exercises).count, 2)
        let markers = try reopened.fetch(FetchDescriptor<TrainingPreference>())
        XCTAssertEqual(markers.first { $0.key == curl.marker }?.modeRawValue, curl.canonicalID.uuidString)
        XCTAssertEqual(try reopened.fetch(FetchDescriptor<ClusterExercisePreference>()).map(\.exerciseId), [cable.canonicalID])
        let remapped = try XCTUnwrap(reopened.fetch(FetchDescriptor<AdaptiveExerciseSelectionPreference>()).first)
        XCTAssertEqual(remapped.pinnedExerciseId, curl.canonicalID)
        XCTAssertEqual(remapped.eligibleExerciseIds, [curl.canonicalID])
        // Completed evidence keeps its original identity.
        XCTAssertEqual(try reopened.fetch(FetchDescriptor<SetEntry>()).first { $0.id == legacySet.id }?.exerciseId, curlLegacyID)
        XCTAssertEqual(try reopened.fetch(FetchDescriptor<ClusterExerciseOccurrenceOverride>()).map(\.exerciseId), [curlLegacyID])
        XCTAssertEqual(try reopened.fetch(FetchDescriptor<ExerciseResistanceProfile>()).map(\.exerciseId), [cableLegacyID])

        // Name-only recovery keeps the exact legacy row rather than duplicating sets.
        let byID = Dictionary(uniqueKeysWithValues: exercises.map { ($0.id, $0) })
        let byName = Dictionary(uniqueKeysWithValues: exercises.map { ($0.name.lowercased(), $0) })
        XCTAssertEqual(BootstrapDataService.resolveImportedExercise(id: nil, name: "Lying Leg Curl", byId: byID, byName: byName)?.id, curlLegacyID)

        // Normal startup neither re-seeds nor re-activates the legacy rows.
        _ = try BootstrapDataService.ensureExerciseCatalog(modelContext: reopened)
        let reseeded = try reopened.fetch(FetchDescriptor<Exercise>())
        XCTAssertEqual(reseeded.filter { ["Lying Leg Curl", "Chest Supported Cable Row"].contains($0.name) }.map(\.id).sorted { $0.uuidString < $1.uuidString },
                       [cableLegacyID, curlLegacyID].sorted { $0.uuidString < $1.uuidString })
        XCTAssertFalse(reseeded.contains { [cableLegacyID, curlLegacyID].contains($0.id) && $0.isActive })

        let rerun = try BootstrapDataService.consolidateDuplicateExercises(modelContext: reopened,
            snapshot: { _, _ in XCTFail("A rerun must not back up") })
        XCTAssertFalse(rerun.didApply)
    }

    func testMergeRefusesAnIncompleteOrAmbiguousCatalog() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DuplicateMerge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = ModelContext.forTest(try open(root.appendingPathComponent("default.store")))
        phoneRows().filter { $0.id != curlLegacyID }.forEach(context.insert)
        try context.save()
        XCTAssertThrowsError(try BootstrapDataService.consolidateDuplicateExercises(modelContext: context, backupDirectory: root))
        context.insert(Exercise(id: curlLegacyID, name: "Lying Leg Curl", primaryMuscle: .hamstrings, type: .isolation, equipment: .machine))
        context.insert(Exercise(name: "CS Cable Row", primaryMuscle: .back, type: .compound, equipment: .cable))
        try context.save()
        XCTAssertThrowsError(try BootstrapDataService.consolidateDuplicateExercises(modelContext: context, backupDirectory: root),
                             "A third row with a group name is ambiguous")
        XCTAssertTrue(try context.fetch(FetchDescriptor<Exercise>()).allSatisfy(\.isActive))
        XCTAssertTrue(try context.fetch(FetchDescriptor<TrainingPreference>()).isEmpty)
    }

    // MARK: - Opt-in copied real-store gate

    /// Runs the merge on a scratch copy of a phone backup. Opt in with
    /// TEST_RUNNER_OPENLIFT_REAL_DEVICE_STORE_DIRECTORY=<dir with default.store>.
    /// The supplied directory is only read.
    func testMergeOnCopiedRealDeviceStoreWhenOptedIn() throws {
        guard let supplied = ProcessInfo.processInfo.environment["OPENLIFT_REAL_DEVICE_STORE_DIRECTORY"]
            .map({ URL(fileURLWithPath: $0, isDirectory: true) }),
              FileManager.default.fileExists(atPath: supplied.appendingPathComponent("default.store").path) else {
            throw XCTSkip("Copied real-store merge gate is opt-in (OPENLIFT_REAL_DEVICE_STORE_DIRECTORY).")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DuplicateMergeRealStore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["default.store", "default.store-wal", "default.store-shm"]
        where FileManager.default.fileExists(atPath: supplied.appendingPathComponent(name).path) {
            try FileManager.default.copyItem(at: supplied.appendingPathComponent(name), to: root.appendingPathComponent(name))
        }
        let context = ModelContext.forTest(try open(root.appendingPathComponent("default.store")))
        func counts() throws -> [Int] {
            [try context.fetchCount(FetchDescriptor<SetEntry>()), try context.fetchCount(FetchDescriptor<AdaptiveSetEntry>()),
             try context.fetchCount(FetchDescriptor<ClusterOccurrenceRecord>()), try context.fetchCount(FetchDescriptor<ExerciseResistanceProfile>()),
             try context.fetchCount(FetchDescriptor<Session>()), try context.fetchCount(FetchDescriptor<Exercise>())]
        }
        func movements() throws -> [MovementHistory] {
            MovementHistoryService.movements(sessions: try context.fetch(FetchDescriptor<Session>()),
                setEntries: try context.fetch(FetchDescriptor<SetEntry>()),
                adaptiveSessions: try context.fetch(FetchDescriptor<AdaptiveWorkoutSession>()),
                adaptiveSetEntries: try context.fetch(FetchDescriptor<AdaptiveSetEntry>()),
                exercises: try context.fetch(FetchDescriptor<Exercise>()),
                occurrences: try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>()))
        }
        let before = try counts()
        let movementsBefore = try movements()
        let groups = ExerciseConsolidation.duplicateMerge2026_12_10
        var expectedWorkouts: [UUID: Int] = [:]
        for group in groups {
            let parts = movementsBefore.filter { $0.exerciseID.map(group.contains) == true }
            XCTAssertEqual(parts.count, 2, "\(group.name) is two movements before the merge")
            expectedWorkouts[group.canonicalID] = Set(parts.flatMap { $0.performances.map(\.sessionID) }).count
            print("OPENLIFT_MERGE_GATE before \(group.name): \(parts.map { "\($0.name)=\($0.workoutCount)" })")
        }

        let result = try BootstrapDataService.consolidateDuplicateExercises(modelContext: context, backupDirectory: root)
        XCTAssertEqual(result.appliedMarkers, groups.map(\.marker))
        XCTAssertTrue(StoreBackupService.isValidSnapshot(at: try XCTUnwrap(result.backupURL)))
        XCTAssertEqual(try counts(), before, "No set, occurrence, profile, session or exercise row is added or removed")

        let movementsAfter = try movements()
        for group in groups {
            let parts = movementsAfter.filter { $0.exerciseID.map(group.contains) == true }
            XCTAssertEqual(parts.map(\.exerciseID), [group.canonicalID])
            XCTAssertEqual(parts.first?.workoutCount, expectedWorkouts[group.canonicalID])
            print("OPENLIFT_MERGE_GATE after \(group.name): \(parts.first?.workoutCount ?? 0) workouts")
        }

        // The next Leg Curl exposure reads the newest performed snapshot of either row.
        typealias Program = FixedCycleClusterProgramService
        let key = Program.balancedMovementKey(role: "legs", exerciseId: curl.canonicalID)
        let legacyKey = Program.balancedMovementKey(role: "legs", exerciseId: curlLegacyID)
        let occurrences = try context.fetch(FetchDescriptor<ClusterOccurrenceRecord>())
        let newest = occurrences.filter { occurrence in
            occurrence.exerciseSnapshots.contains { [key, legacyKey].contains($0.progressionKey) && $0.completionStatus == .performed }
        }.max { $0.completedAt < $1.completedAt }
        let sessions = try context.fetch(FetchDescriptor<Session>())
        let lookup = ExerciseEffortLookupService.fixedCycleEffort(exerciseId: curl.canonicalID, cycleInstanceId: UUID(),
            cycleDayIndex: 0, adaptiveSessions: try context.fetch(FetchDescriptor<AdaptiveWorkoutSession>()),
            adaptiveSetEntries: try context.fetch(FetchDescriptor<AdaptiveSetEntry>()), rotationSessions: sessions,
            rotationSetEntries: try context.fetch(FetchDescriptor<SetEntry>()), progressionKey: key,
            progressionOccurrences: occurrences, resistanceProfiles: try context.fetch(FetchDescriptor<ExerciseResistanceProfile>()),
            exercises: try context.fetch(FetchDescriptor<Exercise>()))
        print("OPENLIFT_MERGE_GATE next Leg Curl prefill: session=\(lookup?.sessionId.uuidString ?? "none") rows=\(lookup?.rows.map { "\($0.weight)x\($0.reps)" } ?? [])")
        XCTAssertEqual(lookup?.sessionId, newest?.sessionId)

        XCTAssertFalse(try BootstrapDataService.consolidateDuplicateExercises(modelContext: context,
            snapshot: { _, _ in XCTFail("A rerun must not back up") }).didApply)
    }
}
