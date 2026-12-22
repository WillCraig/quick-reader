import XCTest
@testable import RsvpEngine

final class ORPTests: XCTestCase {
    func testShortWordsAnchorOnFirstLetter() {
        XCTAssertEqual(ORP.orpIndex(for: "a"), 0)
        XCTAssertEqual(ORP.orpIndex(for: "to"), 0)
        XCTAssertEqual(ORP.orpIndex(for: "the"), 0)
        XCTAssertEqual(ORP.orpCharacter(in: "the"), "t")
    }

    func testLengthFourAndFiveAnchorOnSecondLetter() {
        XCTAssertEqual(ORP.orpIndex(for: "read"), 1)
        XCTAssertEqual(ORP.orpCharacter(in: "read"), "e")
        XCTAssertEqual(ORP.orpIndex(for: "house"), 1)
        XCTAssertEqual(ORP.orpCharacter(in: "house"), "o")
    }

    func testLengthSixToEightAnchorOnThirdLetter() {
        XCTAssertEqual(ORP.orpIndex(for: "reading"), 2)
        XCTAssertEqual(ORP.orpCharacter(in: "reading"), "a")
        XCTAssertEqual(ORP.orpIndex(for: "elephant"), 2)
        XCTAssertEqual(ORP.orpCharacter(in: "elephant"), "e")
    }

    func testLengthNineToTwelveAnchorOnFourthLetter() {
        XCTAssertEqual(ORP.orpIndex(for: "friendship"), 3)
        XCTAssertEqual(ORP.orpCharacter(in: "friendship"), "e")
        XCTAssertEqual(ORP.orpIndex(for: "abcdefghijkl"), 3)
    }

    func testLengthThirteenPlusAnchorsOnFifthLetter() {
        XCTAssertEqual(ORP.orpIndex(for: "extraordinarily"), 4)
        XCTAssertEqual(ORP.orpCharacter(in: "extraordinarily"), "a")
    }

    func testLongGermanCompoundCapsAtFifthLetter() {
        let word = "Donaudampfschifffahrtsgesellschaft"
        XCTAssertGreaterThan(word.count, 20)
        XCTAssertEqual(ORP.orpIndex(for: word), 4)
        XCTAssertEqual(ORP.orpCharacter(in: word), "u")
        XCTAssertEqual(ORP.orpIndex(for: "Bundesrepublik"), 4)
    }

    func testORPNeverExceedsCapOrWordLength() {
        for length in 1...40 {
            let word = String(repeating: "a", count: length)
            let index = ORP.orpIndex(for: word)
            XCTAssertLessThanOrEqual(index, 4, "length \(length)")
            XCTAssertLessThan(index, length, "length \(length)")
        }
    }

    func testLeadingAndTrailingPunctuationShiftsIndex() {
        let word = "\"hello,\""
        XCTAssertEqual(ORP.orpIndex(for: word), 2)
        XCTAssertEqual(ORP.orpCharacter(in: word), "e")
    }

    func testORPNeverLandsOnPunctuationInsideNumber() {
        XCTAssertEqual(ORP.orpIndex(for: "1,000"), 2)
        XCTAssertEqual(ORP.orpCharacter(in: "1,000"), "0")
    }

    func testORPSkipsApostrophe() {
        XCTAssertEqual(ORP.orpIndex(for: "don't"), 1)
        XCTAssertEqual(ORP.orpCharacter(in: "don't"), "o")
    }

    func testEmptyAndPunctuationOnlyWords() {
        XCTAssertEqual(ORP.orpIndex(for: ""), 0)
        XCTAssertNil(ORP.orpCharacter(in: ""))
        XCTAssertEqual(ORP.orpIndex(for: "—"), 0)
        XCTAssertNil(ORP.orpCharacter(in: "—"))
        XCTAssertNil(ORP.orpCharacter(in: "..."))
    }

    func testSingleCJKCharacter() {
        XCTAssertEqual(ORP.orpIndex(for: "世"), 0)
        XCTAssertEqual(ORP.orpCharacter(in: "世"), "世")
    }
}
