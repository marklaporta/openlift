import Foundation
import SwiftData
import XCTest
@testable import OpenLift

/// Each backup-gated clustered revision has its own copy of the fresh-backup gate,
/// so every copy is exercised. The cases share one set of assertions instead of
/// one near-identical test class per revision.
@MainActor
final class RevisionBackupGateTests: XCTestCase {
    private typealias Apply = @MainActor (ModelContext, URL?, @escaping (URL, URL) throws -> Void) throws
        -> (revision: BootstrapDataService.ClusteredProgramRolloutResult, backupURL: URL?)

    private struct Revision {
        let name: String
        /// Brings a fresh store to the program state just before this revision.
        let prepare: @MainActor (ModelContext) throws -> BootstrapDataService.ClusteredProgramRolloutResult
        let apply: Apply
        let marker: String
        let backupPrefix: String
        let rotationStatesBefore: Int
    }

    private static let revisions: [Revision] = [
        Revision(
            name: "seated shrugs",
            prepare: { context in
                _ = try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)
                return try BootstrapDataService.prepareSeptember2026ClusterRevision(modelContext: context, backupConfirmed: true)
            },
            apply: { context, directory, snapshot in
                let result = try BootstrapDataService.applySeatedShrugRevisionWithFreshBackup(
                    modelContext: context, backupDirectory: directory, snapshot: snapshot)
                return (result.revision, result.backupURL)
            },
            marker: BootstrapDataService.seatedShrugRevisionMarker,
            backupPrefix: "before-alternating-shrugs",
            rotationStatesBefore: 6),
        Revision(
            name: "third side delt",
            prepare: { context in
                _ = try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)
                _ = try BootstrapDataService.prepareSeptember2026ClusterRevision(modelContext: context, backupConfirmed: true)
                return try BootstrapDataService.prepareSeatedShrugClusterRevision(modelContext: context, backupConfirmed: true)
            },
            apply: { context, directory, snapshot in
                let result = try BootstrapDataService.applySideDeltRevisionWithFreshBackup(
                    modelContext: context, backupDirectory: directory, snapshot: snapshot)
                return (result.revision, result.backupURL)
            },
            marker: BootstrapDataService.sideDeltRevisionMarker,
            backupPrefix: "before-third-side-delt",
            rotationStatesBefore: 9),
        Revision(
            name: "side delt order",
            prepare: { context in
                _ = try BootstrapDataService.prepareClusteredProgramRollout(modelContext: context)
                _ = try BootstrapDataService.prepareSeptember2026ClusterRevision(modelContext: context, backupConfirmed: true)
                _ = try BootstrapDataService.prepareSeatedShrugClusterRevision(modelContext: context, backupConfirmed: true)
                return try BootstrapDataService.prepareSideDeltClusterRevision(modelContext: context, backupConfirmed: true)
            },
            apply: { context, directory, snapshot in
                let result = try BootstrapDataService.applySideDeltOrderWithFreshBackup(
                    modelContext: context, backupDirectory: directory, snapshot: snapshot)
                return (result.revision, result.backupURL)
            },
            marker: BootstrapDataService.sideDeltOrderMarker,
            backupPrefix: "before-side-delt-order",
            rotationStatesBefore: 12),
    ]

    private struct Fixture {
        let root: URL
        let container: ModelContainer
        let context: ModelContext
        let cycle: ActiveCycleInstance
        let templateID: UUID
        let exerciseID: UUID
        var backups: URL { root.appendingPathComponent("revision-backups") }
    }

    @MainActor
    private func fixture(_ revision: Revision) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RevisionBackupGate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)
        let container = try ModelContainer(for: schema, migrationPlan: OpenLiftSchemaMigrationPlan.self,
            configurations: [ModelConfiguration("RevisionBackupGate", schema: schema,
                url: root.appendingPathComponent("default.store"), cloudKitDatabase: .none)])
        let context = ModelContext.forTest(container)
        let prepared = try revision.prepare(context)
        let cycle = try XCTUnwrap(try context.fetch(FetchDescriptor<ActiveCycleInstance>()).first)
        let exercise = try XCTUnwrap(try context.fetch(FetchDescriptor<Exercise>()).first)
        return Fixture(root: root, container: container, context: context, cycle: cycle,
            templateID: prepared.templateId, exerciseID: exercise.id)
    }

    private func addHistory(_ f: Fixture, reps: Int) throws -> UUID {
        let session = Session(cycleInstanceId: f.cycle.id, cycleDayIndex: 0,
            finishedAt: Date(timeIntervalSince1970: Double(reps)), status: .completed)
        f.context.insert(session)
        f.context.insert(SetEntry(sessionId: session.id, exerciseId: f.exerciseID,
            setIndex: 1, weight: 40, reps: reps, isLocked: true))
        try f.context.save()
        return session.id
    }

    private func hasMarker(_ revision: Revision, _ context: ModelContext) throws -> Bool {
        try context.fetch(FetchDescriptor<TrainingPreference>()).contains { $0.key == revision.marker }
    }

    @MainActor
    func testFreshSnapshotContainsLatestPreRevisionStateAndRepeatDoesNotCreateAnotherBackup() throws {
        for revision in Self.revisions {
            let f = try fixture(revision)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let earlierID = try addHistory(f, reps: 10)
            try FileManager.default.createDirectory(at: f.backups, withIntermediateDirectories: true)
            let stale = f.backups.appendingPathComponent("\(revision.backupPrefix)-older.sqlite")
            try StoreBackupService.snapshot(storeAt: f.root.appendingPathComponent("default.store"), into: stale)
            let staleBytes = try Data(contentsOf: stale)
            let latestID = try addHistory(f, reps: 14)
            let applied = try revision.apply(f.context, f.backups, StoreBackupService.snapshot)
            XCTAssertTrue(applied.revision.didApply, revision.name)
            let backup = try XCTUnwrap(applied.backupURL, revision.name)
            XCTAssertNotEqual(backup, stale, revision.name)
            XCTAssertTrue(StoreBackupService.isValidSnapshot(at: backup), revision.name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path + "-wal"), revision.name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path + "-shm"), revision.name)
            XCTAssertEqual(try Data(contentsOf: stale), staleBytes, revision.name)
            let inspection = f.root.appendingPathComponent("inspection.store")
            try FileManager.default.copyItem(at: backup, to: inspection)
            let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)
            let inspectionContainer = try ModelContainer(for: schema, migrationPlan: OpenLiftSchemaMigrationPlan.self,
                configurations: [ModelConfiguration("Inspection", schema: schema, url: inspection, cloudKitDatabase: .none)])
            let saved = ModelContext.forTest(inspectionContainer)
            XCTAssertEqual(Set(try saved.fetch(FetchDescriptor<Session>()).map(\.id)), [earlierID, latestID], revision.name)
            XCTAssertEqual(try saved.fetch(FetchDescriptor<SetEntry>()).map(\.reps).sorted(), [10, 14], revision.name)
            XCTAssertEqual(try saved.fetch(FetchDescriptor<ActiveCycleInstance>()).first?.templateId, f.templateID, revision.name)
            XCTAssertFalse(try hasMarker(revision, saved), revision.name)
            let repeated = try revision.apply(f.context, f.backups) { _, _ in
                XCTFail("Already-applied revisions must not create backup churn (\(revision.name))")
            }
            XCTAssertFalse(repeated.revision.didApply, revision.name)
            XCTAssertNil(repeated.backupURL, revision.name)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(at: f.backups, includingPropertiesForKeys: nil).count, 2, revision.name)
            XCTAssertEqual(try f.context.fetch(FetchDescriptor<Session>()).count, 2, revision.name)
        }
    }

    @MainActor
    func testSnapshotFailureAndInvalidSnapshotLeaveProgramUntouched() throws {
        enum Injected: Error { case snapshotFailure }
        for revision in Self.revisions {
            let f = try fixture(revision)
            defer { try? FileManager.default.removeItem(at: f.root) }
            _ = try addHistory(f, reps: 12)
            XCTAssertThrowsError(try revision.apply(f.context, f.backups) { _, _ in throw Injected.snapshotFailure }, revision.name)
            XCTAssertThrowsError(try revision.apply(f.context, f.backups) { _, target in
                try Data("not SQLite".utf8).write(to: target)
            }, revision.name)
            XCTAssertEqual(f.cycle.templateId, f.templateID, revision.name)
            XCTAssertEqual(try f.context.fetch(FetchDescriptor<ClusterRotationState>()).count, revision.rotationStatesBefore, revision.name)
            XCTAssertEqual(try f.context.fetch(FetchDescriptor<Session>()).count, 1, revision.name)
            XCTAssertEqual(try f.context.fetch(FetchDescriptor<SetEntry>()).first?.reps, 12, revision.name)
            XCTAssertFalse(try hasMarker(revision, f.context), revision.name)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(at: f.backups, includingPropertiesForKeys: nil).isEmpty, revision.name)
        }
    }

    @MainActor
    func testPendingChangesAndDraftAreRefusedBeforeBackupWithoutDiscardingWork() throws {
        for revision in Self.revisions {
            let f = try fixture(revision)
            defer { try? FileManager.default.removeItem(at: f.root) }
            f.cycle.currentDayIndex = 1
            XCTAssertThrowsError(try revision.apply(f.context, f.backups) { _, _ in
                XCTFail("Pending edits cannot reach backup (\(revision.name))")
            }, revision.name)
            XCTAssertTrue(f.context.hasChanges, revision.name)
            XCTAssertEqual(f.cycle.currentDayIndex, 1, "Do not roll back unrelated pending edits (\(revision.name))")
            f.context.rollback()
            let draft = Session(cycleInstanceId: f.cycle.id, cycleDayIndex: 0, status: .draft)
            f.context.insert(draft)
            let entered = SetEntry(sessionId: draft.id, exerciseId: f.exerciseID, setIndex: 1, weight: 50, reps: 13, isLocked: true)
            f.context.insert(entered)
            try f.context.save()
            XCTAssertThrowsError(try revision.apply(f.context, f.backups) { _, _ in
                XCTFail("A draft cannot reach backup (\(revision.name))")
            }, revision.name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.backups.path), revision.name)
            XCTAssertEqual(f.cycle.templateId, f.templateID, revision.name)
            XCTAssertEqual(try f.context.fetch(FetchDescriptor<Session>()).first?.id, draft.id, revision.name)
            XCTAssertEqual(try f.context.fetch(FetchDescriptor<SetEntry>()).first?.id, entered.id, revision.name)
            XCTAssertEqual(entered.reps, 13, revision.name)
            XCTAssertTrue(entered.isLocked, revision.name)
        }
    }

    @MainActor
    func testAdaptiveDraftIsRetainedAndRefusedBeforeBackup() throws {
        for revision in Self.revisions {
            let f = try fixture(revision)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let draft = AdaptiveWorkoutSession(generatedPlanId: UUID())
            f.context.insert(draft)
            let row = AdaptiveSetEntry(adaptiveSessionId: draft.id, occurrenceId: UUID(),
                exerciseId: f.exerciseID, setIndex: 1, weight: 30, reps: 12, isLocked: true)
            f.context.insert(row)
            try f.context.save()
            XCTAssertThrowsError(try revision.apply(f.context, f.backups) { _, _ in
                XCTFail("Adaptive draft must not reach backup (\(revision.name))")
            }, revision.name)
            XCTAssertEqual(f.cycle.templateId, f.templateID, revision.name)
            XCTAssertEqual(try f.context.fetch(FetchDescriptor<AdaptiveWorkoutSession>()).first?.id, draft.id, revision.name)
            XCTAssertEqual(try f.context.fetch(FetchDescriptor<AdaptiveSetEntry>()).first?.id, row.id, revision.name)
            XCTAssertEqual(row.reps, 12, revision.name)
            XCTAssertTrue(row.isLocked, revision.name)
        }
    }
}
