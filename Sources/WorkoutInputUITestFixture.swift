import Foundation
import SwiftData

@MainActor
enum WorkoutInputUITestFixture {
    static func seed(in context: ModelContext) throws {
        let exercises = try BootstrapDataService.ensureExerciseCatalog(modelContext: context)
        let template = try BootstrapDataService.ensureDefaultStarterTemplateIfNeeded(
            modelContext: context, existingTemplates: [], exercises: exercises)!
        let exercise = exercises.first { $0.name == "Flat DB Press" }!
        let cycle = ActiveCycleInstance(templateId: template.id, currentDayIndex: 0)
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: .now)!
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0,
            cycleNameSnapshot: template.name, dayLabelSnapshot: "Upper A", createdAt: yesterday,
            finishedAt: yesterday, status: .completed)
        context.insert(cycle); context.insert(session)
        for index in 1...3 {
            context.insert(SetEntry(sessionId: session.id, exerciseId: exercise.id,
                setIndex: index, weight: 45, reps: 9, isLocked: true))
        }
        if ProcessInfo.processInfo.environment["OPENLIFT_INPUT_EXISTING_DRAFT_UI"] == "1" {
            let draft = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0)
            context.insert(draft)
            context.insert(SetEntry(sessionId: draft.id, exerciseId: exercise.id, setIndex: 1, weight: 47.5, reps: 11))
        }
        try context.save()
    }
}
