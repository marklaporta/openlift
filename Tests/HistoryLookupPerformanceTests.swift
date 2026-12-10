import XCTest
@testable import OpenLift

/// Regression coverage for the speedups that replaced per-render rescans of
/// all stored history: the effort-lookup index, memoized occurrence snapshot
/// decoding, and the export-file decode cache.
final class HistoryLookupPerformanceTests: XCTestCase {
    private struct History {
        let cycleID = UUID()
        let exerciseIDs: [UUID]
        let sessions: [Session]
        let entries: [SetEntry]
    }

    /// A long, realistic rotation history: every session logs every exercise,
    /// with a few unlocked or zero-rep rows that must stay ineligible.
    private func makeHistory(sessionCount: Int, exerciseCount: Int, setsPerExercise: Int) -> History {
        let exerciseIDs = (0..<exerciseCount).map { _ in UUID() }
        let cycleID = UUID()
        var sessions: [Session] = []
        var entries: [SetEntry] = []
        for index in 0..<sessionCount {
            let session = Session(
                cycleInstanceId: cycleID,
                cycleDayIndex: index % 3,
                dayLabelSnapshot: "Day \(index % 3 + 1)",
                finishedAt: Date(timeIntervalSince1970: TimeInterval(1_000 + index * 86_400)),
                status: .completed
            )
            sessions.append(session)
            for (exerciseIndex, exerciseID) in exerciseIDs.enumerated() {
                for setIndex in 1...setsPerExercise {
                    entries.append(SetEntry(
                        sessionId: session.id,
                        exerciseId: exerciseID,
                        setIndex: setIndex,
                        weight: Double(20 + exerciseIndex * 5 + index % 7),
                        reps: (index + setIndex) % 11 == 0 ? 0 : 8 + setIndex,
                        isLocked: (index + exerciseIndex) % 13 != 0
                    ))
                }
            }
        }
        return History(exerciseIDs: exerciseIDs, sessions: sessions, entries: entries)
    }

    /// The pre-index rule, written out the slow way: the newest completed
    /// session holding locked positive-rep rows for the exercise.
    private func referenceLatest(
        exerciseID: UUID,
        sessions: [Session],
        entries: [SetEntry],
        excludingSessionID: UUID?
    ) -> (UUID, [ComparableSetRow])? {
        let candidates = sessions.compactMap { session -> (Session, [ComparableSetRow])? in
            guard session.id != excludingSessionID, session.status == .completed else { return nil }
            let rows = entries
                .filter { $0.sessionId == session.id && $0.exerciseId == exerciseID && $0.isLocked && $0.reps > 0 }
                .sorted { $0.setIndex < $1.setIndex }
                .map { ComparableSetRow(setIndex: $0.setIndex, weight: $0.weight, reps: $0.reps, isLocked: true) }
            return rows.isEmpty ? nil : (session, rows)
        }
        return candidates.max {
            let left = $0.0.finishedAt ?? $0.0.createdAt
            let right = $1.0.finishedAt ?? $1.0.createdAt
            if left != right { return left < right }
            return $0.0.id.uuidString < $1.0.id.uuidString
        }.map { ($0.0.id, $0.1) }
    }

    func testIndexedEffortLookupMatchesFullHistoryScan() {
        let history = makeHistory(sessionCount: 60, exerciseCount: 6, setsPerExercise: 3)
        let excluded = history.sessions.last?.id
        let index = ExerciseEffortHistoryIndex(
            adaptiveSetEntries: [],
            rotationSetEntries: history.entries,
            resistanceProfiles: [],
            exercises: []
        )
        for exerciseID in history.exerciseIDs {
            let expected = referenceLatest(
                exerciseID: exerciseID,
                sessions: history.sessions,
                entries: history.entries,
                excludingSessionID: excluded
            )
            for shared in [nil, index] {
                let result = ExerciseEffortLookupService.globalEffort(
                    exerciseId: exerciseID,
                    excludingSessionId: excluded,
                    adaptiveSessions: [],
                    adaptiveSetEntries: [],
                    rotationSessions: history.sessions,
                    rotationSetEntries: history.entries,
                    historyIndex: shared
                )
                XCTAssertEqual(result?.sessionId, expected?.0)
                XCTAssertEqual(result?.rows, expected?.1)
            }
        }
    }

    func testPrefillForAFullWorkoutStaysFastWithLongHistory() {
        // Before the index, each lookup rescanned every stored set once per
        // session: 15 lookups here meant roughly 15 × 400 × 9,600 row checks.
        let history = makeHistory(sessionCount: 400, exerciseCount: 8, setsPerExercise: 3)
        let draft = Session(cycleInstanceId: history.cycleID, cycleDayIndex: 0)
        let start = Date()
        let index = ExerciseEffortHistoryIndex(
            adaptiveSetEntries: [],
            rotationSetEntries: history.entries,
            resistanceProfiles: [],
            exercises: []
        )
        for lookup in 0..<15 {
            _ = ExerciseEffortLookupService.fixedCycleEffort(
                exerciseId: history.exerciseIDs[lookup % history.exerciseIDs.count],
                cycleInstanceId: draft.cycleInstanceId,
                cycleDayIndex: draft.cycleDayIndex,
                excludingSessionId: draft.id,
                adaptiveSessions: [],
                adaptiveSetEntries: [],
                rotationSessions: history.sessions,
                rotationSetEntries: history.entries,
                historyIndex: index
            )
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testIndexResolvesDuplicateProfilesToNoProfileLikeTheService() throws {
        let sessionID = UUID()
        let exerciseID = UUID()
        let single = ExerciseResistanceProfile(
            workoutKind: .fixed, sessionId: sessionID, exerciseId: exerciseID,
            resistanceSource: .weightStack
        )
        let index = ExerciseEffortHistoryIndex(
            adaptiveSetEntries: [], rotationSetEntries: [], resistanceProfiles: [single], exercises: []
        )
        XCTAssertEqual(
            index.profileValue(workoutKind: .fixed, sessionId: sessionID, exerciseId: exerciseID, occurrenceId: nil),
            ResistanceProfileService.value(single)
        )
        XCTAssertNil(index.profileValue(workoutKind: .adHoc, sessionId: sessionID, exerciseId: exerciseID, occurrenceId: nil))

        let duplicate = ExerciseResistanceProfile(
            workoutKind: .fixed, sessionId: sessionID, exerciseId: exerciseID,
            resistanceSource: .weightStack
        )
        let duplicated = ExerciseEffortHistoryIndex(
            adaptiveSetEntries: [], rotationSetEntries: [], resistanceProfiles: [single, duplicate], exercises: []
        )
        XCTAssertThrowsError(try ResistanceProfileService.profile(
            workoutKind: .fixed, sessionId: sessionID, exerciseId: exerciseID, occurrenceId: nil,
            in: [single, duplicate]
        ))
        XCTAssertNil(duplicated.profileValue(
            workoutKind: .fixed, sessionId: sessionID, exerciseId: exerciseID, occurrenceId: nil
        ))
    }

    func testIndexHistoricalIDsMatchCatalogRule() {
        let index = ExerciseEffortHistoryIndex(
            adaptiveSetEntries: [], rotationSetEntries: [], resistanceProfiles: [], exercises: []
        )
        for id in [UUID(), CSDBRowIdentity.canonicalID] + Array(CSDBRowIdentity.legacyIDs) {
            XCTAssertEqual(index.historicalIDs(for: id), CSDBRowIdentity.historicalIDs(for: id, exercises: []))
        }
    }

    func testOccurrenceSnapshotsDecodeOnceButFollowCorrections() throws {
        let exerciseID = UUID()
        let occurrence = try ClusterOccurrenceRecord(
            sessionId: UUID(), cycleInstanceId: UUID(), templateId: UUID(),
            programVersionID: "program.v1", clusterID: "cluster-1", positionIndex: 0,
            templateDayPosition: 0, dayLabel: "Cluster 1 · A",
            exerciseSnapshots: [ClusterExerciseProgressionSnapshot(
                position: 0, exerciseId: exerciseID, exerciseName: "Old Name", muscle: .chest,
                prescribedSetCount: 3, progressionKey: "program.v1.cluster-1.chest.a",
                resistanceProfile: nil, completionStatus: .performed
            )]
        )
        XCTAssertEqual(occurrence.exerciseSnapshots.map(\.exerciseName), ["Old Name"])
        XCTAssertEqual(occurrence.exerciseSnapshots, occurrence.exerciseSnapshots)
        try occurrence.correctExerciseName(exerciseId: exerciseID, name: "New Name")
        XCTAssertEqual(occurrence.exerciseSnapshots.map(\.exerciseName), ["New Name"])
    }

    func testExportFileCacheRedecodesOnlyChangedWorkoutFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var decodeCount = 0
        let cache = ExportFileDecodeCache<String> { data, _ in
            decodeCount += 1
            return String(data: data, encoding: .utf8)
        }
        let workout = directory.appendingPathComponent("workout-1.json")
        try Data("first".utf8).write(to: workout)
        try Data("ignored".utf8).write(to: directory.appendingPathComponent("notes.json"))

        XCTAssertEqual(cache.values(in: [directory]), ["first"])
        XCTAssertEqual(cache.values(in: [directory]), ["first"])
        XCTAssertEqual(decodeCount, 1)

        try Data("second version".utf8).write(to: workout)
        XCTAssertEqual(cache.values(in: [directory]), ["second version"])
        XCTAssertEqual(decodeCount, 2)

        try FileManager.default.removeItem(at: workout)
        XCTAssertEqual(cache.values(in: [directory]), [])
    }
}
