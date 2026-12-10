import XCTest
import SwiftData
@testable import OpenLift

final class ExerciseCatalogServiceTests: XCTestCase {
    func testMakeExerciseTrimsNameAndPreservesSelectedMetadata() throws {
        let exercise = try ExerciseCatalogService.makeExercise(
            name: "  Belt Squat  ",
            primaryMuscle: .quads,
            type: .compound,
            equipment: .machine,
            existingExercises: []
        )

        XCTAssertEqual(exercise.name, "Belt Squat")
        XCTAssertEqual(exercise.primaryMuscle, .quads)
        XCTAssertEqual(exercise.type, .compound)
        XCTAssertEqual(exercise.equipment, .machine)
        XCTAssertTrue(exercise.isActive)
    }

    func testMakeExerciseRejectsCaseAndWhitespaceEquivalentDuplicate() {
        let existing = Exercise(
            name: "Incline Dumbbell Press",
            primaryMuscle: .chest,
            type: .compound,
            equipment: .dumbbell
        )

        XCTAssertThrowsError(
            try ExerciseCatalogService.makeExercise(
                name: "  incline   DUMBBELL press ",
                primaryMuscle: .chest,
                type: .compound,
                equipment: .dumbbell,
                existingExercises: [existing]
            )
        ) { error in
            XCTAssertEqual(
                error as? ExerciseCatalogError,
                .duplicateName("incline   DUMBBELL press")
            )
        }
    }

    func testMakeExerciseRejectsEmptyNameThroughProductionValidator() {
        XCTAssertThrowsError(
            try ExerciseCatalogService.makeExercise(
                name: "   ",
                primaryMuscle: .back,
                type: .isolation,
                equipment: .cable,
                existingExercises: []
            )
        ) { error in
            XCTAssertEqual(
                error as? OpenLiftValidationError,
                .emptyName(entity: "Exercise")
            )
        }
    }
    func testCompactAliasesPreserveSetupAndRejectAmbiguityWithoutConsolidation() throws {
        let canonical = Exercise(id: CSDBRowIdentity.canonicalID, name: "Chest-Supported Dumbbell Row", primaryMuscle: .back, type: .compound, equipment: .dumbbell)
        let legacy = CSDBRowIdentity.legacyIDs.map { Exercise(id: $0, name: $0 == CSDBRowIdentity.legacyIDs.sorted(by: { $0.uuidString < $1.uuidString })[0] ? "Helms Row" : "Chest Supported Row", primaryMuscle: .back, type: .compound, equipment: .dumbbell) }
        let first = Exercise(name: "Chest Supported Cable Row", primaryMuscle: .back, type: .compound, equipment: .cable)
        let second = Exercise(name: "Chest-Supported Cable Row", primaryMuscle: .back, type: .compound, equipment: .cable)
        let unilateral = Exercise(name: "Single-Arm Chest-Supported Cable Row", primaryMuscle: .back, type: .compound, equipment: .cable)
        let catalog = [canonical, first, second, unilateral] + legacy
        XCTAssertTrue(CompactExerciseName.normalize(catalog))
        XCTAssertEqual(canonical.name, "CS DB Row")
        XCTAssertEqual(unilateral.name, "SA CS Cable Row")
        XCTAssertNil(CSDBRowIdentity.canonical(in: catalog))
        XCTAssertEqual(CSDBRowIdentity.historicalIDs(for: canonical.id, exercises: catalog), [canonical.id])
        XCTAssertEqual(first.name, "Chest Supported Cable Row")
        XCTAssertEqual(second.name, "Chest-Supported Cable Row")
        XCTAssertNil(CompactExerciseName.resolve("CS Cable Row", in: catalog))
        XCTAssertEqual(CompactExerciseName.resolve("Chest Supported Cable Row", in: catalog)?.id, first.id)
        let byID = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        let byName = Dictionary(uniqueKeysWithValues: catalog.map { ($0.name.lowercased(), $0) })
        for name in ["Single Arm Chest Supported Cable Row", "Single-Arm Chest-Supported Cable Row", "SA CS Cable Row"] {
            XCTAssertEqual(BootstrapDataService.resolveImportedExercise(id: nil, name: name, byId: byID, byName: byName)?.id, unilateral.id)
        }
        XCTAssertNil(BootstrapDataService.resolveImportedExercise(id: nil, name: "CS Cable Row", byId: byID, byName: byName))
        XCTAssertFalse(CompactExerciseName.normalize(catalog))
        XCTAssertEqual(CompactExerciseName.display("Incline Side-Lying Dumbbell Lateral Raise"), "Incline Side-Lying DB Lateral Raise")
    }

    @MainActor
    func testCompactBootstrapSeedsOnceAndTemplatesResolveOldNames() throws {
        let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)
        let store = OpenLiftModelContainerFactory.makeInMemory(schema: schema)
        let context = ModelContext.forTest(store)
        let existing = Exercise(name: "Dumbbell Preacher Curl", primaryMuscle: .biceps, type: .isolation, equipment: .dumbbell)
        context.insert(existing); try context.save()
        let first = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        XCTAssertEqual(existing.name, "DB Preacher Curl")
        XCTAssertFalse(first.contains { $0.name.contains("Dumbbell") || $0.name.contains("Single-Arm") || $0.name.contains("Chest Supported") })
        let ids = Set(first.map(\.id))
        let second = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        XCTAssertEqual(ids, Set(second.map(\.id)))
        XCTAssertFalse(context.hasChanges)
        _ = try BootstrapDataService.defaultStarterTemplate(exercises: second)
        _ = try BootstrapDataService.pushPullABTemplate(exercises: second, sourceTemplate: nil)
        _ = try FixedCycleClusterProgramService.makeTemplate(exercises: second)
        XCTAssertThrowsError(try ExerciseCatalogService.makeExercise(name: "Dumbbell Preacher Curl", primaryMuscle: .biceps, type: .isolation, equipment: .dumbbell, existingExercises: second))
    }

}
