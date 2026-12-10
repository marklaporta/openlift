import Foundation

enum ExerciseCatalogError: LocalizedError, Equatable {
    case duplicateName(String)

    var errorDescription: String? {
        switch self {
        case .duplicateName(let name):
            return "An exercise named ‘\(name)’ already exists. Select the existing exercise instead."
        }
    }
}

/// Label aliases only; no movement equivalence or history consolidation.
enum CompactExerciseName {
    static func display(_ name: String) -> String {
        var result = name
        for (pattern, replacement) in [(#"\bDumbbell\b"#, "DB"), (#"\bSingle[- ]Arm\b"#, "SA"), (#"\bChest[- ]Supported\b"#, "CS")] {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: [.regularExpression, .caseInsensitive])
        }
        return result
    }

    static func expanded(_ name: String) -> String {
        var result = display(name).lowercased()
        for (pattern, replacement) in [(#"\bdb\b"#, "dumbbell"), (#"\bsa\b"#, "single-arm"), (#"\bcs\b"#, "chest-supported")] {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return result
    }

    static func key(_ name: String) -> String {
        expanded(name).filter { $0.isLetter || $0.isNumber }
    }

    static func resolve(_ name: String, in exercises: [Exercise]) -> Exercise? {
        let exact = exercises.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        if !exact.isEmpty { return exact.count == 1 ? exact[0] : nil }
        let matches = exercises.filter { key($0.name) == key(name) }
        return matches.count == 1 ? matches[0] : nil
    }

    @discardableResult
    static func normalize(_ exercises: [Exercise]) -> Bool {
        let groups = Dictionary(grouping: exercises, by: { key($0.name) })
        var changed = false
        for exercise in exercises where groups[key(exercise.name)]?.count == 1 {
            let name = display(exercise.name)
            if exercise.name != name { exercise.name = name; changed = true }
        }
        // Existing ambiguous identities keep their distinct labels. A naming
        // correction must not choose which movement owns a shared short name.
        return changed
    }
}

enum ExerciseCatalogService {
    static func makeExercise(
        name: String,
        primaryMuscle: MuscleGroup,
        type: ExerciseType,
        equipment: EquipmentType,
        existingExercises: [Exercise]
    ) throws -> Exercise {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedName = normalizedExerciseName(trimmedName)

        if CSDBRowIdentity.resolve(id: nil, name: trimmedName, exercises: existingExercises) != nil {
            throw ExerciseCatalogError.duplicateName(CSDBRowIdentity.name)
        }
        if existingExercises.contains(where: { normalizedExerciseName($0.name) == normalizedName }) {
            throw ExerciseCatalogError.duplicateName(trimmedName)
        }
        // A new name must not reproduce an existing exercise's display label,
        // or the pickers would show two rows with the same text.
        if let existing = existingExercises.first(where: {
            $0.isActive && normalizedExerciseName($0.displayName) == normalizedName
        }) {
            throw ExerciseCatalogError.duplicateName(existing.displayName)
        }

        let exercise = Exercise(
            name: trimmedName,
            primaryMuscle: primaryMuscle,
            type: type,
            equipment: equipment
        )
        try exercise.validate()
        return exercise
    }

    static func normalizedExerciseName(_ name: String) -> String {
        CompactExerciseName.display(name)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

/// User-confirmed equivalents. Old catalog rows remain inactive so frozen
/// exports, occurrences, profiles and set IDs retain their original evidence.
enum CSDBRowIdentity {
    static let canonicalID = UUID(uuidString: "3122AC62-0E70-467F-AFA8-B890D6B334D1")!
    static let legacyIDs: Set<UUID> = [
        UUID(uuidString: "45F7D9A2-52D5-4172-ACE7-78AEB5BF2C6F")!,
        UUID(uuidString: "7C799565-C77C-4332-B5C8-F70EC9BC6B49")!
    ]
    static let name = "CS DB Row"
    static let marker = "exercise-consolidation-cs-db-row-2026-09-17"
    static let names = ["CS DB Row", "Helms Row", "Chest Supported Row", "CS Row", "Chest-Supported Dumbbell Row", "CS Dumbbell Row", "Chest Supported DB Row"]

    static func matches(_ name: String) -> Bool {
        let key = name.lowercased().filter { $0.isLetter || $0.isNumber }
        return names.contains { $0.lowercased().filter { $0.isLetter || $0.isNumber } == key }
    }

    static func canonical(in exercises: [Exercise]) -> Exercise? {
        // The short label alone is not evidence of the explicit consolidation.
        let legacy = exercises.filter { legacyIDs.contains($0.id) }
        guard Set(legacy.map(\.id)) == legacyIDs, legacy.allSatisfy({ !$0.isActive }) else { return nil }
        return exercises.first { $0.id == canonicalID && $0.name == name && $0.isActive }
    }

    static func resolve(id: UUID?, name: String?, exercises: [Exercise]) -> Exercise? {
        guard let canonical = canonical(in: exercises),
              id == canonicalID || id.map(legacyIDs.contains) == true || name.map(matches) == true else { return nil }
        return canonical
    }

    static func historicalIDs(for id: UUID, exercises: [Exercise]) -> Set<UUID> {
        guard canonical(in: exercises) != nil, id == canonicalID || legacyIDs.contains(id) else { return [id] }
        return legacyIDs.union([canonicalID])
    }
}

extension CSDBRowIdentity {
    /// Per-exercise history sheets keep each original identity/occurrence's
    /// rows and resistance profile separate while sharing the canonical title.
    static func historyEfforts(for exerciseID: UUID, exercises: [Exercise], sessions: [Session],
        entries: [SetEntry], adaptiveSessions: [AdaptiveWorkoutSession], adaptiveEntries: [AdaptiveSetEntry],
        profiles: [ExerciseResistanceProfile]
    ) -> [ExerciseEffort]? {
        guard resolve(id: exerciseID, name: nil, exercises: exercises) != nil else { return nil }
        let ids = historicalIDs(for: exerciseID, exercises: exercises)
        var result: [ExerciseEffort] = []
        // Filter once and group by session rather than rescanning every row per session.
        let fixedRows = Dictionary(grouping: entries.filter { ids.contains($0.exerciseId) && $0.isLocked && $0.reps > 0 }, by: \.sessionId)
        let adaptiveRows = Dictionary(grouping: adaptiveEntries.filter { ids.contains($0.exerciseId) && $0.isLocked && $0.reps > 0 }, by: \.adaptiveSessionId)
        for session in sessions where session.status == .completed || session.finishedAt != nil || session.exportStatus == .success {
            let groups = Dictionary(grouping: fixedRows[session.id] ?? [], by: \.exerciseId)
            for (id, rows) in groups {
                result.append(ExerciseEffort(id: "\(session.id.uuidString)|\(id.uuidString)",
                    date: session.finishedAt ?? session.createdAt, cycleName: session.cycleNameSnapshot ?? "Rotation",
                    dayLabel: session.dayLabelSnapshot ?? "Workout",
                    resistanceProfile: profiles.first { $0.sessionId == session.id && $0.exerciseId == id }.flatMap(ResistanceProfileService.value),
                    sets: rows.sorted { $0.setIndex < $1.setIndex }.map { ExerciseEffortSet(setIndex: $0.setIndex, weight: $0.weight, reps: $0.reps) }))
            }
        }
        for session in adaptiveSessions where session.status == .completed {
            let groups = Dictionary(grouping: adaptiveRows[session.id] ?? [], by: \.occurrenceId)
            for (occurrenceID, rows) in groups {
                guard let id = rows.first?.exerciseId else { continue }
                result.append(ExerciseEffort(id: "\(session.id.uuidString)|\(occurrenceID.uuidString)",
                    date: session.finishedAt ?? session.createdAt, cycleName: "Adaptive Floating", dayLabel: "Workout",
                    resistanceProfile: profiles.first { $0.sessionId == session.id && $0.exerciseId == id && $0.occurrenceId == occurrenceID }.flatMap(ResistanceProfileService.value),
                    sets: rows.sorted { $0.setIndex < $1.setIndex }.map { ExerciseEffortSet(setIndex: $0.setIndex, weight: $0.weight, reps: $0.reps) }))
            }
        }
        return result.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }
}

/// Movement-first display labels ("Press, Incline DB"). Display only: the
/// stored `Exercise.name` remains the identity key used by bundled programs,
/// catalog seeding, gripper detection, exports and recovery imports, so it is
/// never rewritten. Snapshot names resolve the same way, so completed history
/// shows the same label as the live catalog.
enum ExerciseDisplayName {
    /// Exact stored spellings that share a lookup key with another exercise
    /// but are distinct catalog rows. They keep distinct labels.
    private static let exact: [String: String] = [
        "Chest Supported Cable Row": "Row, CS Cable",
        "Chest-Supported Cable Row": "Row, CS Cable (2)"
    ]

    /// Unused catalog rows Mark asked to drop from the pickers (Dec 10 2026).
    /// Display-only: the row stays in the catalog and in any history.
    private static let hiddenFromPickers: Set<String> = [CompactExerciseName.key("Cable Fly")]

    static func isHiddenFromPickers(_ storedName: String) -> Bool {
        hiddenFromPickers.contains(CompactExerciseName.key(storedName))
    }

    private static let labels: [String: String] = Dictionary(uniqueKeysWithValues: [
        // Back
        ("Assisted Pull-Up", "Pull-Up, Assisted"),
        ("Lat Prayer", "Pulldown, Lat Prayer (Straight-Arm)"),
        ("Lat Pulldown", "Pulldown, Lat"),
        ("SA Lat Pulldown", "Pulldown, SA Lat"),
        ("Cable Lat Pullover", "Pullover, Cable"),
        ("DB Lat Pullover", "Pullover, DB"),
        ("Cable Row", "Row, Cable"),
        ("CS DB Row", "Row, CS DB"),
        ("SA Cable Row", "Row, SA Cable"),
        ("SA CS Cable Row", "Row, SA CS Cable"),
        ("SA DB Row", "Row, SA DB"),
        ("Standing Cable Row", "Row, Standing Cable"),
        // Biceps
        ("Bayesian Curl", "Curl, Bayesian Cable"),
        ("Cable Curl", "Curl, Cable"),
        ("EZ Cable Curl", "Curl, Cable EZ Bar"),
        ("DB Curl", "Curl, DB"),
        ("EZ Bar Curl", "Curl, EZ Bar"),
        ("Seated DB Hammer Curl", "Curl, Hammer Seated DB"),
        ("Incline Curl", "Curl, Incline DB"),
        ("Cable Preacher Curl", "Curl, Preacher Cable"),
        ("DB Preacher Curl", "Curl, Preacher DB"),
        // Calves
        ("Stair Calves", "Calf Raise, Stair"),
        ("Standing Calf Raise", "Calf Raise, Standing Machine"),
        // Chest
        ("Cable Fly", "Flye, Cable"),
        ("Flat Cable Flye", "Flye, Flat Cable"),
        ("Flat DB Flye", "Flye, Flat DB"),
        ("Incline Cable Flye", "Flye, Incline Cable"),
        ("Incline DB Flye", "Flye, Incline DB"),
        ("Seated Cable Flye", "Flye, Seated Cable"),
        ("Cambered Bar Bench Press", "Press, Cambered Bar Bench"),
        ("Flat DB Press", "Press, Flat DB"),
        ("Incline DB Press", "Press, Incline DB"),
        ("Machine Chest Press", "Press, Machine"),
        ("Incline Press-Flye", "Press-Flye, Incline DB"),
        // Forearms
        ("Reverse Curl", "Curl, Reverse EZ Bar"),
        ("Captain of Crush", "Gripper, Captains of Crush"),
        ("Bench-Supported Cable Wrist Curl (Supinated)", "Wrist Curl, Cable"),
        ("Bench-Supported Wrist Curl", "Wrist Curl, DB"),
        ("Bench-Supported Cable Wrist Extension (Pronated)", "Wrist Extension, Cable"),
        // Glutes
        ("Hip Thrust", "Hip Thrust, Barbell"),
        ("Front Foot Elevated Split Squat", "Split Squat, Front-Foot-Elevated"),
        // Hamstrings
        ("Romanian Deadlift", "Deadlift, Romanian"),
        ("Stiff-Leg Deadlift", "Deadlift, Stiff-Leg"),
        ("Rhino Harness SLDL", "Deadlift, Stiff-Leg Rhino Harness"),
        // Mark confirmed "Leg Curl" is the lying (prone) curl he logs.
        ("Leg Curl", "Leg Curl, Lying"),
        ("Lying Leg Curl", "Leg Curl, Lying (2)"),
        ("Seated Leg Curl", "Leg Curl, Seated"),
        // Quads
        ("Bulgarian Split Squat", "Split Squat, Bulgarian"),
        ("Back Squat", "Squat, Back"),
        ("Belt Squat", "Squat, Belt"),
        ("Hack Squat", "Squat, Hack"),
        ("Pendulum Squat", "Squat, Pendulum"),
        ("Safety Bar Squat", "Squat, Safety Bar"),
        ("Sumo Belt Squat", "Squat, Sumo Belt"),
        // Side delts
        ("Arnold Lateral Raise", "Lateral Raise, Arnold DB"),
        ("Cable Lateral Raise", "Lateral Raise, Cable"),
        ("Cable Crossover Lateral Raise", "Lateral Raise, Cable Crossover"),
        ("DB Lateral Raise", "Lateral Raise, DB"),
        ("Incline Side-Lying DB Lateral Raise", "Lateral Raise, Incline Side-Lying DB"),
        ("Lying Cable Flye", "Lateral Raise, Lying Cable"),
        ("Machine Lateral Raise", "Lateral Raise, Machine"),
        ("Super ROM DB Lateral Raise", "Lateral Raise, Super ROM DB"),
        // Traps
        ("Seated DB Shrugs", "Shrug, Seated DB"),
        // Triceps
        ("Assisted Dips", "Dip, Assisted"),
        ("Overhead Cable Extension", "Overhead Extension, Cable"),
        ("Overhead DB Extension", "Overhead Extension, DB"),
        ("Overhead EZ Bar Extension", "Overhead Extension, EZ Bar"),
        ("Overhead SA Cable Extension", "Overhead Extension, SA Cable"),
        ("Cable Pushdown", "Pushdown, Cable"),
        ("DB Skullcrusher", "Skull Crusher, DB"),
        ("Skull Crusher", "Skull Crusher, EZ Bar")
    ].map { (CompactExerciseName.key($0.0), $0.1) })

    /// The label to show for a stored or snapshot exercise name. Names with
    /// no mapping (user-created exercises) are shown exactly as stored.
    static func label(_ storedName: String) -> String {
        let trimmed = storedName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let label = exact[trimmed] { return label }
        if exact.keys.contains(where: { CompactExerciseName.key($0) == CompactExerciseName.key(trimmed) }) {
            return storedName
        }
        return labels[CompactExerciseName.key(trimmed)] ?? storedName
    }

    /// Search matches the label, the stored name and expanded abbreviations,
    /// so "incline", "dumbbell row" and old names all keep working.
    static func matches(_ storedName: String, query: String) -> Bool {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return true }
        let haystack = [label(storedName), storedName, CompactExerciseName.expanded(storedName),
                        CompactExerciseName.expanded(label(storedName))]
            .joined(separator: " ").lowercased()
        return terms.allSatisfy { term in
            haystack.contains(term) || haystack.contains(CompactExerciseName.expanded(term))
        }
    }

    /// The movement a label starts with ("Press" for "Press, Incline DB").
    /// A label with no comma is its own movement.
    static func movement(_ storedName: String) -> String {
        let label = label(storedName)
        guard let comma = label.range(of: ", ") else { return label }
        return String(label[..<comma.lowerBound])
    }

    /// The variant part of a label ("Incline DB"); the whole label when the
    /// exercise has no variant.
    static func variant(_ storedName: String) -> String {
        let label = label(storedName)
        guard let comma = label.range(of: ", ") else { return label }
        return String(label[comma.upperBound...])
    }

    static func sorted(_ exercises: [Exercise]) -> [Exercise] {
        exercises.sorted {
            let order = label($0.name).localizedStandardCompare(label($1.name))
            return order == .orderedSame
                ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                : order == .orderedAscending
        }
    }
}

extension Exercise {
    /// Movement-first label for display. Use `name` for every lookup.
    var displayName: String { ExerciseDisplayName.label(name) }
}
