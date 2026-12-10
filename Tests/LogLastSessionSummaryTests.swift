import XCTest
@testable import OpenLift

/// The Log tab shows what was done the last time the selected exercise was
/// trained. These pin the text it derives from one completed effort.
final class LogLastSessionSummaryTests: XCTestCase {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 18) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func effort(on date: Date, sets: [(Int, Double, Int)]) -> ExerciseEffort {
        ExerciseEffort(
            id: UUID().uuidString,
            date: date,
            cycleName: "Strength Training",
            dayLabel: "Upper Body",
            sets: sets.map { ExerciseEffortSet(setIndex: $0.0, weight: $0.1, reps: $0.2) }
        )
    }

    func testListsEverySetInOrderWithTheDate() {
        let summary = LogLastSessionSummary.make(
            // Stored out of order on purpose: the row must read set 1 first.
            effort: effort(on: date(2026, 12, 6), sets: [(2, 50, 11), (1, 50, 12), (3, 47.5, 10)]),
            exerciseId: UUID(),
            exerciseName: "Flat DB Press",
            now: date(2026, 12, 9),
            calendar: calendar
        )

        XCTAssertTrue(summary.hasHistory)
        XCTAssertEqual(summary.detail, "50 × 12 · 50 × 11 · 47.5 × 10")
        XCTAssertTrue(summary.title.hasPrefix("Last session · "), summary.title)
        XCTAssertTrue(summary.title.hasSuffix(" · 3 days ago"), summary.title)
        XCTAssertTrue(summary.title.contains("Dec 6"), summary.title)
        XCTAssertNil(summary.setup)
    }

    func testNoHistorySaysSoAndIsNotTappable() {
        let summary = LogLastSessionSummary.make(
            effort: nil, exerciseId: UUID(), exerciseName: "Arnold Lateral Raise",
            now: date(2026, 12, 9), calendar: calendar
        )

        XCTAssertFalse(summary.hasHistory)
        XCTAssertEqual(summary.title, "Last session")
        XCTAssertEqual(summary.detail, "Nothing logged for this exercise yet")
    }

    func testRelativeDayUsesCalendarDaysNotElapsedHours() {
        let now = date(2026, 12, 9, hour: 7)
        // 11 PM the night before is "Yesterday" although only 8 hours passed.
        XCTAssertEqual(
            LogLastSessionSummary.relativeDay(date(2026, 12, 8, hour: 23), now: now, calendar: calendar),
            "Yesterday"
        )
        XCTAssertEqual(
            LogLastSessionSummary.relativeDay(date(2026, 12, 9, hour: 6), now: now, calendar: calendar),
            "Today"
        )
        // Past two weeks the day count stops helping; the date stands alone.
        let old = LogLastSessionSummary.relativeDay(date(2026, 11, 1), now: now, calendar: calendar)
        XCTAssertFalse(old.contains("days ago"), old)
        XCTAssertTrue(old.contains("Nov 1"), old)
    }
}
