import SwiftData
import XCTest
@testable import OpenLift

private let minute: TimeInterval = 60
private let hour: TimeInterval = 60 * 60

private enum IntegrationFakeError: Error, LocalizedError {
    case injectedSaveFailure

    var errorDescription: String? { "Injected fake store failure" }
}

/// In-memory stand-in for HealthKit. Named so it does not clash with the writer
/// tests' private FakeWorkoutStore.
private final class IntegrationFakeWorkoutStore: WorkoutStore, @unchecked Sendable {
    var isHealthDataAvailable = true
    var isSharingAuthorized = true
    var existingExternalIDs: Set<String> = []
    var failingExternalIDs: Set<String> = []
    private(set) var savedDrafts: [StrengthWorkoutDraft] = []
    private(set) var authorizationRequests = 0

    func requestAuthorization() async throws {
        authorizationRequests += 1
    }

    func containsWorkout(withExternalID externalID: String) async throws -> Bool {
        existingExternalIDs.contains(externalID) || savedDrafts.contains { $0.externalID == externalID }
    }

    func saveStrengthWorkout(_ draft: StrengthWorkoutDraft) async throws {
        if failingExternalIDs.contains(draft.externalID) {
            throw IntegrationFakeError.injectedSaveFailure
        }
        savedDrafts.append(draft)
    }
}

@MainActor
final class AppleHealthIntegrationTests: XCTestCase {
    private enum InjectedFailure: Error { case save }

    private struct FixedFixture {
        let session: Session
        let cycle: ActiveCycleInstance
        let template: CycleTemplate
    }

    private struct AdaptiveFixture {
        let plan: GeneratedWorkoutPlan
        let session: AdaptiveWorkoutSession
        let entries: [AdaptiveSetEntry]
    }

    private var now: Date!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var store: IntegrationFakeWorkoutStore!
    private var writer: HealthKitWorkoutWriter!
    private var sync: AppleHealthSync!
    private var previousShared: AppleHealthSync!

    override func setUp() async throws {
        try await super.setUp()
        // Whole seconds keep every Date comparison exact.
        let fixedNow = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        now = fixedNow
        let name = "AppleHealthIntegrationTests.\(UUID().uuidString)"
        suiteName = name
        defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let fake = IntegrationFakeWorkoutStore()
        store = fake
        let healthWriter = HealthKitWorkoutWriter(store: fake, now: { fixedNow })
        writer = healthWriter
        sync = AppleHealthSync(
            settings: AppleHealthSettings(defaults: defaults),
            writer: healthWriter,
            isHealthAvailable: { true },
            now: { fixedNow }
        )
        previousShared = AppleHealthSync.shared
        AppleHealthSync.shared = sync
    }

    override func tearDown() async throws {
        if let sync {
            _ = await sync.drainPendingLiveSaves()
        }
        if let previousShared {
            AppleHealthSync.shared = previousShared
        }
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        sync = nil
        writer = nil
        store = nil
        defaults = nil
        suiteName = nil
        previousShared = nil
        now = nil
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private func context() -> ModelContext {
        let container = OpenLiftModelContainerFactory.makeInMemory(
            schema: Schema(versionedSchema: OpenLiftSchemaV16.self)
        )
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    private func fixedFixture(_ context: ModelContext, createdAt: Date, lockedAt: Date?) throws -> FixedFixture {
        let exercise = Exercise(name: "Completion fixture", primaryMuscle: .chest, type: .compound, equipment: .dumbbell)
        let day = CycleDay(label: "A", slots: [CycleSlot(position: 0, muscle: .chest, exerciseId: exercise.id)], position: 0)
        let template = CycleTemplate(name: "Completion fixture", days: [day, CycleDay(label: "B", slots: [], position: 1)])
        let cycle = ActiveCycleInstance(templateId: template.id)
        let session = Session(cycleInstanceId: cycle.id, cycleDayIndex: 0, createdAt: createdAt)
        let locked = SetEntry(sessionId: session.id, exerciseId: exercise.id, setIndex: 1, weight: 25, reps: 8, isLocked: true, lockedAt: lockedAt)
        let draft = SetEntry(sessionId: session.id, exerciseId: exercise.id, setIndex: 2, weight: 25, reps: 8)
        context.insert(exercise)
        context.insert(template)
        context.insert(cycle)
        context.insert(session)
        context.insert(locked)
        context.insert(draft)
        try context.save()
        return FixedFixture(session: session, cycle: cycle, template: template)
    }

    private func finish(_ fixture: FixedFixture, in context: ModelContext, at finishedAt: Date) throws {
        try WorkoutCompletionService.finishFixed(
            session: fixture.session, cycle: fixture.cycle, template: fixture.template,
            modelContext: context, now: finishedAt
        )
    }

    private func adaptiveFixture(_ context: ModelContext, createdAt: Date, lockTimes: [Date]) throws -> AdaptiveFixture {
        let plan = GeneratedWorkoutPlan(
            localDateKey: "2026-12-01",
            timeZoneIdentifier: "UTC",
            status: .inProgress,
            adaptiveProgramId: UUID(),
            adaptiveProgramVersion: 1,
            readinessCheckId: UUID(),
            plannerVersion: 1,
            reasonCodes: [],
            complexes: []
        )
        let session = AdaptiveWorkoutSession(generatedPlanId: plan.id, createdAt: createdAt)
        var entries: [AdaptiveSetEntry] = []
        for (index, lockedAt) in lockTimes.enumerated() {
            entries.append(AdaptiveSetEntry(
                adaptiveSessionId: session.id, occurrenceId: UUID(), exerciseId: UUID(),
                setIndex: index + 1, weight: 60, reps: 8, isLocked: true, lockedAt: lockedAt
            ))
        }
        entries.append(AdaptiveSetEntry(
            adaptiveSessionId: session.id, occurrenceId: UUID(), exerciseId: UUID(),
            setIndex: lockTimes.count + 1, weight: 60, reps: 8
        ))
        context.insert(plan)
        context.insert(session)
        for entry in entries {
            context.insert(entry)
        }
        try context.save()
        return AdaptiveFixture(plan: plan, session: session, entries: entries)
    }

    private func complete(_ fixture: AdaptiveFixture, in context: ModelContext, at finishedAt: Date) throws {
        try AdaptiveWorkoutService.complete(
            plan: fixture.plan, adaptiveSessions: [fixture.session], setEntries: fixture.entries,
            modelContext: context, now: finishedAt
        )
    }

    /// Inserts a fixed or ad hoc session directly, as imports and older versions did.
    @discardableResult
    private func insertSession(
        _ context: ModelContext,
        dayLabel: String? = nil,
        status: SessionStatus = .completed,
        createdAt: Date,
        finishedAt: Date?,
        lockTimes: [Date?]
    ) -> Session {
        let session = Session(
            cycleInstanceId: UUID(), cycleDayIndex: 0, dayLabelSnapshot: dayLabel,
            createdAt: createdAt, finishedAt: finishedAt, status: status
        )
        context.insert(session)
        for (index, lockedAt) in lockTimes.enumerated() {
            context.insert(SetEntry(
                sessionId: session.id, exerciseId: UUID(), setIndex: index + 1,
                weight: 25, reps: 8, isLocked: true, lockedAt: lockedAt
            ))
        }
        return session
    }

    @discardableResult
    private func insertAdaptiveSession(
        _ context: ModelContext,
        createdAt: Date,
        finishedAt: Date,
        lockTimes: [Date]
    ) -> AdaptiveWorkoutSession {
        let session = AdaptiveWorkoutSession(
            generatedPlanId: UUID(), createdAt: createdAt, finishedAt: finishedAt, status: .completed
        )
        context.insert(session)
        for (index, lockedAt) in lockTimes.enumerated() {
            context.insert(AdaptiveSetEntry(
                adaptiveSessionId: session.id, occurrenceId: UUID(), exerciseId: UUID(),
                setIndex: index + 1, weight: 60, reps: 8, isLocked: true, lockedAt: lockedAt
            ))
        }
        return session
    }

    private func isFailure(_ result: AppleHealthLiveResult?) -> Bool {
        if case .some(.failed) = result { return true }
        return false
    }

    private func storedSession(id: UUID, in context: ModelContext) throws -> Session? {
        let fresh = ModelContext(context.container)
        return try fresh.fetch(FetchDescriptor<Session>()).first { $0.id == id }
    }

    // MARK: - 1. Opt-out

    func testOptedOutByDefaultWritesNothingAndNeverRequestsPermission() async throws {
        XCTAssertFalse(sync.settings.isEnabled, "Saving to Apple Health must be off until the user turns it on")
        let context = context()
        let finishedAt = now.addingTimeInterval(-2 * hour)
        let fixed = try fixedFixture(
            context,
            createdAt: finishedAt.addingTimeInterval(-30 * minute),
            lockedAt: finishedAt.addingTimeInterval(-20 * minute)
        )
        try finish(fixed, in: context, at: finishedAt)
        let adaptive = try adaptiveFixture(
            context,
            createdAt: finishedAt.addingTimeInterval(-50 * minute),
            lockTimes: [finishedAt.addingTimeInterval(-40 * minute), finishedAt.addingTimeInterval(-10 * minute)]
        )
        try complete(adaptive, in: context, at: finishedAt)

        let results = await sync.drainPendingLiveSaves()
        XCTAssertEqual(results, [.optedOut, .optedOut])
        XCTAssertTrue(store.savedDrafts.isEmpty)
        XCTAssertEqual(store.authorizationRequests, 0)

        let report = await sync.backfill(modelContext: context)
        XCTAssertEqual(report.status, .optedOut)
        XCTAssertEqual(report.considered, 0)
        XCTAssertEqual(report.saved, 0)
        XCTAssertTrue(store.savedDrafts.isEmpty)
        XCTAssertEqual(store.authorizationRequests, 0)
    }

    // MARK: - 2. Feature rollback

    func testTurningOffStopsNewWritesAndKeepsEarlierWorkouts() async throws {
        sync.settings.isEnabled = true
        let finishedAt = now.addingTimeInterval(-3 * hour)

        let firstContext = context()
        let first = try fixedFixture(
            firstContext,
            createdAt: finishedAt.addingTimeInterval(-30 * minute),
            lockedAt: finishedAt.addingTimeInterval(-20 * minute)
        )
        try finish(first, in: firstContext, at: finishedAt)
        let firstResults = await sync.drainPendingLiveSaves()
        XCTAssertEqual(firstResults, [.saved])

        let disableResult = await sync.setEnabled(false)
        XCTAssertEqual(disableResult, .disabled)
        XCTAssertFalse(sync.settings.isEnabled)

        let secondContext = context()
        let secondFinish = now.addingTimeInterval(-1 * hour)
        let second = try fixedFixture(
            secondContext,
            createdAt: secondFinish.addingTimeInterval(-30 * minute),
            lockedAt: secondFinish.addingTimeInterval(-20 * minute)
        )
        try finish(second, in: secondContext, at: secondFinish)
        let secondResults = await sync.drainPendingLiveSaves()
        XCTAssertEqual(secondResults, [.optedOut])

        XCTAssertEqual(store.savedDrafts.count, 1)
        XCTAssertEqual(store.savedDrafts.first?.externalID, first.session.id.uuidString)
    }

    // MARK: - 3. Live fixed path

    func testLiveFixedFinishSavesOneWorkoutFromCreatedAtToFinish() async throws {
        sync.settings.isEnabled = true
        let context = context()
        let finishedAt = now.addingTimeInterval(-2 * hour)
        let firstSet = finishedAt.addingTimeInterval(-20 * minute)
        let createdAt = firstSet.addingTimeInterval(-10 * minute)
        let fixture = try fixedFixture(context, createdAt: createdAt, lockedAt: firstSet)

        try finish(fixture, in: context, at: finishedAt)
        let results = await sync.drainPendingLiveSaves()

        XCTAssertEqual(results, [.saved])
        XCTAssertEqual(store.savedDrafts.count, 1)
        let draft = try XCTUnwrap(store.savedDrafts.first)
        XCTAssertEqual(draft.externalID, fixture.session.id.uuidString)
        XCTAssertEqual(draft.start, createdAt)
        XCTAssertEqual(draft.end, finishedAt)
    }

    // MARK: - 4. Live adaptive path

    func testLiveAdaptiveCompletionSavesOneWorkoutKeyedBySessionID() async throws {
        sync.settings.isEnabled = true
        let context = context()
        let finishedAt = now.addingTimeInterval(-2 * hour)
        let firstSet = finishedAt.addingTimeInterval(-40 * minute)
        let createdAt = firstSet.addingTimeInterval(-10 * minute)
        let fixture = try adaptiveFixture(
            context,
            createdAt: createdAt,
            lockTimes: [firstSet, finishedAt.addingTimeInterval(-25 * minute), finishedAt.addingTimeInterval(-10 * minute)]
        )

        try complete(fixture, in: context, at: finishedAt)
        let results = await sync.drainPendingLiveSaves()

        XCTAssertEqual(results, [.saved])
        XCTAssertEqual(store.savedDrafts.count, 1)
        let draft = try XCTUnwrap(store.savedDrafts.first)
        XCTAssertEqual(draft.externalID, fixture.session.id.uuidString)
        XCTAssertEqual(draft.start, createdAt)
        XCTAssertEqual(draft.end, finishedAt)
    }

    // MARK: - 5. Start fallback

    func testLiveFixedStartFallsBackToFirstSetWhenDraftWasCreatedHoursEarlier() async throws {
        sync.settings.isEnabled = true
        let context = context()
        let finishedAt = now.addingTimeInterval(-2 * hour)
        let firstSet = finishedAt.addingTimeInterval(-20 * minute)
        let createdAt = firstSet.addingTimeInterval(-10 * hour)
        let fixture = try fixedFixture(context, createdAt: createdAt, lockedAt: firstSet)

        try finish(fixture, in: context, at: finishedAt)
        let results = await sync.drainPendingLiveSaves()

        XCTAssertEqual(results, [.saved])
        XCTAssertEqual(store.savedDrafts.count, 1)
        XCTAssertEqual(store.savedDrafts.first?.start, firstSet)
        XCTAssertEqual(store.savedDrafts.first?.end, finishedAt)
    }

    // MARK: - 6. Save failure rollback, fixed

    func testFailedFixedSaveWritesNothingThenRealFinishWritesOnce() async throws {
        sync.settings.isEnabled = true
        let context = context()
        let finishedAt = now.addingTimeInterval(-2 * hour)
        let fixture = try fixedFixture(
            context,
            createdAt: finishedAt.addingTimeInterval(-30 * minute),
            lockedAt: finishedAt.addingTimeInterval(-20 * minute)
        )

        XCTAssertThrowsError(try WorkoutCompletionService.finishFixed(
            session: fixture.session, cycle: fixture.cycle, template: fixture.template,
            modelContext: context, now: finishedAt,
            save: { _ in throw InjectedFailure.save }
        ))
        XCTAssertEqual(fixture.session.status, .draft)
        XCTAssertNil(fixture.session.finishedAt)
        let failedResults = await sync.drainPendingLiveSaves()
        XCTAssertEqual(failedResults, [])
        XCTAssertTrue(store.savedDrafts.isEmpty)

        try finish(fixture, in: context, at: finishedAt)
        let results = await sync.drainPendingLiveSaves()
        XCTAssertEqual(results, [.saved])
        XCTAssertEqual(store.savedDrafts.count, 1)
        XCTAssertEqual(store.savedDrafts.first?.externalID, fixture.session.id.uuidString)
    }

    // MARK: - 7. Save failure rollback, adaptive

    func testFailedAdaptiveSaveWritesNothingThenRealCompletionWritesOnce() async throws {
        sync.settings.isEnabled = true
        let context = context()
        let finishedAt = now.addingTimeInterval(-2 * hour)
        let fixture = try adaptiveFixture(
            context,
            createdAt: finishedAt.addingTimeInterval(-50 * minute),
            lockTimes: [finishedAt.addingTimeInterval(-40 * minute), finishedAt.addingTimeInterval(-10 * minute)]
        )

        XCTAssertThrowsError(try AdaptiveWorkoutService.complete(
            plan: fixture.plan, adaptiveSessions: [fixture.session], setEntries: fixture.entries,
            modelContext: context, now: finishedAt,
            save: { _ in throw InjectedFailure.save }
        ))
        XCTAssertEqual(fixture.session.status, .draft)
        XCTAssertNil(fixture.session.finishedAt)
        let failedResults = await sync.drainPendingLiveSaves()
        XCTAssertEqual(failedResults, [])
        XCTAssertTrue(store.savedDrafts.isEmpty)

        try complete(fixture, in: context, at: finishedAt)
        let results = await sync.drainPendingLiveSaves()
        XCTAssertEqual(results, [.saved])
        XCTAssertEqual(store.savedDrafts.count, 1)
        XCTAssertEqual(store.savedDrafts.first?.externalID, fixture.session.id.uuidString)
    }

    // MARK: - 8. Repeat completion

    func testRepeatedFixedFinishWritesNothingNewAndBackfillFindsItAlreadyInHealth() async throws {
        sync.settings.isEnabled = true
        let context = context()
        let finishedAt = now.addingTimeInterval(-2 * hour)
        let fixture = try fixedFixture(
            context,
            createdAt: finishedAt.addingTimeInterval(-30 * minute),
            lockedAt: finishedAt.addingTimeInterval(-20 * minute)
        )

        try finish(fixture, in: context, at: finishedAt)
        try WorkoutCompletionService.finishFixed(
            session: fixture.session, cycle: fixture.cycle, template: fixture.template,
            modelContext: context, now: finishedAt.addingTimeInterval(60),
            save: { _ in XCTFail("Repeated completion must not save") }
        )
        let results = await sync.drainPendingLiveSaves()
        XCTAssertEqual(results, [.saved])
        XCTAssertEqual(store.savedDrafts.count, 1)

        let report = await sync.backfill(modelContext: context)
        XCTAssertEqual(report.status, .completed)
        XCTAssertEqual(report.saved, 0)
        XCTAssertEqual(report.alreadyInHealth, 1)
        XCTAssertEqual(store.savedDrafts.count, 1)
    }

    func testRepeatedAdaptiveCompletionWritesNothingNewAndBackfillFindsItAlreadyInHealth() async throws {
        sync.settings.isEnabled = true
        let context = context()
        let finishedAt = now.addingTimeInterval(-2 * hour)
        let fixture = try adaptiveFixture(
            context,
            createdAt: finishedAt.addingTimeInterval(-50 * minute),
            lockTimes: [finishedAt.addingTimeInterval(-40 * minute), finishedAt.addingTimeInterval(-10 * minute)]
        )

        try complete(fixture, in: context, at: finishedAt)
        try complete(fixture, in: context, at: finishedAt.addingTimeInterval(60))
        let results = await sync.drainPendingLiveSaves()
        XCTAssertEqual(results, [.saved])
        XCTAssertEqual(store.savedDrafts.count, 1)

        let report = await sync.backfill(modelContext: context)
        XCTAssertEqual(report.status, .completed)
        XCTAssertEqual(report.saved, 0)
        XCTAssertEqual(report.alreadyInHealth, 1)
        XCTAssertEqual(store.savedDrafts.count, 1)
    }

    // MARK: - 9. Health failure does not affect completion

    func testHealthFailureLeavesCompletionIntactAndBackfillRetriesIt() async throws {
        sync.settings.isEnabled = true
        let context = context()
        let finishedAt = now.addingTimeInterval(-2 * hour)
        let fixture = try fixedFixture(
            context,
            createdAt: finishedAt.addingTimeInterval(-30 * minute),
            lockedAt: finishedAt.addingTimeInterval(-20 * minute)
        )
        let sessionID = fixture.session.id
        store.failingExternalIDs = [sessionID.uuidString]

        try finish(fixture, in: context, at: finishedAt)
        let results = await sync.drainPendingLiveSaves()

        XCTAssertEqual(results.count, 1)
        XCTAssertTrue(isFailure(results.first), "Expected .failed, got \(String(describing: results.first))")
        XCTAssertTrue(store.savedDrafts.isEmpty)
        let stored = try storedSession(id: sessionID, in: context)
        XCTAssertEqual(stored?.status, .completed)
        XCTAssertEqual(stored?.finishedAt, finishedAt)

        store.failingExternalIDs = []
        let report = await sync.backfill(modelContext: context)
        XCTAssertEqual(report.status, .completed)
        XCTAssertEqual(report.saved, 1)
        XCTAssertEqual(report.failures, [])
        XCTAssertEqual(store.savedDrafts.map { $0.externalID }, [sessionID.uuidString])
    }

    // MARK: - 10. Not authorized at save time

    func testNotAuthorizedAtSaveTimeFailsWithoutWritingOrUndoingCompletion() async throws {
        sync.settings.isEnabled = true
        store.isSharingAuthorized = false
        let context = context()
        let finishedAt = now.addingTimeInterval(-2 * hour)
        let fixture = try fixedFixture(
            context,
            createdAt: finishedAt.addingTimeInterval(-30 * minute),
            lockedAt: finishedAt.addingTimeInterval(-20 * minute)
        )

        try finish(fixture, in: context, at: finishedAt)
        let results = await sync.drainPendingLiveSaves()

        XCTAssertEqual(results.count, 1)
        XCTAssertTrue(isFailure(results.first), "Expected .failed, got \(String(describing: results.first))")
        XCTAssertTrue(store.savedDrafts.isEmpty)
        let stored = try storedSession(id: fixture.session.id, in: context)
        XCTAssertEqual(stored?.status, .completed)
        XCTAssertEqual(stored?.finishedAt, finishedAt)
    }

    // MARK: - 11. Health unavailable

    func testHealthUnavailableReportsUnavailableAndCannotBeEnabled() async throws {
        let fixedNow: Date = now
        let unavailable = AppleHealthSync(
            settings: AppleHealthSettings(defaults: defaults),
            writer: writer,
            isHealthAvailable: { false },
            now: { fixedNow }
        )
        unavailable.settings.isEnabled = true
        let finishedAt = fixedNow.addingTimeInterval(-2 * hour)
        let snapshot = HealthSessionSnapshot(
            id: UUID(), kind: .fixed, isCompleted: true,
            createdAt: finishedAt.addingTimeInterval(-30 * minute),
            finishedAt: finishedAt,
            completedSetTimes: [finishedAt.addingTimeInterval(-20 * minute)]
        )

        let liveResult = await unavailable.recordCompleted(snapshot).value
        XCTAssertEqual(liveResult, .unavailable)

        unavailable.settings.isEnabled = false
        let enableResult = await unavailable.setEnabled(true)
        XCTAssertEqual(enableResult, .unavailable)
        XCTAssertFalse(unavailable.settings.isEnabled)
        XCTAssertEqual(store.authorizationRequests, 0)
        XCTAssertTrue(store.savedDrafts.isEmpty)
    }

    // MARK: - 12. setEnabled

    func testEnablingRequestsAuthorizationOnceAndTurnsOn() async {
        let result = await sync.setEnabled(true)
        XCTAssertEqual(result, .enabled)
        XCTAssertEqual(store.authorizationRequests, 1)
        XCTAssertTrue(sync.settings.isEnabled)
        XCTAssertTrue(store.savedDrafts.isEmpty)
    }

    func testEnablingWhenSharingIsDeniedLeavesItOff() async {
        store.isSharingAuthorized = false
        let result = await sync.setEnabled(true)
        XCTAssertEqual(result, .denied)
        XCTAssertEqual(store.authorizationRequests, 1)
        XCTAssertFalse(sync.settings.isEnabled)
    }

    // MARK: - 13. Timing policy

    private static var policyFinish: Date { Date(timeIntervalSince1970: 1_800_000_000) }
    private static var policyNow: Date { policyFinish.addingTimeInterval(hour) }

    private func policySnapshot(
        id: UUID = UUID(),
        kind: HealthWorkoutKind = .fixed,
        isCompleted: Bool = true,
        createdAt: Date,
        finishedAt: Date?,
        sets: [Date]
    ) -> HealthSessionSnapshot {
        HealthSessionSnapshot(
            id: id, kind: kind, isCompleted: isCompleted,
            createdAt: createdAt, finishedAt: finishedAt, completedSetTimes: sets
        )
    }

    func testPolicyNeverPublishesAdHocSessionsEvenWithPlausibleTimes() {
        let finish = Self.policyFinish
        let snapshot = policySnapshot(
            kind: .adHoc,
            createdAt: finish.addingTimeInterval(-40 * minute),
            finishedAt: finish,
            sets: [finish.addingTimeInterval(-30 * minute), finish.addingTimeInterval(-10 * minute)]
        )
        XCTAssertEqual(HealthTimingPolicy.decide(snapshot, now: Self.policyNow), .skipped(.loggedAfterTheFact))
    }

    func testPolicySkipsDrafts() {
        let finish = Self.policyFinish
        let snapshot = policySnapshot(
            isCompleted: false,
            createdAt: finish.addingTimeInterval(-40 * minute),
            finishedAt: nil,
            sets: [finish.addingTimeInterval(-30 * minute)]
        )
        XCTAssertEqual(HealthTimingPolicy.decide(snapshot, now: Self.policyNow), .skipped(.notCompleted))
    }

    func testPolicySkipsMissingFinishTime() {
        let finish = Self.policyFinish
        let snapshot = policySnapshot(
            createdAt: finish.addingTimeInterval(-40 * minute),
            finishedAt: nil,
            sets: [finish.addingTimeInterval(-30 * minute)]
        )
        XCTAssertEqual(HealthTimingPolicy.decide(snapshot, now: Self.policyNow), .skipped(.missingFinishTime))
    }

    func testPolicySkipsLegacySessionsWithoutSetTimes() {
        let finish = Self.policyFinish
        let snapshot = policySnapshot(createdAt: finish.addingTimeInterval(-60), finishedAt: finish, sets: [])
        XCTAssertEqual(HealthTimingPolicy.decide(snapshot, now: Self.policyNow), .skipped(.noSetTimes))
    }

    func testPolicyRejectsSetTimeAfterFinish() {
        let finish = Self.policyFinish
        let snapshot = policySnapshot(
            createdAt: finish.addingTimeInterval(-40 * minute),
            finishedAt: finish,
            sets: [finish.addingTimeInterval(-30 * minute), finish.addingTimeInterval(5 * minute)]
        )
        XCTAssertEqual(HealthTimingPolicy.decide(snapshot, now: Self.policyNow), .skipped(.invalidTimestamps))
    }

    func testPolicyRejectsFinishTenMinutesInTheFuture() {
        let finish = Self.policyFinish
        let snapshot = policySnapshot(
            createdAt: finish.addingTimeInterval(-40 * minute),
            finishedAt: finish,
            sets: [finish.addingTimeInterval(-30 * minute)]
        )
        let now = finish.addingTimeInterval(-10 * minute)
        XCTAssertEqual(HealthTimingPolicy.decide(snapshot, now: now), .skipped(.invalidTimestamps))
    }

    func testPolicyRejectsPre2015Times() {
        let finish = Self.policyFinish
        let snapshot = policySnapshot(
            createdAt: Date(timeIntervalSince1970: 1_000_000_000),
            finishedAt: finish,
            sets: [finish.addingTimeInterval(-30 * minute)]
        )
        XCTAssertEqual(HealthTimingPolicy.decide(snapshot, now: Self.policyNow), .skipped(.invalidTimestamps))
    }

    func testPolicyRejectsCreatedAtAfterFinish() {
        let finish = Self.policyFinish
        let snapshot = policySnapshot(
            createdAt: finish.addingTimeInterval(10 * minute),
            finishedAt: finish,
            sets: [finish.addingTimeInterval(-30 * minute)]
        )
        XCTAssertEqual(HealthTimingPolicy.decide(snapshot, now: Self.policyNow), .skipped(.invalidTimestamps))
    }

    func testPolicySkipsRolloutStyleFinishHoursAfterLastSet() {
        let finish = Self.policyFinish
        let snapshot = policySnapshot(
            createdAt: finish.addingTimeInterval(-4 * hour),
            finishedAt: finish,
            sets: [finish.addingTimeInterval(-3.5 * hour), finish.addingTimeInterval(-3 * hour)]
        )
        XCTAssertEqual(HealthTimingPolicy.decide(snapshot, now: Self.policyNow), .skipped(.finishLongAfterLastSet))
    }

    func testPolicySkipsThreeMinuteSession() {
        let finish = Self.policyFinish
        let snapshot = policySnapshot(
            createdAt: finish.addingTimeInterval(-3 * minute),
            finishedAt: finish,
            sets: [finish.addingTimeInterval(-1 * minute)]
        )
        XCTAssertEqual(HealthTimingPolicy.decide(snapshot, now: Self.policyNow), .skipped(.tooShort))
    }

    func testPolicySkipsFiveHourSession() {
        let finish = Self.policyFinish
        let snapshot = policySnapshot(
            createdAt: finish.addingTimeInterval(-5 * hour),
            finishedAt: finish,
            sets: [
                finish.addingTimeInterval(-5 * hour + 5 * minute),
                finish.addingTimeInterval(-2 * hour),
                finish.addingTimeInterval(-10 * minute)
            ]
        )
        XCTAssertEqual(HealthTimingPolicy.decide(snapshot, now: Self.policyNow), .skipped(.tooLong))
    }

    func testPolicyUsesFirstSetForHydratedRowWithSyntheticCreatedAt() {
        let finish = Self.policyFinish
        let id = UUID()
        let firstSet = finish.addingTimeInterval(-50 * minute)
        let snapshot = policySnapshot(
            id: id,
            createdAt: finish.addingTimeInterval(-60),
            finishedAt: finish,
            sets: [finish.addingTimeInterval(-5 * minute), firstSet, finish.addingTimeInterval(-30 * minute)]
        )
        XCTAssertEqual(
            HealthTimingPolicy.decide(snapshot, now: Self.policyNow),
            .eligible(LiftSessionRecord(id: id.uuidString, start: firstSet, end: finish))
        )
    }

    func testPolicyStartLeadBoundary() {
        let finish = Self.policyFinish
        let firstSet = finish.addingTimeInterval(-30 * minute)
        let exactLead = firstSet.addingTimeInterval(-15 * minute)
        let exactID = UUID()
        let exact = policySnapshot(id: exactID, createdAt: exactLead, finishedAt: finish, sets: [firstSet])
        XCTAssertEqual(
            HealthTimingPolicy.decide(exact, now: Self.policyNow),
            .eligible(LiftSessionRecord(id: exactID.uuidString, start: exactLead, end: finish))
        )

        let overID = UUID()
        let over = policySnapshot(
            id: overID, createdAt: exactLead.addingTimeInterval(-1), finishedAt: finish, sets: [firstSet]
        )
        XCTAssertEqual(
            HealthTimingPolicy.decide(over, now: Self.policyNow),
            .eligible(LiftSessionRecord(id: overID.uuidString, start: firstSet, end: finish))
        )
    }

    // MARK: - 14. Backfill on a mixed store

    func testBackfillOnMixedStoreSendsOnlyMeasuredSessionsAndIsRepeatable() async throws {
        sync.settings.isEnabled = true
        let context = context()

        let fixedFinish = now.addingTimeInterval(-24 * hour)
        let eligibleFixed = insertSession(
            context,
            createdAt: fixedFinish.addingTimeInterval(-50 * minute),
            finishedAt: fixedFinish,
            lockTimes: [fixedFinish.addingTimeInterval(-40 * minute), fixedFinish.addingTimeInterval(-10 * minute)]
        )

        let adaptiveFinish = now.addingTimeInterval(-48 * hour)
        let eligibleAdaptive = insertAdaptiveSession(
            context,
            createdAt: adaptiveFinish.addingTimeInterval(-50 * minute),
            finishedAt: adaptiveFinish,
            lockTimes: [adaptiveFinish.addingTimeInterval(-40 * minute), adaptiveFinish.addingTimeInterval(-10 * minute)]
        )

        let adHocFinish = now.addingTimeInterval(-72 * hour)
        let adHoc = insertSession(
            context,
            dayLabel: HealthSessionSnapshot.adHocDayLabel,
            createdAt: adHocFinish.addingTimeInterval(-60),
            finishedAt: adHocFinish,
            lockTimes: [nil, nil]
        )

        let draftCreated = now.addingTimeInterval(-1 * hour)
        let draft = insertSession(
            context,
            status: .draft,
            createdAt: draftCreated,
            finishedAt: nil,
            lockTimes: [draftCreated.addingTimeInterval(10 * minute)]
        )

        let legacyFinish = now.addingTimeInterval(-96 * hour)
        insertSession(
            context,
            createdAt: legacyFinish.addingTimeInterval(-60),
            finishedAt: legacyFinish,
            lockTimes: [nil]
        )

        let rolloutFinish = now.addingTimeInterval(-120 * hour)
        insertSession(
            context,
            createdAt: rolloutFinish.addingTimeInterval(-4 * hour),
            finishedAt: rolloutFinish,
            lockTimes: [rolloutFinish.addingTimeInterval(-3.5 * hour), rolloutFinish.addingTimeInterval(-3 * hour)]
        )

        let brokenFinish = now.addingTimeInterval(-144 * hour)
        insertSession(
            context,
            createdAt: brokenFinish.addingTimeInterval(-50 * minute),
            finishedAt: brokenFinish,
            lockTimes: [brokenFinish.addingTimeInterval(-40 * minute), brokenFinish.addingTimeInterval(10 * minute)]
        )
        try context.save()

        let expectedSkips: [HealthSkipReason: Int] = [
            .loggedAfterTheFact: 1,
            .noSetTimes: 1,
            .finishLongAfterLastSet: 1,
            .invalidTimestamps: 1
        ]

        let first = await sync.backfill(modelContext: context)
        XCTAssertEqual(first.status, .completed)
        XCTAssertEqual(first.considered, 6)
        XCTAssertEqual(first.saved, 2)
        XCTAssertEqual(first.alreadyInHealth, 0)
        XCTAssertEqual(first.skipped, expectedSkips)
        XCTAssertEqual(first.rejectedByWriter, 0)
        XCTAssertEqual(first.failures, [])

        let savedIDs = Set(store.savedDrafts.map { $0.externalID })
        XCTAssertEqual(savedIDs, [eligibleFixed.id.uuidString, eligibleAdaptive.id.uuidString])
        XCTAssertFalse(savedIDs.contains(adHoc.id.uuidString))
        XCTAssertFalse(savedIDs.contains(draft.id.uuidString))

        let second = await sync.backfill(modelContext: context)
        XCTAssertEqual(second.status, .completed)
        XCTAssertEqual(second.considered, 6)
        XCTAssertEqual(second.saved, 0)
        XCTAssertEqual(second.alreadyInHealth, 2)
        XCTAssertEqual(second.skipped, expectedSkips)
        XCTAssertEqual(second.failures, [])
        XCTAssertEqual(store.savedDrafts.count, 2)
        XCTAssertFalse(store.savedDrafts.contains { $0.externalID == adHoc.id.uuidString })
    }

    // MARK: - 15. Backfill partial failure then retry

    func testBackfillPartialFailureIsReportedAndRetrySavesOnlyTheFailedOne() async throws {
        sync.settings.isEnabled = true
        let context = context()
        var sessions: [Session] = []
        for dayOffset in 1...3 {
            let finish = now.addingTimeInterval(-Double(dayOffset) * 24 * hour)
            sessions.append(insertSession(
                context,
                createdAt: finish.addingTimeInterval(-50 * minute),
                finishedAt: finish,
                lockTimes: [finish.addingTimeInterval(-40 * minute), finish.addingTimeInterval(-10 * minute)]
            ))
        }
        try context.save()
        let failingID = sessions[1].id.uuidString
        store.failingExternalIDs = [failingID]

        let first = await sync.backfill(modelContext: context)
        XCTAssertEqual(first.status, .completed)
        XCTAssertEqual(first.considered, 3)
        XCTAssertEqual(first.saved, 2)
        XCTAssertEqual(first.failures.count, 1)
        XCTAssertFalse(store.savedDrafts.contains { $0.externalID == failingID })

        store.failingExternalIDs = []
        let savedBeforeRetry = store.savedDrafts.count
        let retry = await sync.backfill(modelContext: context)
        XCTAssertEqual(retry.saved, 1)
        XCTAssertEqual(retry.alreadyInHealth, 2)
        XCTAssertEqual(retry.failures, [])
        XCTAssertEqual(store.savedDrafts.count, savedBeforeRetry + 1)
        XCTAssertEqual(store.savedDrafts.last?.externalID, failingID)
        XCTAssertEqual(
            Set(store.savedDrafts.map { $0.externalID }),
            Set(sessions.map { $0.id.uuidString })
        )
    }
}
