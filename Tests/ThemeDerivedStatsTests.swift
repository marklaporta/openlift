import XCTest
@testable import OpenLift

/// The delight layer only derives numbers from existing history. These pin
/// the two derivations that make a claim to the lifter: the week streak and
/// whether a logged set beat last time.
final class ThemeDerivedStatsTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        calendar.firstWeekday = 2
        return calendar
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 18) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    func testWeekStripMarksTrainedDaysAndToday() {
        // Wednesday 9 Dec 2026; trained Monday and Wednesday of that week.
        let now = date(2026, 12, 9)
        let result = TrainingConsistency.make(
            completedDates: [date(2026, 12, 7), date(2026, 12, 9, hour: 7)],
            now: now,
            calendar: calendar
        )

        XCTAssertEqual(result.week.count, 7)
        XCTAssertEqual(result.week.map(\.trained), [true, false, true, false, false, false, false])
        XCTAssertEqual(result.week.map(\.isToday), [false, false, true, false, false, false, false])
        XCTAssertEqual(result.sessionsThisWeek, 2)
        XCTAssertEqual(result.weekStreak, 1)
    }

    func testStreakCountsConsecutiveWeeksAndRestDaysDoNotBreakIt() {
        let now = date(2026, 12, 9)
        let result = TrainingConsistency.make(
            completedDates: [date(2026, 12, 8), date(2026, 12, 1), date(2026, 11, 27), date(2026, 11, 10)],
            now: now,
            calendar: calendar
        )

        // This week, last week and the week of 23 Nov; 16 Nov is the gap.
        XCTAssertEqual(result.weekStreak, 3)
    }

    func testUntrainedCurrentWeekDoesNotBreakLastWeeksStreak() {
        // Monday morning before training: last week's run is still alive.
        let now = date(2026, 12, 7, hour: 8)
        let result = TrainingConsistency.make(
            completedDates: [date(2026, 12, 3), date(2026, 11, 25)],
            now: now,
            calendar: calendar
        )

        XCTAssertEqual(result.sessionsThisWeek, 0)
        XCTAssertEqual(result.weekStreak, 2)
    }

    func testNoHistoryHasNoStreak() {
        let result = TrainingConsistency.make(completedDates: [], now: date(2026, 12, 9), calendar: calendar)
        XCTAssertEqual(result.weekStreak, 0)
        XCTAssertEqual(result.sessionsThisWeek, 0)
    }

    func testSetImprovementRequiresMoreLoadOrMoreRepsAtTheSameLoad() {
        XCTAssertEqual(
            SetImprovement.evaluate(weight: 50, reps: 12, previousWeight: 45, previousReps: 12),
            .weight(5)
        )
        XCTAssertEqual(
            SetImprovement.evaluate(weight: 45, reps: 13, previousWeight: 45, previousReps: 12),
            .reps(1)
        )
        // Heavier but fewer reps is a trade, not a clear win.
        XCTAssertNil(SetImprovement.evaluate(weight: 50, reps: 10, previousWeight: 45, previousReps: 12))
        // Matching last time is not beating it.
        XCTAssertNil(SetImprovement.evaluate(weight: 45, reps: 12, previousWeight: 45, previousReps: 12))
        // Lighter never counts, whatever the reps.
        XCTAssertNil(SetImprovement.evaluate(weight: 40, reps: 20, previousWeight: 45, previousReps: 12))
        // No usable previous row, no claim.
        XCTAssertNil(SetImprovement.evaluate(weight: 45, reps: 12, previousWeight: 0, previousReps: 0))
    }

    func testSetImprovementLabels() {
        XCTAssertEqual(SetImprovement.weight(2.5).label, "+2.5")
        XCTAssertEqual(SetImprovement.weight(5).label, "+5")
        XCTAssertEqual(SetImprovement.reps(1).label, "+1 rep")
        XCTAssertEqual(SetImprovement.reps(3).label, "+3 reps")
    }
}
