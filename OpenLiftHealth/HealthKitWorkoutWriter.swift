//
//  HealthKitWorkoutWriter.swift
//  OpenLiftHealth
//
//  Saves finished OpenLift strength sessions to Apple Health as workouts and
//  backfills past sessions. Writes workouts only: no energy, heart-rate or any
//  other estimated samples, because OpenLift has no measured values for them.
//  Session titles are not written to Health; the brand name is always "OpenLift".
//
//  Target: iOS 16+, Swift 5.9. No third-party dependencies.
//

import Foundation
import HealthKit

// MARK: - Public model

/// App-agnostic description of one finished lifting session.
/// OpenLift maps its own session type to this struct.
public struct LiftSessionRecord: Hashable, Sendable {
    /// Stable, persistent session identifier. Must be the same on every launch;
    /// it is stored in Health as `HKMetadataKeyExternalUUID` for duplicate detection.
    public var id: String
    public var start: Date
    public var end: Date
    /// For OpenLift's own use only. It is NOT written to Apple Health.
    public var title: String?

    public init(id: String, start: Date, end: Date, title: String? = nil) {
        self.id = id
        self.start = start
        self.end = end
        self.title = title
    }
}

/// Result of saving one session. Validation problems are reported here, not thrown.
public enum SaveOutcome: Equatable, Sendable {
    case saved
    case skippedDuplicate
    case skippedInvalid(reason: String)
}

/// Summary of a backfill run.
public struct BackfillReport: Sendable {
    public struct Failure: Equatable, Sendable {
        public let id: String
        public let errorDescription: String
    }

    /// Number of sessions passed in.
    public internal(set) var total: Int
    public internal(set) var saved: Int = 0
    public internal(set) var duplicates: Int = 0
    public internal(set) var invalid: Int = 0
    public internal(set) var failed: [Failure] = []

    init(total: Int) {
        self.total = total
    }
}

/// What the store is asked to write. Built by the writer so the field mapping is testable.
/// It deliberately has no title: the session title is never written to Health.
public struct StrengthWorkoutDraft: Equatable, Sendable {
    /// Value for `HKMetadataKeyWorkoutBrandName` on every workout OpenLift writes.
    public static let brandName = "OpenLift"

    public let externalID: String
    public let start: Date
    public let end: Date

    public init(externalID: String, start: Date, end: Date) {
        self.externalID = externalID
        self.start = start
        self.end = end
    }
}

// MARK: - Errors

public enum HealthKitWriterError: Error, LocalizedError {
    /// Health data is not available on this device (for example some iPads).
    case unavailable
    /// The user has not allowed OpenLift to save workouts (denied or not asked yet).
    case notAuthorized
    /// Any other HealthKit or system failure.
    case underlying(Error)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Apple Health is not available on this device."
        case .notAuthorized:
            return "OpenLift is not allowed to save workouts to Apple Health. You can allow it in Health > Sharing > Apps > OpenLift."
        case .underlying(let error):
            return "Apple Health error: \(error.localizedDescription)"
        }
    }

    static func wrap(_ error: Error) -> HealthKitWriterError {
        if let own = error as? HealthKitWriterError {
            return own
        }
        if let hkError = error as? HKError {
            switch hkError.code {
            case .errorAuthorizationDenied, .errorAuthorizationNotDetermined:
                return .notAuthorized
            case .errorHealthDataUnavailable:
                return .unavailable
            default:
                break
            }
        }
        return .underlying(error)
    }
}

// MARK: - Store abstraction

/// The HealthKit operations the writer needs. The live implementation is
/// `HealthKitWorkoutStore`; tests use a fake.
public protocol WorkoutStore: Sendable {
    /// `HKHealthStore.isHealthDataAvailable()`.
    var isHealthDataAvailable: Bool { get }
    /// True only if the user allowed OpenLift to save workouts.
    var isSharingAuthorized: Bool { get }
    /// Requests share + read access for the workout type only.
    func requestAuthorization() async throws
    /// True if a workout written by this app carries `externalID` as its external UUID.
    ///
    /// Works even if the user denies read access for Workouts: Apple's HealthKit
    /// authorization docs say that when read access is denied, queries return only
    /// the samples this app saved itself. So no local list of saved IDs is needed.
    /// On-device confirmation: INTEGRATION.md, test plan step 8.9.
    func containsWorkout(withExternalID externalID: String) async throws -> Bool
    /// Writes one strength workout.
    func saveStrengthWorkout(_ draft: StrengthWorkoutDraft) async throws
}

/// Live `WorkoutStore` backed by `HKHealthStore`.
public final class HealthKitWorkoutStore: WorkoutStore, @unchecked Sendable {
    // HKHealthStore is documented as thread-safe; this class holds no other mutable state.
    private let healthStore: HKHealthStore

    public init(healthStore: HKHealthStore = HKHealthStore()) {
        self.healthStore = healthStore
    }

    public var isHealthDataAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    public var isSharingAuthorized: Bool {
        healthStore.authorizationStatus(for: HKObjectType.workoutType()) == .sharingAuthorized
    }

    public func requestAuthorization() async throws {
        let workoutType = HKObjectType.workoutType()
        // Share: workouts only. Read: workouts only, used just for the duplicate check.
        try await healthStore.requestAuthorization(toShare: [workoutType], read: [workoutType])
    }

    // Duplicate check without a local ID list. Apple's HealthKit authorization docs:
    // when read access is denied, queries return only the samples the app itself saved.
    // This query only asks for OpenLift's own workouts (HKSource.default()), so it
    // gives the same answer whether or not read access was granted.
    // Confirmed on device by INTEGRATION.md, test plan step 8.9.
    public func containsWorkout(withExternalID externalID: String) async throws -> Bool {
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID,
                                        allowedValues: [externalID])
        ])
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.workout(predicate)],
            sortDescriptors: [],
            limit: 1
        )
        let results = try await descriptor.result(for: healthStore)
        return !results.isEmpty
    }

    public func saveStrengthWorkout(_ draft: StrengthWorkoutDraft) async throws {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .traditionalStrengthTraining
        configuration.locationType = .indoor

        let builder = HKWorkoutBuilder(healthStore: healthStore,
                                       configuration: configuration,
                                       device: HKDevice.local())

        do {
            try await builder.beginCollection(at: draft.start)
            try await builder.endCollection(at: draft.end)
            try await builder.addMetadata(Self.metadata(for: draft))
            // Only the workout itself is written; no samples are added.
            _ = try await builder.finishWorkout()
        } catch {
            builder.discardWorkout()
            throw error
        }
    }

    /// Metadata written with every workout (internal for tests). The brand name is
    /// always "OpenLift"; the session title is never included.
    static func metadata(for draft: StrengthWorkoutDraft) -> [String: Any] {
        [
            HKMetadataKeyExternalUUID: draft.externalID,
            HKMetadataKeyIndoorWorkout: true,
            HKMetadataKeyWorkoutBrandName: StrengthWorkoutDraft.brandName
        ]
    }
}

// MARK: - Writer

/// Saves OpenLift sessions to Apple Health. Keep one shared instance in the app
/// so concurrent saves of the same session are de-duplicated.
public actor HealthKitWorkoutWriter {

    /// Longest session accepted (6 hours).
    public static let maximumDuration: TimeInterval = 6 * 60 * 60
    /// How far in the future a session end may be (clock skew allowance, 5 minutes).
    public static let allowedFutureSkew: TimeInterval = 5 * 60

    /// `HKHealthStore.isHealthDataAvailable()`.
    public static var isAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    private let store: any WorkoutStore
    private let now: @Sendable () -> Date
    private var inFlightIDs: Set<String> = []

    public init(store: any WorkoutStore = HealthKitWorkoutStore(),
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
    }

    // MARK: Authorization

    /// Shows the Health permission sheet (only the first time; later calls return
    /// immediately). Call from the "Save workouts to Apple Health" toggle.
    public func requestAuthorization() async throws {
        guard store.isHealthDataAvailable else {
            throw HealthKitWriterError.unavailable
        }
        do {
            try await store.requestAuthorization()
        } catch {
            throw HealthKitWriterError.wrap(error)
        }
    }

    /// True if Health is available and the user allowed OpenLift to save workouts.
    public func canSaveWorkouts() -> Bool {
        store.isHealthDataAvailable && store.isSharingAuthorized
    }

    // MARK: Save

    /// Saves one finished session. Invalid sessions and duplicates are skipped,
    /// not thrown. Throws `HealthKitWriterError` for availability, authorization
    /// and HealthKit failures.
    public func save(_ session: LiftSessionRecord) async throws -> SaveOutcome {
        if let reason = Self.validationFailure(for: session, now: now()) {
            return .skippedInvalid(reason: reason)
        }
        guard store.isHealthDataAvailable else {
            throw HealthKitWriterError.unavailable
        }
        guard store.isSharingAuthorized else {
            throw HealthKitWriterError.notAuthorized
        }
        // Another save of the same session is already running on this actor.
        guard !inFlightIDs.contains(session.id) else {
            return .skippedDuplicate
        }
        inFlightIDs.insert(session.id)
        defer { inFlightIDs.remove(session.id) }

        do {
            if try await store.containsWorkout(withExternalID: session.id) {
                return .skippedDuplicate
            }
            try await store.saveStrengthWorkout(Self.draft(for: session))
            return .saved
        } catch {
            throw HealthKitWriterError.wrap(error)
        }
    }

    // MARK: Backfill

    /// Saves past sessions oldest first, one at a time. A failure on one session
    /// is recorded and the rest continue. Safe to run repeatedly: sessions already
    /// in Health are counted as duplicates. `progress(done, total)` is called after
    /// each session on this actor, not the main thread.
    public func backfill(_ sessions: [LiftSessionRecord],
                         progress: ((Int, Int) -> Void)? = nil) async -> BackfillReport {
        let ordered = sessions.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        var report = BackfillReport(total: ordered.count)
        var handledIDs = Set<String>()

        for (index, session) in ordered.enumerated() {
            if Task.isCancelled { break }

            if handledIDs.contains(session.id) {
                report.duplicates += 1
            } else {
                do {
                    switch try await save(session) {
                    case .saved:
                        report.saved += 1
                        handledIDs.insert(session.id)
                    case .skippedDuplicate:
                        report.duplicates += 1
                        handledIDs.insert(session.id)
                    case .skippedInvalid:
                        report.invalid += 1
                    }
                } catch {
                    report.failed.append(.init(id: session.id,
                                               errorDescription: error.localizedDescription))
                }
            }
            progress?(index + 1, ordered.count)
        }
        return report
    }

    // MARK: Helpers (internal for tests)

    /// Returns a reason if the session must not be written, otherwise nil.
    static func validationFailure(for session: LiftSessionRecord, now: Date) -> String? {
        if session.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Session has no ID."
        }
        guard session.end > session.start else {
            return "Session ends before or when it starts."
        }
        if session.end.timeIntervalSince(session.start) > maximumDuration {
            return "Session is longer than 6 hours."
        }
        if session.end.timeIntervalSince(now) > allowedFutureSkew {
            return "Session ends more than 5 minutes in the future."
        }
        return nil
    }

    /// Maps a session to what is written. `session.title` is intentionally not
    /// used: it stays in OpenLift and is never written to Health.
    static func draft(for session: LiftSessionRecord) -> StrengthWorkoutDraft {
        StrengthWorkoutDraft(externalID: session.id,
                             start: session.start,
                             end: session.end)
    }
}
