import Foundation
import SwiftData
import Testing
import RsvpEngine
@testable import QuickReader

// MARK: - ReadingTimeFormat

@Suite("ReadingTimeFormat rounding boundary")
struct ReadingTimeFormatTests {
    @Test("59.6 min rounds to 1 h")
    func fiftyNinePointSixMinRoundsTo1h() {
        #expect(ReadingTimeFormat.text(minutes: 59.6) == "1 h")
    }

    @Test("59.4 min stays 59 min")
    func fiftyNinePointFourMinStays59Min() {
        #expect(ReadingTimeFormat.text(minutes: 59.4) == "59 min")
    }

    @Test("60.0 min is 1 h")
    func sixtyMinIs1h() {
        #expect(ReadingTimeFormat.text(minutes: 60.0) == "1 h")
    }

    @Test("65.3 min is 1 h 5 min")
    func sixtyFivePointThreeMinIs1h5min() {
        #expect(ReadingTimeFormat.text(minutes: 65.3) == "1 h 5 min")
    }

    @Test("0.5 min is < 1 min")
    func zeroPointFiveMinIsLessThan1Min() {
        #expect(ReadingTimeFormat.text(minutes: 0.5) == "< 1 min")
    }

    @Test("119.5 min rounds to 2 h")
    func oneHundredNineteenPointFiveMinRoundsTo2h() {
        #expect(ReadingTimeFormat.text(minutes: 119.5) == "2 h")
    }

    @Test("180.6 min is 3 h 1 min")
    func oneEightyPointSixMinIs3h1min() {
        #expect(ReadingTimeFormat.text(minutes: 180.6) == "3 h 1 min")
    }

    @Test("30.0 min is 30 min")
    func thirtyMinIs30Min() {
        #expect(ReadingTimeFormat.text(minutes: 30.0) == "30 min")
    }
}

@Suite("Token contract smoke tests")
struct TokenContractTests {
    @Test("BookPosition orders by chapter then token")
    func positionOrdering() {
        let a = BookPosition(chapterIndex: 0, tokenIndex: 99)
        let b = BookPosition(chapterIndex: 1, tokenIndex: 0)
        let c = BookPosition(chapterIndex: 1, tokenIndex: 1)
        #expect(a < b)
        #expect(b < c)
        #expect(!(c < b))
        #expect(b == BookPosition(chapterIndex: 1, tokenIndex: 0))
    }

    @Test("Token round-trips through Codable")
    func tokenCodable() throws {
        let token = Token(
            text: "hello,",
            chapterIndex: 2,
            tokenIndex: 41,
            characterOffset: 207,
            isParagraphStart: false,
            isHeading: false,
            isItalic: true,
            isBold: false,
            punctuationClass: .comma
        )
        let data = try JSONEncoder().encode(token)
        let decoded = try JSONDecoder().decode(Token.self, from: data)
        #expect(decoded == token)
        #expect(PunctuationClass.sentenceEnd.rawValue == "sentenceEnd")
        #expect(PunctuationClass.semicolonColon.rawValue == "semicolonColon")
    }
}

@Suite("SwiftData model smoke tests")
struct ModelTests {
    @Test("File-backed container stores a book and its position")
    @MainActor
    func bookPositionPersistence() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext

        let book = Book(title: "Utilitarianism", author: "John Stuart Mill", format: .epub, shelf: .currentlyReading)
        book.position = PositionRecord(chapterIndex: 1, tokenIndex: 500)
        book.chapters = [ChapterInfoRecord(chapterIndex: 0, title: "General Remarks", tokenCount: 4_000)]
        context.insert(book)
        try context.save()

        let descriptor = FetchDescriptor<Book>()
        let fetched = try context.fetch(descriptor)
        #expect(fetched.count == 1)
        #expect(fetched.first?.title == "Utilitarianism")
        #expect(fetched.first?.bookPosition == BookPosition(chapterIndex: 1, tokenIndex: 500))
        #expect(fetched.first?.chapters?.first?.title == "General Remarks")
    }

    @Test("progressPercent clamps the fraction to 0...100 (#148)")
    func progressPercentClamped() {
        let book = Book(title: "T", author: "A")
        let cases: [(fraction: Double, expected: Int)] = [
            (0, 0), (0.42, 42), (0.999, 100), (1, 100),
            (1.01, 100), (2, 100),           // never 101%+
            (-0.5, 0), (-1, 0),              // never negative
            (.infinity, 100), (-.infinity, 0), (.nan, 0),
        ]
        for (fraction, expected) in cases {
            book.progressFraction = fraction
            #expect(book.progressPercent == expected, "fraction \(fraction)")
        }
    }
}
