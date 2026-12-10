import SwiftData
import XCTest
@testable import OpenLift

/// Ad hoc workouts saved with the wrong date (the Log tab once stamped them
/// with the app's launch time) can be moved to the day they were done.
@MainActor
final class AdHocSessionDateServiceTests: XCTestCase {
    private let wrong = Date(timeIntervalSince1970: 1_796_177_477)   // 2026-12-02T02:11:17Z
    private var right: Date { wrong.addingTimeInterval(2 * 86_400 - 863) }
    private var now: Date { right.addingTimeInterval(3_600) }

    private func makeContext() -> ModelContext {
        let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)
        return ModelContext.forTest(OpenLiftModelContainerFactory.makeInMemory(schema: schema))
    }

    private func makeEnvironment() throws -> (SessionExportService.ExportEnvironment, URL) {
        let documents = FileManager.default.temporaryDirectory
            .appendingPathComponent("AdHocDate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: documents) }
        let environment = SessionExportService.ExportEnvironment(
            containerIdentifier: nil, iCloudContainerURL: nil, localDocumentsURL: documents,
            coordinatedWrite: { data, url in try data.write(to: url, options: .atomic) },
            ubiquityMetadata: { _ in .init(
                isUbiquitousItem: false, isUploaded: false, isUploading: false,
                uploadingErrorDescription: nil
            ) }
        )
        return (environment, documents.appendingPathComponent("OpenLift/exports", isDirectory: true))
    }

    @discardableResult
    private func insertAdHoc(
        in context: ModelContext, dayLabel: String = "Off-Schedule"
    ) throws -> (Session, Exercise) {
        let exercise = Exercise(name: "Lat Pulldown", primaryMuscle: .back, type: .compound, equipment: .cable)
        let session = Session(
            cycleInstanceId: UUID(), cycleDayIndex: 2, cycleNameSnapshot: "Off-Schedule",
            dayLabelSnapshot: dayLabel, createdAt: wrong.addingTimeInterval(-60), finishedAt: wrong,
            status: .completed, exportStatus: .pending
        )
        context.insert(exercise)
        context.insert(session)
        context.insert(SetEntry(sessionId: session.id, exerciseId: exercise.id, setIndex: 1,
                                weight: 140, reps: 6, isLocked: true))
        context.insert(ExerciseResistanceProfile(
            workoutKind: .adHoc, sessionId: session.id, exerciseId: exercise.id,
            resistanceSource: .weightStack, frozenAt: wrong, createdAt: wrong, updatedAt: wrong
        ))
        context.insert(AdHocExerciseFeedback(
            sessionId: session.id, exerciseId: exercise.id, rating: .justRight, createdAt: wrong
        ))
        try context.save()
        return (session, exercise)
    }

    func testCorrectionMovesTheSessionAndTheRowsWrittenWithIt() throws {
        let context = makeContext()
        let (session, _) = try insertAdHoc(in: context)

        XCTAssertTrue(try AdHocSessionDateService.correctDate(
            sessionId: session.id, to: right, now: now, modelContext: context
        ))

        XCTAssertEqual(session.finishedAt, right)
        XCTAssertEqual(session.createdAt, right.addingTimeInterval(-60))
        XCTAssertEqual(session.exportStatus, .pending)
        let profile = try XCTUnwrap(context.fetch(FetchDescriptor<ExerciseResistanceProfile>()).first)
        XCTAssertEqual([profile.frozenAt, profile.createdAt, profile.updatedAt], [right, right, right])
        XCTAssertEqual(try context.fetch(FetchDescriptor<AdHocExerciseFeedback>()).first?.createdAt, right)
        let set = try XCTUnwrap(context.fetch(FetchDescriptor<SetEntry>()).first)
        XCTAssertEqual([set.weight, Double(set.reps)], [140, 6])
    }

    func testALaterProfileEditKeepsItsOwnTime() throws {
        let context = makeContext()
        let (session, _) = try insertAdHoc(in: context)
        let profile = try XCTUnwrap(context.fetch(FetchDescriptor<ExerciseResistanceProfile>()).first)
        let edited = wrong.addingTimeInterval(5_000)
        profile.updatedAt = edited
        try context.save()

        try AdHocSessionDateService.correctDate(
            sessionId: session.id, to: right, now: now, modelContext: context
        )

        XCTAssertEqual(profile.updatedAt, edited)
        XCTAssertEqual(profile.frozenAt, right)
    }

    func testProgramWorkoutsFutureDatesAndMissingSessionsAreRefused() throws {
        let context = makeContext()
        let (program, _) = try insertAdHoc(in: context, dayLabel: "Push A")
        XCTAssertThrowsError(try AdHocSessionDateService.correctDate(
            sessionId: program.id, to: right, now: now, modelContext: context
        )) { XCTAssertEqual($0 as? AdHocSessionDateService.CorrectionError, .notAdHoc) }
        XCTAssertEqual(program.finishedAt, wrong)

        let (adHoc, _) = try insertAdHoc(in: context)
        XCTAssertThrowsError(try AdHocSessionDateService.correctDate(
            sessionId: adHoc.id, to: now.addingTimeInterval(86_400), now: now, modelContext: context
        )) { XCTAssertEqual($0 as? AdHocSessionDateService.CorrectionError, .futureDate) }
        XCTAssertEqual(adHoc.finishedAt, wrong)

        XCTAssertThrowsError(try AdHocSessionDateService.correctDate(
            sessionId: UUID(), to: right, now: now, modelContext: context
        )) { XCTAssertEqual($0 as? AdHocSessionDateService.CorrectionError, .sessionMissing) }
        XCTAssertFalse(try AdHocSessionDateService.correctDate(
            sessionId: adHoc.id, to: wrong, now: now, modelContext: context
        ))
    }

    func testReExportRewritesTheOneFileWithTheCorrectedDate() throws {
        let context = makeContext()
        let (session, _) = try insertAdHoc(in: context)
        let (environment, exports) = try makeEnvironment()
        _ = try? SessionExportService.retryCompletedSessionExport(
            sessionId: session.id, modelContext: context, environment: environment
        )
        let before = try FileManager.default.contentsOfDirectory(atPath: exports.path)
        XCTAssertEqual(before.count, 1)
        let original = try XCTUnwrap(SessionExportService.decodeExportPayload(
            data: try Data(contentsOf: exports.appendingPathComponent(before[0]))
        ))
        XCTAssertEqual(SessionExportService.parseExportDate(original.date), wrong)

        try AdHocSessionDateService.correctDate(
            sessionId: session.id, to: right, now: now, modelContext: context
        )
        _ = try? SessionExportService.retryCompletedSessionExport(
            sessionId: session.id, modelContext: context, environment: environment
        )

        // One file per session: recovery must never find a copy with the old date.
        let after = try FileManager.default.contentsOfDirectory(atPath: exports.path)
        XCTAssertEqual(after, before)
        let corrected = try XCTUnwrap(SessionExportService.decodeExportPayload(
            data: try Data(contentsOf: exports.appendingPathComponent(after[0]))
        ))
        XCTAssertEqual(corrected.session_id, session.id.uuidString)
        XCTAssertEqual(SessionExportService.parseExportDate(corrected.date), right)
        XCTAssertEqual(corrected.exercises.first?.sets.first?.reps, 6)
    }
}
