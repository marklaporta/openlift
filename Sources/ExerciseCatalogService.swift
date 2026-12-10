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

        if let canonical = ExerciseConsolidation.resolve(id: nil, name: trimmedName, exercises: existingExercises) {
            throw ExerciseCatalogError.duplicateName(canonical.name)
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
/// A group takes effect only once its explicit consolidation has run: every
/// legacy row is present and inactive and the canonical row is active.
struct ExerciseConsolidation: Equatable, Sendable {
    let canonicalID: UUID
    let legacyIDs: Set<UUID>
    /// The canonical row's stored name (an identity key; never a label).
    let name: String
    let marker: String
    /// Name-only evidence (old exports, published cycles) for this movement.
    let names: [String]
    /// False when consolidation changed equipment, so a stored cable
    /// profile on a legacy row is never comparable with the canonical row.
    let profilesCarryOver: Bool

    var ids: Set<UUID> { legacyIDs.union([canonicalID]) }

    func contains(_ id: UUID) -> Bool { id == canonicalID || legacyIDs.contains(id) }

    func matches(_ name: String) -> Bool {
        let key = Self.key(name)
        return names.contains { Self.key($0) == key }
    }

    func canonical(in exercises: [Exercise]) -> Exercise? {
        // The short label alone is not evidence of the explicit consolidation.
        let legacy = exercises.filter { legacyIDs.contains($0.id) }
        guard Set(legacy.map(\.id)) == legacyIDs, legacy.allSatisfy({ !$0.isActive }) else { return nil }
        return exercises.first { $0.id == canonicalID && $0.name == name && $0.isActive }
    }

    func resolve(id: UUID?, name: String?, exercises: [Exercise]) -> Exercise? {
        guard let canonical = canonical(in: exercises),
              id.map(contains) == true || name.map(matches) == true else { return nil }
        return canonical
    }

    func historicalIDs(for id: UUID, exercises: [Exercise]) -> Set<UUID> {
        guard contains(id), canonical(in: exercises) != nil else { return [id] }
        return ids
    }

    private static func key(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

extension ExerciseConsolidation {
    static let csDBRow = ExerciseConsolidation(
        canonicalID: UUID(uuidString: "3122AC62-0E70-467F-AFA8-B890D6B334D1")!,
        legacyIDs: [UUID(uuidString: "45F7D9A2-52D5-4172-ACE7-78AEB5BF2C6F")!,
                    UUID(uuidString: "7C799565-C77C-4332-B5C8-F70EC9BC6B49")!],
        name: "CS DB Row",
        marker: "exercise-consolidation-cs-db-row-2026-09-17",
        names: ["CS DB Row", "Helms Row", "Chest Supported Row", "CS Row", "Chest-Supported Dumbbell Row", "CS Dumbbell Row", "Chest Supported DB Row"],
        profilesCarryOver: false)

    /// Mark entered the chest-supported cable row twice by mistake (Dec 10 2026).
    static let csCableRow = ExerciseConsolidation(
        canonicalID: UUID(uuidString: "921ADA85-9DED-412E-B74B-DF4CB6661284")!,
        legacyIDs: [UUID(uuidString: "87A21249-FE4B-4C3E-8F5B-E02944C57263")!],
        name: "Chest-Supported Cable Row",
        marker: "exercise-consolidation-cs-cable-row-2026-12-10",
        names: ["Chest-Supported Cable Row", "Chest Supported Cable Row", "CS Cable Row"],
        profilesCarryOver: true)

    /// "Leg Curl" and "Lying Leg Curl" are both Mark's prone lying curl (Dec 10 2026).
    static let lyingLegCurl = ExerciseConsolidation(
        canonicalID: UUID(uuidString: "30C9B46E-72CE-48BE-B5FF-021191CC05DD")!,
        legacyIDs: [UUID(uuidString: "82968C47-48C4-45FD-99B0-9E4582695298")!],
        name: "Leg Curl",
        marker: "exercise-consolidation-lying-leg-curl-2026-12-10",
        names: ["Leg Curl", "Lying Leg Curl"],
        profilesCarryOver: true)

    static let all: [ExerciseConsolidation] = [.csDBRow, .csCableRow, .lyingLegCurl]

    /// The groups added together by the Dec 10 2026 duplicate-exercise merge.
    static let duplicateMerge2026_12_10: [ExerciseConsolidation] = [.csCableRow, .lyingLegCurl]

    static func group(containing id: UUID) -> ExerciseConsolidation? {
        all.first { $0.contains(id) }
    }

    /// Groups whose explicit consolidation has run in this catalog.
    static func applied(in exercises: [Exercise]) -> [ExerciseConsolidation] {
        all.filter { $0.canonical(in: exercises) != nil }
    }

    static func resolve(id: UUID?, name: String?, exercises: [Exercise]) -> Exercise? {
        for group in all {
            if let canonical = group.resolve(id: id, name: name, exercises: exercises) { return canonical }
        }
        return nil
    }

    static func historicalIDs(for id: UUID, exercises: [Exercise]) -> Set<UUID> {
        group(containing: id)?.historicalIDs(for: id, exercises: exercises) ?? [id]
    }
}

/// The first consolidation (Sep 2026). Kept as a name for code and tests
/// that are specific to the CS DB Row revision and recovery repair.
enum CSDBRowIdentity {
    static let group = ExerciseConsolidation.csDBRow
    static let canonicalID = group.canonicalID
    static let legacyIDs = group.legacyIDs
    static let name = group.name
    static let marker = group.marker
    static let names = group.names

    static func matches(_ name: String) -> Bool { group.matches(name) }
    static func canonical(in exercises: [Exercise]) -> Exercise? { group.canonical(in: exercises) }
    static func resolve(id: UUID?, name: String?, exercises: [Exercise]) -> Exercise? {
        group.resolve(id: id, name: name, exercises: exercises)
    }
    static func historicalIDs(for id: UUID, exercises: [Exercise]) -> Set<UUID> {
        group.historicalIDs(for: id, exercises: exercises)
    }
}

extension CSDBRowIdentity {
    static func historyEfforts(for exerciseID: UUID, exercises: [Exercise], sessions: [Session],
        entries: [SetEntry], adaptiveSessions: [AdaptiveWorkoutSession], adaptiveEntries: [AdaptiveSetEntry],
        profiles: [ExerciseResistanceProfile]
    ) -> [ExerciseEffort]? {
        guard group.contains(exerciseID) else { return nil }
        return ExerciseConsolidation.historyEfforts(for: exerciseID, exercises: exercises, sessions: sessions,
            entries: entries, adaptiveSessions: adaptiveSessions, adaptiveEntries: adaptiveEntries, profiles: profiles)
    }
}

extension ExerciseConsolidation {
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
    /// Unused catalog rows Mark asked to drop from the pickers (Dec 10 2026),
    /// plus the duplicate rows merged into one exercise that day (they go
    /// inactive once the merge runs; until then only the canonical row is
    /// offered). Display-only: the row stays in the catalog and in any history.
    private static let hiddenFromPickers: Set<String> = [CompactExerciseName.key("Cable Fly"),
                                                         CompactExerciseName.key("Lying Leg Curl")]
    /// Exact spellings for rows that share a lookup key with a kept row.
    private static let hiddenExactNames: Set<String> = ["Chest Supported Cable Row"]

    static func isHiddenFromPickers(_ storedName: String) -> Bool {
        hiddenExactNames.contains(storedName.trimmingCharacters(in: .whitespacesAndNewlines))
            || hiddenFromPickers.contains(CompactExerciseName.key(storedName))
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
        // "Chest Supported Cable Row" shares this key: one merged exercise.
        ("Chest-Supported Cable Row", "Row, CS Cable"),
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
        // Mark confirmed "Leg Curl" is the lying (prone) curl he logs; the
        // two rows are one merged exercise.
        ("Leg Curl", "Leg Curl, Lying"),
        ("Lying Leg Curl", "Leg Curl, Lying"),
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
        labels[CompactExerciseName.key(storedName)] ?? storedName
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
