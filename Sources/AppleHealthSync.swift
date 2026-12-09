import Foundation
import os
import SwiftData

// MARK: - Snapshot

/// Which part of the app produced a finished session.
enum HealthWorkoutKind: String, Sendable {
    /// Finished from the Workout tab (fixed cycle day).
    case fixed
    /// Finished from the adaptive workout flow.
    case adaptive
    /// Typed in afterwards from the Log tab. Its start and end are synthetic.
    case adHoc
}

/// A plain-value copy of a session and its completed set times.
///
/// The two model initialisers read SwiftData properties synchronously on the caller's
/// context and copy them into values, so no SwiftData model ever crosses into a Task.
struct HealthSessionSnapshot: Equatable, Sendable {
    /// Day label given to sessions logged afterwards in the Log tab.
    /// It mirrors the literal used by LogWorkoutView and AdHocSessionDateService; keep them in step.
    static let adHocDayLabel = "Off-Schedule"

    let id: UUID
    let kind: HealthWorkoutKind
    let isCompleted: Bool
    let createdAt: Date
    let finishedAt: Date?
    /// Lock times of completed sets (locked with reps > 0), oldest first.
    /// Rows without a lock time are left out.
    let completedSetTimes: [Date]

    init(
        id: UUID,
        kind: HealthWorkoutKind,
        isCompleted: Bool,
        createdAt: Date,
        finishedAt: Date?,
        completedSetTimes: [Date]
    ) {
        self.id = id
        self.kind = kind
        self.isCompleted = isCompleted
        self.createdAt = createdAt
        self.finishedAt = finishedAt
        self.completedSetTimes = completedSetTimes.sorted()
    }

    /// Copies a fixed or ad hoc session. Only rows that belong to this session,
    /// are locked and have reps contribute set times.
    init(session: Session, completedEntries: [SetEntry]) {
        let sessionID = session.id
        let times = completedEntries
            .filter { $0.sessionId == sessionID && $0.isLocked && $0.reps > 0 }
            .compactMap { $0.lockedAt }
        self.init(
            id: sessionID,
            kind: session.dayLabelSnapshot == Self.adHocDayLabel ? .adHoc : .fixed,
            isCompleted: session.status == .completed,
            createdAt: session.createdAt,
            finishedAt: session.finishedAt,
            completedSetTimes: times
        )
    }

    /// Copies an adaptive session. Only rows that belong to this session,
    /// are locked and have reps contribute set times.
    init(adaptiveSession: AdaptiveWorkoutSession, completedEntries: [AdaptiveSetEntry]) {
        let sessionID = adaptiveSession.id
        let times = completedEntries
            .filter { $0.adaptiveSessionId == sessionID && $0.isLocked && $0.reps > 0 }
            .compactMap { $0.lockedAt }
        self.init(
            id: sessionID,
            kind: .adaptive,
            isCompleted: adaptiveSession.status == .completed,
            createdAt: adaptiveSession.createdAt,
            finishedAt: adaptiveSession.finishedAt,
            completedSetTimes: times
        )
    }
}

// MARK: - Timing policy

/// Why a session is not sent to Apple Health.
enum HealthSkipReason: String, CaseIterable, Sendable, Hashable {
    case notCompleted
    case loggedAfterTheFact
    case missingFinishTime
    case noSetTimes
    case invalidTimestamps
    case finishLongAfterLastSet
    case tooShort
    case tooLong

    var userDescription: String {
        switch self {
        case .notCompleted:
            return "Not finished"
        case .loggedAfterTheFact:
            return "Logged afterwards in the Log tab, so the start and end weren't measured"
        case .missingFinishTime:
            return "No finish time"
        case .noSetTimes:
            return "No set times recorded (older or imported sessions)"
        case .invalidTimestamps:
            return "Times don't add up"
        case .finishLongAfterLastSet:
            return "Finish was tapped more than 30 minutes after the last set"
        case .tooShort:
            return "Shorter than 5 minutes"
        case .tooLong:
            return "Longer than 4 hours"
        }
    }
}

/// The outcome of the timing policy for one session.
enum HealthTimingDecision: Equatable, Sendable {
    case eligible(LiftSessionRecord)
    case skipped(HealthSkipReason)
}

/// Decides whether a session has measured times good enough to publish as a workout,
/// and which interval to publish.
enum HealthTimingPolicy {
    /// How long before the first completed set the session may have been created
    /// and still count as the real start (warm-up time).
    static let startLeadAllowance: TimeInterval = 15 * 60
    /// Longest allowed gap between the last completed set and the Finish tap.
    static let finishGapAllowance: TimeInterval = 30 * 60
    /// Shortest workout that is published.
    static let minimumDuration: TimeInterval = 5 * 60
    /// Longest workout that is published.
    static let maximumDuration: TimeInterval = 4 * 60 * 60
    /// Tolerance for small clock differences between timestamps.
    static let clockSkew: TimeInterval = 60
    /// How far in the future a finish time may be.
    static let futureSkew: TimeInterval = 5 * 60
    /// Anything earlier than 2015-01-01 UTC is treated as a broken timestamp.
    static let earliestPlausibleDate = Date(timeIntervalSince1970: 1_420_070_400)

    /// Applies these rules in order; the first match wins.
    ///
    /// a. Not completed -> `.notCompleted`.
    /// b. Ad hoc (logged afterwards in the Log tab) -> `.loggedAfterTheFact`, whatever its
    ///    times. A synthetic interval is never published as measured exercise.
    /// c. No finish time -> `.missingFinishTime`.
    /// d. `.invalidTimestamps` when createdAt, finishedAt or any set time is earlier than
    ///    `earliestPlausibleDate`; or finishedAt is more than `futureSkew` after `now`; or
    ///    createdAt is more than `clockSkew` after finishedAt; or any set time is more than
    ///    `clockSkew` after finishedAt.
    /// e. No completed set times (older or imported rows) -> `.noSetTimes`.
    /// f. Finish more than `finishGapAllowance` after the last set -> `.finishLongAfterLastSet`
    ///    (for example a session closed hours later by a rollout).
    /// g. Start is createdAt when createdAt is at or before the first set and no more than
    ///    `startLeadAllowance` before it; otherwise start is the first completed set. The fixed
    ///    draft is created when the app opens and the adaptive session when the user taps
    ///    "Use Workout", either of which can be hours before lifting, and imported rows carry a
    ///    synthetic createdAt = finish - 60 s. A plausible createdAt captures warm-up and the
    ///    first set; otherwise the first completed set is the earliest measured moment and gives
    ///    a conservative lower bound.
    /// h. Duration (finish - start) under `minimumDuration` -> `.tooShort`; over
    ///    `maximumDuration` -> `.tooLong`.
    /// i. Otherwise `.eligible` with the persisted session UUID string as the record ID (no
    ///    prefix, for both fixed and adaptive sessions), start from rule g, end = finishedAt
    ///    and no title.
    static func decide(_ s: HealthSessionSnapshot, now: Date) -> HealthTimingDecision {
        // a
        guard s.isCompleted else { return .skipped(.notCompleted) }
        // b
        if s.kind == .adHoc { return .skipped(.loggedAfterTheFact) }
        // c
        guard let finishedAt = s.finishedAt else { return .skipped(.missingFinishTime) }
        // d
        let allTimes = [s.createdAt, finishedAt] + s.completedSetTimes
        if allTimes.contains(where: { $0 < earliestPlausibleDate }) {
            return .skipped(.invalidTimestamps)
        }
        if finishedAt > now.addingTimeInterval(futureSkew) {
            return .skipped(.invalidTimestamps)
        }
        let latestAllowed = finishedAt.addingTimeInterval(clockSkew)
        if s.createdAt > latestAllowed {
            return .skipped(.invalidTimestamps)
        }
        if s.completedSetTimes.contains(where: { $0 > latestAllowed }) {
            return .skipped(.invalidTimestamps)
        }
        // e
        guard let firstSet = s.completedSetTimes.min(),
              let lastSet = s.completedSetTimes.max() else {
            return .skipped(.noSetTimes)
        }
        // f
        if finishedAt.timeIntervalSince(lastSet) > finishGapAllowance {
            return .skipped(.finishLongAfterLastSet)
        }
        // g
        let start: Date
        if s.createdAt <= firstSet && firstSet.timeIntervalSince(s.createdAt) <= startLeadAllowance {
            start = s.createdAt
        } else {
            start = firstSet
        }
        // h
        let duration = finishedAt.timeIntervalSince(start)
        if duration < minimumDuration { return .skipped(.tooShort) }
        if duration > maximumDuration { return .skipped(.tooLong) }
        // i
        return .eligible(LiftSessionRecord(id: s.id.uuidString, start: start, end: finishedAt))
    }
}

// MARK: - Settings

/// The single opt-in flag for saving workouts to Apple Health. Missing key means OFF.
struct AppleHealthSettings: @unchecked Sendable {
    static let enabledKey = "openlift.appleHealth.saveWorkouts"

    let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    static var standard: AppleHealthSettings { .init(defaults: .standard) }
}

// MARK: - Results

/// What happened to one finished session from the live completion hook.
enum AppleHealthLiveResult: Equatable, Sendable {
    case optedOut
    case unavailable
    case skipped(HealthSkipReason)
    case saved
    case alreadyInHealth
    case rejected(String)
    case failed(String)

    /// A label that is safe to log: no IDs, dates or error text.
    fileprivate var logLabel: String {
        switch self {
        case .optedOut: return "optedOut"
        case .unavailable: return "unavailable"
        case .skipped(let reason): return "skipped.\(reason.rawValue)"
        case .saved: return "saved"
        case .alreadyInHealth: return "alreadyInHealth"
        case .rejected: return "rejected"
        case .failed: return "failed"
        }
    }
}

/// What happened when the user flipped the Apple Health toggle.
enum AppleHealthEnableResult: Equatable, Sendable {
    case enabled
    case disabled
    case unavailable
    case denied
    case failed(String)
}

/// Summary of one backfill run.
struct AppleHealthBackfillReport: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case completed
        case optedOut
        case unavailable
        case failed(String)
    }

    var status: Status
    /// Completed sessions found.
    var considered: Int
    var saved: Int
    var alreadyInHealth: Int
    /// Sessions not sent, per reason. Drafts are not counted.
    var skipped: [HealthSkipReason: Int]
    /// Sessions the Health writer refused as invalid.
    var rejectedByWriter: Int
    /// Error descriptions only.
    var failures: [String]

    init(
        status: Status,
        considered: Int = 0,
        saved: Int = 0,
        alreadyInHealth: Int = 0,
        skipped: [HealthSkipReason: Int] = [:],
        rejectedByWriter: Int = 0,
        failures: [String] = []
    ) {
        self.status = status
        self.considered = considered
        self.saved = saved
        self.alreadyInHealth = alreadyInHealth
        self.skipped = skipped
        self.rejectedByWriter = rejectedByWriter
        self.failures = failures
    }

    var skippedTotal: Int {
        skipped.values.reduce(0, +)
    }

    var summaryLine: String {
        "Saved \(saved) · Already in Apple Health \(alreadyInHealth) · Not sent \(skippedTotal) · Failed \(failures.count)"
    }
}

// MARK: - Coordinator

/// Sends finished OpenLift sessions to Apple Health as strength workouts.
///
/// Deliberately not main-actor isolated: the adaptive completion hook runs in a
/// nonisolated context and calls `recordCompleted` synchronously.
final class AppleHealthSync: @unchecked Sendable {
    /// Swapped by tests.
    static var shared = AppleHealthSync()

    let settings: AppleHealthSettings
    let writer: HealthKitWorkoutWriter
    private let isHealthAvailable: @Sendable () -> Bool
    private let now: @Sendable () -> Date

    private let pendingLock = NSLock()
    private var pendingLiveSaves: [Task<AppleHealthLiveResult, Never>] = []
    /// Only the newest live saves are kept for draining, so the list cannot grow
    /// for the lifetime of the app.
    private static let pendingLimit = 64

    /// Logs reasons and outcomes only; never IDs, dates or exercise data.
    private static let log = Logger(subsystem: "OpenLift", category: "AppleHealth")

    init(
        settings: AppleHealthSettings = .standard,
        writer: HealthKitWorkoutWriter = HealthKitWorkoutWriter(),
        isHealthAvailable: @escaping @Sendable () -> Bool = { HealthKitWorkoutWriter.isAvailable },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.settings = settings
        self.writer = writer
        self.isHealthAvailable = isHealthAvailable
        self.now = now
    }

    // MARK: Live hook

    /// Called right after a completion has been saved. Decides synchronously, never
    /// throws, never blocks the caller, never asks for permission and never touches
    /// SwiftData. The actual Health write runs in a detached utility task.
    @discardableResult
    func recordCompleted(_ snapshot: HealthSessionSnapshot) -> Task<AppleHealthLiveResult, Never> {
        let task: Task<AppleHealthLiveResult, Never>
        if !settings.isEnabled {
            task = Self.finished(.optedOut)
        } else if !isHealthAvailable() {
            Self.log.info("Live save not sent: Apple Health unavailable")
            task = Self.finished(.unavailable)
        } else {
            switch HealthTimingPolicy.decide(snapshot, now: now()) {
            case .skipped(let reason):
                Self.log.info("Live save not sent: \(reason.rawValue, privacy: .public)")
                task = Self.finished(.skipped(reason))
            case .eligible(let record):
                let writer = self.writer
                task = Task.detached(priority: .utility) {
                    await AppleHealthSync.save(record, with: writer)
                }
            }
        }
        appendPending(task)
        return task
    }

    /// Waits for every live save started since the last drain, in order. For tests.
    func drainPendingLiveSaves() async -> [AppleHealthLiveResult] {
        let tasks = takePendingLiveSaves()
        var results: [AppleHealthLiveResult] = []
        for task in tasks {
            let value = await task.value
            results.append(value)
        }
        return results
    }

    // MARK: Toggle

    /// Turning off only stops new writes; nothing already in Apple Health is touched.
    /// Turning on is the only place that asks for HealthKit permission.
    func setEnabled(_ enabled: Bool) async -> AppleHealthEnableResult {
        guard enabled else {
            settings.isEnabled = false
            Self.log.info("Saving to Apple Health turned off")
            return .disabled
        }
        guard isHealthAvailable() else {
            settings.isEnabled = false
            return .unavailable
        }
        do {
            try await writer.requestAuthorization()
        } catch {
            settings.isEnabled = false
            Self.log.error("Apple Health authorization request failed")
            return .failed(error.localizedDescription)
        }
        let canSave = await writer.canSaveWorkouts()
        settings.isEnabled = canSave
        Self.log.info("Saving to Apple Health turned on: \(canSave ? "allowed" : "denied", privacy: .public)")
        return canSave ? .enabled : .denied
    }

    // MARK: Backfill

    /// Builds snapshots of every completed fixed, ad hoc and adaptive session.
    /// Must run on the actor that owns `modelContext` (the main actor for the app's context).
    static func completedSnapshots(modelContext: ModelContext) throws -> [HealthSessionSnapshot] {
        let sessions = try modelContext.fetch(FetchDescriptor<Session>())
        let setEntries = try modelContext.fetch(FetchDescriptor<SetEntry>())
        let adaptiveSessions = try modelContext.fetch(FetchDescriptor<AdaptiveWorkoutSession>())
        let adaptiveEntries = try modelContext.fetch(FetchDescriptor<AdaptiveSetEntry>())

        let entriesBySession = Dictionary(grouping: setEntries, by: { $0.sessionId })
        let adaptiveEntriesBySession = Dictionary(grouping: adaptiveEntries, by: { $0.adaptiveSessionId })

        var snapshots: [HealthSessionSnapshot] = []
        for session in sessions where session.status == .completed {
            snapshots.append(HealthSessionSnapshot(
                session: session,
                completedEntries: entriesBySession[session.id] ?? []
            ))
        }
        for session in adaptiveSessions where session.status == .completed {
            snapshots.append(HealthSessionSnapshot(
                adaptiveSession: session,
                completedEntries: adaptiveEntriesBySession[session.id] ?? []
            ))
        }
        return snapshots
    }

    /// Sends every eligible completed session. Repeatable: sessions already in Apple Health
    /// are counted under `alreadyInHealth` and not written again.
    func backfill(
        snapshots: [HealthSessionSnapshot],
        progress: ((Int, Int) -> Void)? = nil
    ) async -> AppleHealthBackfillReport {
        guard settings.isEnabled else {
            return AppleHealthBackfillReport(status: .optedOut)
        }
        guard isHealthAvailable() else {
            return AppleHealthBackfillReport(status: .unavailable)
        }

        let candidates = snapshots.filter { $0.isCompleted }
        let currentTime = now()
        var report = AppleHealthBackfillReport(status: .completed, considered: candidates.count)
        var records: [LiftSessionRecord] = []
        for snapshot in candidates {
            switch HealthTimingPolicy.decide(snapshot, now: currentTime) {
            case .eligible(let record):
                records.append(record)
            case .skipped(let reason):
                // Drafts are not candidates, so they are left out of the tally.
                guard reason != .notCompleted else { continue }
                report.skipped[reason, default: 0] += 1
            }
        }

        let writerReport = await writer.backfill(records, progress: progress)
        report.saved = writerReport.saved
        report.alreadyInHealth = writerReport.duplicates
        report.rejectedByWriter = writerReport.invalid
        report.failures = writerReport.failed.map { $0.errorDescription }

        Self.log.info("Backfill finished: considered \(report.considered, privacy: .public), saved \(report.saved, privacy: .public), already \(report.alreadyInHealth, privacy: .public), not sent \(report.skippedTotal, privacy: .public), rejected \(report.rejectedByWriter, privacy: .public), failed \(report.failures.count, privacy: .public)")
        return report
    }

    /// Reads snapshots from the main-actor context, then runs the snapshot backfill.
    @MainActor
    func backfill(
        modelContext: ModelContext,
        progress: ((Int, Int) -> Void)? = nil
    ) async -> AppleHealthBackfillReport {
        let snapshots: [HealthSessionSnapshot]
        do {
            snapshots = try Self.completedSnapshots(modelContext: modelContext)
        } catch {
            Self.log.error("Backfill could not read sessions")
            return AppleHealthBackfillReport(status: .failed(error.localizedDescription))
        }
        return await backfill(snapshots: snapshots, progress: progress)
    }

    // MARK: Private helpers

    private static func finished(_ result: AppleHealthLiveResult) -> Task<AppleHealthLiveResult, Never> {
        Task<AppleHealthLiveResult, Never> { result }
    }

    private static func save(_ record: LiftSessionRecord, with writer: HealthKitWorkoutWriter) async -> AppleHealthLiveResult {
        let result: AppleHealthLiveResult
        do {
            switch try await writer.save(record) {
            case .saved:
                result = .saved
            case .skippedDuplicate:
                result = .alreadyInHealth
            case .skippedInvalid(let reason):
                result = .rejected(reason)
            }
        } catch {
            result = .failed(error.localizedDescription)
        }
        log.info("Live save outcome: \(result.logLabel, privacy: .public)")
        return result
    }

    private func appendPending(_ task: Task<AppleHealthLiveResult, Never>) {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        pendingLiveSaves.append(task)
        let overflow = pendingLiveSaves.count - Self.pendingLimit
        if overflow > 0 {
            pendingLiveSaves.removeFirst(overflow)
        }
    }

    private func takePendingLiveSaves() -> [Task<AppleHealthLiveResult, Never>] {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        let tasks = pendingLiveSaves
        pendingLiveSaves.removeAll()
        return tasks
    }
}
