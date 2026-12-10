import Foundation

enum ExerciseSwapService {
    static func initialMuscleSelection(
        currentExercise: Exercise?,
        slotMuscle: MuscleGroup
    ) -> MuscleGroup {
        currentExercise?.primaryMuscle ?? slotMuscle
    }

    static func swapCandidates(
        exercises: [Exercise],
        selectedMuscle: MuscleGroup,
        currentExerciseId: UUID
    ) -> [Exercise] {
        exercises
            .filter {
                $0.isActive &&
                !ExerciseDisplayName.isHiddenFromPickers($0.name) &&
                $0.primaryMuscle == selectedMuscle &&
                $0.id != currentExerciseId
            }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }
}
