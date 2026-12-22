import Acceptance
import Foundation
import RsvpEngine
import XCTest

/// SPEC §4.5 Sentence Peek extraction (own acceptance tests, §17):
/// prev/cur/next sentence correctness from `SentenceWindow`, including
/// paragraph starts, mid-sentence positions, heading resolution, and
/// chapter boundaries — plus the position Codable round-trip that lets a
/// resumed session land on the exact token (§17 "device switch" leg
/// available without Workstream F's sync).
final class SentencePeekTests: XCTestCase {

    private let chapters: [[Token]] = {
        Tokenizer.tokenize(chapters: [
            [
                ParagraphInput(text: "Alpha bravo begins the tale. Charlie delta follows after now."),
                ParagraphInput(text: "Echo foxtrot starts a fresh paragraph here. Golf hotel ends it."),
            ],
            [
                ParagraphInput(text: "Chapter Two", isHeading: true),
                ParagraphInput(text: "India juliett opens the second chapter now. Kilo lima closes the chapter."),
            ],
        ])
    }()

    private func indexOf(_ text: String, chapter: Int) throws -> Int {
        try XCTUnwrap(
            chapters[chapter].firstIndex { $0.text == text },
            "token '\(text)' not in chapter \(chapter): \(chapters[chapter].map(\.text))"
        )
    }

    private func window(chapter: Int, token: String) throws -> SentenceWindow {
        try XCTUnwrap(
            SentenceWindow.window(
                chapters: chapters,
                at: BookPosition(chapterIndex: chapter, tokenIndex: try indexOf(token, chapter: chapter))
            ),
            "no peek window at \(token) ch\(chapter)"
        )
    }

    func testPeekAtSentenceStartShowsPreviousCurrentNext() throws {
        let peek = try window(chapter: 0, token: "Charlie")
        XCTAssertEqual(peek.previous?.text, "Alpha bravo begins the tale.")
        XCTAssertEqual(peek.current.text, "Charlie delta follows after now.")
        XCTAssertEqual(peek.next?.text, "Echo foxtrot starts a fresh paragraph here.")
        XCTAssertEqual(peek.currentTokenOffsetInSentence, 0)
    }

    func testPeekMidSentenceReportsExactCurrentWordOffset() throws {
        let peek = try window(chapter: 0, token: "delta")
        XCTAssertEqual(peek.current.text, "Charlie delta follows after now.")
        XCTAssertEqual(peek.currentTokenOffsetInSentence, 1)
        XCTAssertEqual(peek.current.tokens[peek.currentTokenOffsetInSentence].text, "delta")
    }

    func testPeekAtParagraphStartAndChapterEnd() throws {
        let paragraphStart = try window(chapter: 0, token: "Echo")
        XCTAssertEqual(paragraphStart.current.text, "Echo foxtrot starts a fresh paragraph here.")
        XCTAssertEqual(paragraphStart.previous?.text, "Charlie delta follows after now.")

        // Last sentence of chapter 0: no next sentence in this chapter.
        let chapterEnd = try window(chapter: 0, token: "Golf")
        XCTAssertEqual(chapterEnd.current.text, "Golf hotel ends it.")
        XCTAssertNil(chapterEnd.next)
        XCTAssertEqual(chapterEnd.previous?.text, "Echo foxtrot starts a fresh paragraph here.")
    }

    func testPeekAtChapterBoundaryStaysInChapterAndSkipsHeading() throws {
        // First body sentence of chapter 1: previous is nil even though
        // chapter 0 exists, and the "Chapter Two" heading is no sentence.
        let first = try window(chapter: 1, token: "India")
        XCTAssertNil(first.previous)
        XCTAssertEqual(first.current.text, "India juliett opens the second chapter now.")
        XCTAssertEqual(first.next?.text, "Kilo lima closes the chapter.")

        // A position ON the heading resolves forward to that sentence.
        let onHeading = try window(chapter: 1, token: "Chapter")
        XCTAssertNil(onHeading.previous)
        XCTAssertEqual(onHeading.current.text, first.current.text)

        // Last sentence of the book: next is nil.
        let last = try window(chapter: 1, token: "Kilo")
        XCTAssertNil(last.next)
        XCTAssertEqual(last.current.text, "Kilo lima closes the chapter.")
    }

    func testSentencePartitionCounts() {
        XCTAssertEqual(
            SentenceWindow.sentences(inChapter: chapters[0]).map(\.text),
            [
                "Alpha bravo begins the tale.",
                "Charlie delta follows after now.",
                "Echo foxtrot starts a fresh paragraph here.",
                "Golf hotel ends it.",
            ]
        )
        // Heading tokens form no sentence.
        XCTAssertEqual(SentenceWindow.sentences(inChapter: chapters[1]).count, 2)
    }

    func testPeekOutOfRangeReturnsNilAndPositionRoundTripLandsExactly() throws {
        XCTAssertNil(SentenceWindow.window(
            chapters: chapters, at: BookPosition(chapterIndex: 9, tokenIndex: 0)))
        XCTAssertNil(SentenceWindow.window(
            chapters: chapters, at: BookPosition(chapterIndex: 0, tokenIndex: 9_999)))

        // Codable round-trip ("device switch" without F's sync, §9/§17):
        // the decoded position drives both cursor and peek to the same word.
        let position = BookPosition(
            chapterIndex: 1, tokenIndex: try indexOf("juliett", chapter: 1))
        let decoded = try JSONDecoder().decode(
            BookPosition.self, from: JSONEncoder().encode(position))
        XCTAssertEqual(decoded, position)

        var cursor = RsvpCursor(chapters: chapters, position: decoded)
        XCTAssertEqual(cursor.currentToken?.text, "juliett")

        let peek = try XCTUnwrap(SentenceWindow.window(chapters: chapters, at: decoded))
        XCTAssertEqual(peek.current.text, "India juliett opens the second chapter now.")
        XCTAssertEqual(peek.currentTokenOffsetInSentence, 1)

        // Resuming "from Peek" at a tapped word lands exactly there (§4.5):
        // jumping the cursor to the peeked sentence's word is identity here.
        cursor.go(to: peek.position)
        XCTAssertEqual(cursor.currentToken?.text, "juliett")
    }
}
