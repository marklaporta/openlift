import Foundation
import SwiftData

/// Corrects the date of a completed ad hoc ("Off-Schedule") workout.
///
/// Ad hoc workouts are dated by hand or by the clock at save time, so the date
/// can be wrong without any other evidence being wrong. Program workouts are
/// excluded: their dates order rotation and occurrence evidence.
enum AdHocSessionDateService {
    enum CorrectionError: LocalizedError, Equatable {
        case sessionMissing
        case notAdHoc
        case futureDate

        var errorDescription: String? {
            switch self {
            case .sessionMissing: return "This workout is no longer in History."
            case .notAdHoc: return "Only Off-Schedule workouts can have their date corrected."
            case .futureDate: return "A workout cannot be dated in the future."
            }
        }
    }

    static func canCorrect(_ session: Session) -> Bool {
        session.status == .completed && session.dayLabelSnapshot == "Off-Schedule"
    }

    /// Moves the session, and the rows written with it at log time, to `newDate`.
    /// Rows stamped later (for example a resistance-profile correction) keep
    /// their own time. The session is left pending export; the caller re-exports.
    /// Returns false when the date is already `newDate`.
    @discardableResult
    static func correctDate(
        sessionId: UUID,
        to newDate: Date,
        now: Date = .now,
        modelContext: ModelContext
    ) throws -> Bool {
        guard let session = try modelContext.fetch(FetchDescriptor<Session>())
            .first(where: { $0.id == sessionId }) else { throw CorrectionError.sessionMissing }
        guard canCorrect(session) else { throw CorrectionError.notAdHoc }
        guard newDate <= now.addingTimeInterval(60) else { throw CorrectionError.futureDate }

        let oldDate = session.finishedAt ?? session.createdAt
        guard oldDate != newDate else { return false }
        let duration = max(0, oldDate.timeIntervalSince(session.createdAt))

        for profile in try modelContext.fetch(FetchDescriptor<ExerciseResistanceProfile>())
        where profile.sessionId == sessionId && profile.workoutKind == .adHoc {
            if profile.frozenAt == oldDate { profile.frozenAt = newDate }
            if profile.createdAt == oldDate { profile.createdAt = newDate }
            if profile.updatedAt == oldDate { profile.updatedAt = newDate }
        }
        for feedback in try modelContext.fetch(FetchDescriptor<AdHocExerciseFeedback>())
        where feedback.sessionId == sessionId && feedback.createdAt == oldDate {
            feedback.createdAt = newDate
        }
        session.createdAt = newDate.addingTimeInterval(-duration)
        session.finishedAt = newDate
        session.exportStatus = .pending
        try session.validate()
        try modelContext.save()
        return true
    }
}
