import XCTest
@testable import OpenLift

/// Movement-first labels are display-only: stored names stay the identity key.
final class ExerciseDisplayNameTests: XCTestCase {
    private func exercise(_ name: String, _ muscle: MuscleGroup = .chest, active: Bool = true) -> Exercise {
        Exercise(name: name, primaryMuscle: muscle, type: .compound, equipment: .dumbbell, isActive: active)
    }

    /// Active catalog from the Dec 9 2026 phone backup.
    private let phoneCatalog: [(String, MuscleGroup)] = [
        ("Assisted Pull-Up", .back), ("CS DB Row", .back), ("Cable Lat Pullover", .back), ("Cable Row", .back),
        ("Chest Supported Cable Row", .back), ("Chest-Supported Cable Row", .back), ("DB Lat Pullover", .back),
        ("Lat Prayer", .back), ("Lat Pulldown", .back), ("SA CS Cable Row", .back), ("SA Cable Row", .back),
        ("SA DB Row", .back), ("SA Lat Pulldown", .back), ("Standing Cable Row", .back),
        ("Bayesian Curl", .biceps), ("Cable Curl", .biceps), ("Cable Preacher Curl", .biceps), ("DB Curl", .biceps),
        ("DB Preacher Curl", .biceps), ("EZ Bar Curl", .biceps), ("EZ Cable Curl", .biceps), ("Incline Curl", .biceps),
        ("Seated DB Hammer Curl", .biceps), ("Stair Calves", .calves), ("Standing Calf Raise", .calves),
        ("Cable Fly", .chest), ("Cambered Bar Bench Press", .chest), ("Flat Cable Flye", .chest), ("Flat DB Flye", .chest),
        ("Flat DB Press", .chest), ("Incline Cable Flye", .chest), ("Incline DB Flye", .chest), ("Incline DB Press", .chest),
        ("Incline Press-Flye", .chest), ("Machine Chest Press", .chest), ("Seated Cable Flye", .chest),
        ("Bench-Supported Cable Wrist Curl (Supinated)", .forearms), ("Bench-Supported Cable Wrist Extension (Pronated)", .forearms),
        ("Bench-Supported Wrist Curl", .forearms), ("Captain of Crush", .forearms), ("Reverse Curl", .forearms),
        ("Front Foot Elevated Split Squat", .glutes), ("Hip Thrust", .glutes),
        ("Back Extension", .hamstrings), ("Glute-Ham Raise", .hamstrings), ("Leg Curl", .hamstrings), ("Lying Leg Curl", .hamstrings),
        ("Reverse Hyper", .hamstrings), ("Rhino Harness SLDL", .hamstrings), ("Romanian Deadlift", .hamstrings),
        ("Seated Leg Curl", .hamstrings), ("Stiff-Leg Deadlift", .hamstrings),
        ("Back Squat", .quads), ("Belt Squat", .quads), ("Bulgarian Split Squat", .quads), ("Hack Squat", .quads),
        ("Leg Extension", .quads), ("Leg Press", .quads), ("Pendulum Squat", .quads), ("Safety Bar Squat", .quads),
        ("Sumo Belt Squat", .quads),
        ("Arnold Lateral Raise", .sideDelts), ("Cable Crossover Lateral Raise", .sideDelts), ("Cable Lateral Raise", .sideDelts),
        ("DB Lateral Raise", .sideDelts), ("Incline Side-Lying DB Lateral Raise", .sideDelts), ("Lying Cable Flye", .sideDelts),
        ("Machine Lateral Raise", .sideDelts), ("Super ROM DB Lateral Raise", .sideDelts), ("Seated DB Shrugs", .traps),
        ("Assisted Dips", .triceps), ("Cable Pushdown", .triceps), ("DB Skullcrusher", .triceps),
        ("Overhead Cable Extension", .triceps), ("Overhead DB Extension", .triceps), ("Overhead EZ Bar Extension", .triceps),
        ("Overhead SA Cable Extension", .triceps), ("Skull Crusher", .triceps)
    ]

    func testLabelsAreMovementFirstAndUnknownNamesPassThrough() {
        XCTAssertEqual(ExerciseDisplayName.label("Incline DB Press"), "Press, Incline DB")
        XCTAssertEqual(ExerciseDisplayName.label("Incline Dumbbell Press"), "Press, Incline DB", "Long spellings share the label")
        XCTAssertEqual(ExerciseDisplayName.label("Captain of Crush"), "Gripper, Captains of Crush")
        XCTAssertEqual(ExerciseDisplayName.label("Seated DB Shrugs"), "Shrug, Seated DB")
        XCTAssertEqual(ExerciseDisplayName.label("Leg Press"), "Leg Press")
        XCTAssertEqual(ExerciseDisplayName.label("My Custom Thing"), "My Custom Thing")
        XCTAssertEqual(exercise("Flat DB Press").displayName, "Press, Flat DB")
    }

    func testMergedDuplicatesShareOneLabelAndOnlyTheCanonicalRowIsPickable() {
        XCTAssertEqual(ExerciseDisplayName.label("Chest Supported Cable Row"), "Row, CS Cable")
        XCTAssertEqual(ExerciseDisplayName.label("Chest-Supported Cable Row"), "Row, CS Cable")
        XCTAssertEqual(ExerciseDisplayName.label("Leg Curl"), "Leg Curl, Lying")
        XCTAssertEqual(ExerciseDisplayName.label("Lying Leg Curl"), "Leg Curl, Lying")
        XCTAssertTrue(ExerciseDisplayName.isHiddenFromPickers("Chest Supported Cable Row"))
        XCTAssertFalse(ExerciseDisplayName.isHiddenFromPickers("Chest-Supported Cable Row"))
        XCTAssertTrue(ExerciseDisplayName.isHiddenFromPickers("Lying Leg Curl"))
        XCTAssertFalse(ExerciseDisplayName.isHiddenFromPickers("Leg Curl"))
        XCTAssertFalse(ExerciseDisplayName.isHiddenFromPickers("SA CS Cable Row"))
        XCTAssertFalse(ExerciseDisplayName.isHiddenFromPickers("Seated Leg Curl"))
    }

    func testEveryPickablePhoneCatalogLabelIsUnique() {
        let labels = phoneCatalog.filter { !ExerciseDisplayName.isHiddenFromPickers($0.0) }.map { ExerciseDisplayName.label($0.0) }
        XCTAssertEqual(Set(labels).count, labels.count, "Duplicate labels: \(Dictionary(grouping: labels, by: { $0 }).filter { $0.value.count > 1 }.keys)")
    }

    func testLabelingNeverChangesStoredNames() {
        let rows = phoneCatalog.map { exercise($0.0, $0.1) }
        _ = ExerciseDisplayName.sorted(rows)
        _ = ExercisePickerSections.groups(rows)
        XCTAssertEqual(rows.map(\.name), phoneCatalog.map(\.0))
        XCTAssertEqual(CompactExerciseName.resolve("Overhead SA Cable Extension", in: rows)?.name, "Overhead SA Cable Extension",
                       "Program lookups by stored name still resolve")
        XCTAssertTrue(GripperLoadPresentation.applies(exerciseId: nil, name: "Captain of Crush"))
    }

    func testSearchMatchesNewOldAndExpandedNames() {
        XCTAssertTrue(ExerciseDisplayName.matches("Incline DB Press", query: "press incline"))
        XCTAssertTrue(ExerciseDisplayName.matches("Incline DB Press", query: "Incline DB Press"))
        XCTAssertTrue(ExerciseDisplayName.matches("Incline DB Press", query: "dumbbell"))
        XCTAssertTrue(ExerciseDisplayName.matches("Captain of Crush", query: "gripper"))
        XCTAssertFalse(ExerciseDisplayName.matches("Incline DB Press", query: "curl"))
        XCTAssertTrue(ExerciseDisplayName.matches("Incline DB Press", query: "  "))
    }

    func testMovementAndVariant() {
        XCTAssertEqual(ExerciseDisplayName.movement("DB Preacher Curl"), "Curl")
        XCTAssertEqual(ExerciseDisplayName.variant("DB Preacher Curl"), "Preacher DB")
        XCTAssertEqual(ExerciseDisplayName.movement("Leg Press"), "Leg Press")
        XCTAssertEqual(ExerciseDisplayName.variant("Leg Press"), "Leg Press")
    }

    func testPickerGroupsAreAlphabeticalMuscleGroupsWithMovementsAndVariants() {
        let rows = phoneCatalog.map { exercise($0.0, $0.1) } + [exercise("Retired Press", .chest, active: false)]
        XCTAssertEqual(ExercisePickerSections.groups(rows).map(\.rawValue),
                       ["Back", "Biceps", "Calves", "Chest", "Forearms", "Glutes", "Hamstrings", "Quads", "Shoulders", "Triceps"])

        let chest = ExercisePickerSections.movements(rows, in: .chest)
        XCTAssertEqual(chest.map(\.name), ["Flye", "Press", "Press-Flye"])
        XCTAssertFalse(chest[0].exercises.contains { $0.name == "Cable Fly" }, "Unused Cable Fly is hidden from pickers")
        XCTAssertEqual(chest[1].exercises.map(\.name), ["Cambered Bar Bench Press", "Flat DB Press", "Incline DB Press", "Machine Chest Press"])
        XCTAssertNotNil(chest[2].single, "A one-variant movement is picked directly")

        let shoulders = ExercisePickerSections.movements(rows, in: .shoulders)
        XCTAssertEqual(shoulders.map(\.name), ["Lateral Raise", "Shrug"])
        XCTAssertTrue(shoulders[0].exercises.contains { $0.name == "Lying Cable Flye" })

        let total = ExercisePickerSections.groups(rows).flatMap { ExercisePickerSections.movements(rows, in: $0) }
            .reduce(0) { $0 + $1.exercises.count }
        XCTAssertEqual(total, phoneCatalog.count - 3,
                       "Every active exercise appears exactly once except the hidden Cable Fly and the two merged duplicates")
    }

    func testSearchSpansGroups() {
        let rows = phoneCatalog.map { exercise($0.0, $0.1) }
        XCTAssertEqual(Set(ExercisePickerSections.search(rows, query: "incline").map(\.displayName)), [
            "Curl, Incline DB", "Flye, Incline Cable", "Flye, Incline DB",
            "Lateral Raise, Incline Side-Lying DB", "Press, Incline DB", "Press-Flye, Incline DB"
        ])
    }

    func testMarksAnswersLeaveStoredDataUntouched() {
        XCTAssertEqual(ExerciseDisplayName.label("Leg Curl"), "Leg Curl, Lying")
        XCTAssertEqual(ExerciseDisplayName.label("Lying Leg Curl"), "Leg Curl, Lying")
        XCTAssertEqual(ExerciseDisplayName.label("Cable Fly"), "Flye, Cable", "History still labels the hidden row")
        let fly = exercise("Cable Fly"), press = exercise("Flat DB Press")
        XCTAssertTrue(fly.isActive)
        XCTAssertEqual(ExerciseSwapService.swapCandidates(exercises: [fly, press], selectedMuscle: .chest,
                                                         currentExerciseId: UUID()).map(\.name), ["Flat DB Press"])
        XCTAssertTrue(ExercisePickerSections.search([fly, press], query: "fly").isEmpty)
    }

    func testNewExerciseCannotReuseAnExistingLabel() {
        let existing = exercise("Flat DB Press")
        XCTAssertThrowsError(try ExerciseCatalogService.makeExercise(
            name: "Press, Flat DB", primaryMuscle: .chest, type: .compound, equipment: .dumbbell,
            existingExercises: [existing])) { error in
            XCTAssertEqual(error as? ExerciseCatalogError, .duplicateName("Press, Flat DB"))
        }
    }
}
