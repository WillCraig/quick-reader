import Foundation
import SwiftData
import Testing
import RsvpEngine
@testable import QuickReader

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
    @Test("In-memory container stores a book and its position")
    @MainActor
    func bookPositionPersistence() throws {
        let container = try QuickReaderModelContainer.make(inMemoryOnly: true)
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
}
