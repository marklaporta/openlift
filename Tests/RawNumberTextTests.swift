import XCTest
@testable import OpenLift

/// Log and Adaptive number fields keep raw text while typing. A half-typed
/// decimal must parse to the same value as the digits before it, so the field
/// sees no disagreement with the model and never reformats "47." to "47".
final class RawNumberTextTests: XCTestCase {
    private let us = Locale(identifier: "en_US")
    private let de = Locale(identifier: "de_DE")

    func testTrailingDecimalPointParsesLikeTheWholeNumber() {
        XCTAssertEqual(RawNumberText.weight("47", locale: us), .value(47))
        XCTAssertEqual(RawNumberText.weight("47.", locale: us), .value(47))
        XCTAssertEqual(RawNumberText.weight("47.5", locale: us), .value(47.5))
        XCTAssertEqual(RawNumberText.weight("135.5", locale: us), .value(135.5))
    }

    func testEmptyGroupedAndInvalidWeights() {
        XCTAssertEqual(RawNumberText.weight("", locale: us), .empty)
        XCTAssertEqual(RawNumberText.weight("  ", locale: us), .empty)
        // A formatted prefill such as "1,355" must stay editable.
        XCTAssertEqual(RawNumberText.weight("1,355", locale: us), .value(1355))
        XCTAssertEqual(RawNumberText.weight("1.2.3", locale: us), .invalid)
        XCTAssertEqual(RawNumberText.weight("-5", locale: us), .invalid)
        XCTAssertEqual(RawNumberText.weight("abc", locale: us), .invalid)
    }

    func testLocaleDecimalSeparator() {
        XCTAssertEqual(RawNumberText.weight("47,5", locale: de), .value(47.5))
        XCTAssertEqual(RawNumberText.weight("47,", locale: de), .value(47))
    }

    func testReps() {
        XCTAssertEqual(RawNumberText.reps("", locale: us), .empty)
        XCTAssertEqual(RawNumberText.reps("10", locale: us), .value(10))
        XCTAssertEqual(RawNumberText.reps("1,000", locale: us), .value(1000))
        XCTAssertEqual(RawNumberText.reps("9.5", locale: us), .invalid)
        XCTAssertEqual(RawNumberText.reps("x", locale: us), .invalid)
    }
}
