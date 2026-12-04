import XCTest
@testable import OpenLift

/// The Log tab outlives a single workout. A date captured when the tab was
/// created filed later workouts under the day the app was opened.
final class LogWorkoutDateTests: XCTestCase {
    private let opened = Date(timeIntervalSince1970: 1_796_177_477)   // app opened
    private var twoDaysLater: Date { opened.addingTimeInterval(2 * 86_400 - 900) }

    func testUntouchedDateIsTheTimeOfSavingNotTheTimeTheTabWasCreated() {
        let date = LogWorkoutDate()
        XCTAssertEqual(date.resolved(now: opened), opened)
        XCTAssertEqual(date.resolved(now: twoDaysLater), twoDaysLater)
    }

    func testChosenDateIsKeptUntilSaved() {
        var date = LogWorkoutDate()
        let backdated = opened.addingTimeInterval(-86_400)
        date.choose(backdated)
        XCTAssertEqual(date.resolved(now: twoDaysLater), backdated)
    }

    func testAfterASaveTheNextWorkoutDefaultsToItsOwnTime() {
        var date = LogWorkoutDate()
        date.choose(opened.addingTimeInterval(-86_400))
        date.reset()
        XCTAssertEqual(date.resolved(now: twoDaysLater), twoDaysLater)
    }

    func testDefaultResolvesToTheCurrentClock() {
        let before = Date()
        let resolved = LogWorkoutDate().resolved()
        XCTAssertGreaterThanOrEqual(resolved, before)
        XCTAssertLessThanOrEqual(resolved, Date())
    }
}
