//
//  HealthKitWorkoutWriterTests.swift
//  OpenLiftHealth
//
//  Unit tests for HealthKitWorkoutWriter using a fake WorkoutStore.
//  They do not touch HKHealthStore, so they run on any simulator.
//

import XCTest
import HealthKit
// Change `OpenLift` to the module name of the target that contains
// HealthKitWorkoutWriter.swift (usually the app's product module name).
@testable import OpenLift

private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

private enum FakeError: Error {
    case saveFailed
}

private final class FakeWorkoutStore: WorkoutStore, @unchecked Sendable {
    var isHealthDataAvailable = true
    var isSharingAuthorized = true
    var existingExternalIDs: Set<String> = []
    var failingExternalIDs: Set<String> = []
    private(set) var savedDrafts: [StrengthWorkoutDraft] = []
    private(set) var authorizationRequests = 0

    var savedIDs: [String] { savedDrafts.map(\.externalID) }

    func requestAuthorization() async throws {
        authorizationRequests += 1
    }

    func containsWorkout(withExternalID externalID: String) async throws -> Bool {
        existingExternalIDs.contains(externalID) || savedDrafts.contains { $0.externalID == externalID }
    }

    func saveStrengthWorkout(_ draft: StrengthWorkoutDraft) async throws {
        if failingExternalIDs.contains(draft.externalID) {
            throw FakeError.saveFailed
        }
        savedDrafts.append(draft)
    }
}

final class HealthKitWorkoutWriterTests: XCTestCase {

    private var store: FakeWorkoutStore!
    private var writer: HealthKitWorkoutWriter!

    override func setUp() {
        super.setUp()
        store = FakeWorkoutStore()
        writer = HealthKitWorkoutWriter(store: store, now: { fixedNow })
    }

    override func tearDown() {
        writer = nil
        store = nil
        super.tearDown()
    }

    /// A session that ends `endsAgo` seconds before `fixedNow` and lasts `duration` seconds.
    private func session(_ id: String,
                         endsAgo: TimeInterval = 3600,
                         duration: TimeInterval = 3600,
                         title: String? = nil) -> LiftSessionRecord {
        let end = fixedNow.addingTimeInterval(-endsAgo)
        return LiftSessionRecord(id: id, start: end.addingTimeInterval(-duration), end: end, title: title)
    }

    // MARK: Validation

    func testEndBeforeStartIsSkippedAsInvalid() async throws {
        let s = LiftSessionRecord(id: "a",
                                  start: fixedNow.addingTimeInterval(-600),
                                  end: fixedNow.addingTimeInterval(-1200))
        let outcome = try await writer.save(s)
        guard case .skippedInvalid = outcome else {
            return XCTFail("Expected skippedInvalid, got \(outcome)")
        }
        XCTAssertTrue(store.savedIDs.isEmpty)
    }

    func testEndEqualToStartIsSkippedAsInvalid() async throws {
        let s = LiftSessionRecord(id: "a", start: fixedNow.addingTimeInterval(-600), end: fixedNow.addingTimeInterval(-600))
        let outcome = try await writer.save(s)
        guard case .skippedInvalid = outcome else {
            return XCTFail("Expected skippedInvalid, got \(outcome)")
        }
    }

    func testLongerThanSixHoursIsSkippedAsInvalid() async throws {
        let outcome = try await writer.save(session("long", duration: 6 * 3600 + 1))
        guard case .skippedInvalid = outcome else {
            return XCTFail("Expected skippedInvalid, got \(outcome)")
        }
        XCTAssertTrue(store.savedIDs.isEmpty)
    }

    func testExactlySixHoursIsSaved() async throws {
        let outcome = try await writer.save(session("six", duration: 6 * 3600))
        XCTAssertEqual(outcome, .saved)
    }

    func testEndMoreThanFiveMinutesInFutureIsSkippedAsInvalid() async throws {
        let outcome = try await writer.save(session("future", endsAgo: -6 * 60, duration: 1800))
        guard case .skippedInvalid = outcome else {
            return XCTFail("Expected skippedInvalid, got \(outcome)")
        }
        XCTAssertTrue(store.savedIDs.isEmpty)
    }

    func testEndWithinFiveMinuteSkewIsSaved() async throws {
        let outcome = try await writer.save(session("skew", endsAgo: -4 * 60, duration: 1800))
        XCTAssertEqual(outcome, .saved)
    }

    func testEmptyIDIsSkippedAsInvalid() async throws {
        let outcome = try await writer.save(session("  "))
        guard case .skippedInvalid = outcome else {
            return XCTFail("Expected skippedInvalid, got \(outcome)")
        }
    }

    func testInvalidSessionDoesNotThrowEvenWhenUnavailable() async throws {
        store.isHealthDataAvailable = false
        let outcome = try await writer.save(session("long", duration: 7 * 3600))
        guard case .skippedInvalid = outcome else {
            return XCTFail("Expected skippedInvalid, got \(outcome)")
        }
    }

    // MARK: Save mapping and errors

    func testSaveMapsFieldsAndDropsTitle() async throws {
        let untitled = session("u")
        let titled = session("t", endsAgo: 7200, title: "Push Day")
        _ = try await writer.save(untitled)
        _ = try await writer.save(titled)

        XCTAssertEqual(store.savedDrafts, [
            StrengthWorkoutDraft(externalID: "u", start: untitled.start, end: untitled.end),
            StrengthWorkoutDraft(externalID: "t", start: titled.start, end: titled.end)
        ])
    }

    func testMetadataAlwaysUsesOpenLiftBrandAndNoTitle() {
        let titled = session("t", title: "Push Day")
        let metadata = HealthKitWorkoutStore.metadata(for: HealthKitWorkoutWriter.draft(for: titled))

        XCTAssertEqual(Set(metadata.keys),
                       [HKMetadataKeyExternalUUID, HKMetadataKeyIndoorWorkout, HKMetadataKeyWorkoutBrandName])
        XCTAssertEqual(metadata[HKMetadataKeyWorkoutBrandName] as? String, "OpenLift")
        XCTAssertEqual(metadata[HKMetadataKeyExternalUUID] as? String, "t")
        XCTAssertEqual(metadata[HKMetadataKeyIndoorWorkout] as? Bool, true)
        XCTAssertFalse(metadata.values.contains { ($0 as? String)?.contains("Push Day") == true })
    }

    func testUnavailableThrows() async {
        store.isHealthDataAvailable = false
        do {
            _ = try await writer.save(session("a"))
            XCTFail("Expected unavailable error")
        } catch HealthKitWriterError.unavailable {
            // expected
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testNotAuthorizedThrows() async {
        store.isSharingAuthorized = false
        do {
            _ = try await writer.save(session("a"))
            XCTFail("Expected notAuthorized error")
        } catch HealthKitWriterError.notAuthorized {
            // expected
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertTrue(store.savedIDs.isEmpty)
    }

    func testStoreFailureIsWrappedAsUnderlying() async {
        store.failingExternalIDs = ["a"]
        do {
            _ = try await writer.save(session("a"))
            XCTFail("Expected underlying error")
        } catch HealthKitWriterError.underlying {
            // expected
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    // MARK: Duplicates

    func testExistingWorkoutIsSkippedAsDuplicate() async throws {
        store.existingExternalIDs = ["dup"]
        let outcome = try await writer.save(session("dup"))
        XCTAssertEqual(outcome, .skippedDuplicate)
        XCTAssertTrue(store.savedIDs.isEmpty)
    }

    func testSavingSameSessionTwiceSkipsSecond() async throws {
        let s = session("once")
        let first = try await writer.save(s)
        let second = try await writer.save(s)
        XCTAssertEqual(first, .saved)
        XCTAssertEqual(second, .skippedDuplicate)
        XCTAssertEqual(store.savedIDs, ["once"])
    }

    // MARK: Backfill

    func testBackfillTwiceDoesNotDoubleSave() async {
        let sessions = [session("a", endsAgo: 30_000), session("b", endsAgo: 20_000), session("c", endsAgo: 10_000)]

        let first = await writer.backfill(sessions, progress: nil)
        XCTAssertEqual(first.total, 3)
        XCTAssertEqual(first.saved, 3)
        XCTAssertEqual(first.duplicates, 0)
        XCTAssertTrue(first.failed.isEmpty)

        let second = await writer.backfill(sessions, progress: nil)
        XCTAssertEqual(second.saved, 0)
        XCTAssertEqual(second.duplicates, 3)
        XCTAssertTrue(second.failed.isEmpty)

        XCTAssertEqual(store.savedIDs.count, 3)
    }

    func testBackfillProcessesOldestFirstAndReportsProgress() async {
        let newest = session("newest", endsAgo: 1_000)
        let oldest = session("oldest", endsAgo: 100_000)
        let middle = session("middle", endsAgo: 50_000)
        var progressCalls: [(Int, Int)] = []

        let report = await writer.backfill([newest, oldest, middle]) { done, total in
            progressCalls.append((done, total))
        }

        XCTAssertEqual(report.saved, 3)
        XCTAssertEqual(store.savedIDs, ["oldest", "middle", "newest"])
        XCTAssertEqual(progressCalls.map { $0.0 }, [1, 2, 3])
        XCTAssertEqual(progressCalls.map { $0.1 }, [3, 3, 3])
    }

    func testOneFailingSessionDoesNotStopBackfill() async {
        store.failingExternalIDs = ["bad"]
        let sessions = [session("first", endsAgo: 30_000), session("bad", endsAgo: 20_000), session("last", endsAgo: 10_000)]

        let report = await writer.backfill(sessions, progress: nil)

        XCTAssertEqual(report.saved, 2)
        XCTAssertEqual(report.failed.map(\.id), ["bad"])
        XCTAssertFalse(report.failed[0].errorDescription.isEmpty)
        XCTAssertEqual(store.savedIDs, ["first", "last"])
    }

    func testBackfillCountsInvalidAndInBatchDuplicates() async {
        let good = session("good", endsAgo: 20_000)
        let repeated = session("good", endsAgo: 20_000)
        let tooLong = session("long", endsAgo: 10_000, duration: 8 * 3600)

        let report = await writer.backfill([good, repeated, tooLong], progress: nil)

        XCTAssertEqual(report.saved, 1)
        XCTAssertEqual(report.duplicates, 1)
        XCTAssertEqual(report.invalid, 1)
        XCTAssertEqual(store.savedIDs, ["good"])
    }

    func testBackfillWhenNotAuthorizedRecordsFailuresWithoutSaving() async {
        store.isSharingAuthorized = false
        let report = await writer.backfill([session("a", endsAgo: 2_000), session("b")], progress: nil)
        XCTAssertEqual(report.failed.count, 2)
        XCTAssertTrue(store.savedIDs.isEmpty)
    }

    // MARK: Authorization

    func testRequestAuthorizationCallsStore() async throws {
        try await writer.requestAuthorization()
        XCTAssertEqual(store.authorizationRequests, 1)
    }

    func testRequestAuthorizationThrowsWhenUnavailable() async {
        store.isHealthDataAvailable = false
        do {
            try await writer.requestAuthorization()
            XCTFail("Expected unavailable error")
        } catch HealthKitWriterError.unavailable {
            // expected
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertEqual(store.authorizationRequests, 0)
    }
}
