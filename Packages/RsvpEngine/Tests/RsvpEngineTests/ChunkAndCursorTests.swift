import XCTest
@testable import RsvpEngine

final class ChunkAndCursorTests: XCTestCase {
    private func token(
        _ text: String,
        punctuation: PunctuationClass = .none,
        paragraphStart: Bool = false,
        tokenIndex: Int = 0
    ) -> Token {
        Token(
            text: text,
            tokenIndex: tokenIndex,
            isParagraphStart: paragraphStart,
            punctuationClass: punctuation
        )
    }

    private let noRamp = PacingConfig(rampInEnabled: false)

    // MARK: - Chunking

    func testChunkGroupingSizes() {
        let tokens = (0..<7).map { token("w\($0)", tokenIndex: $0) }
        XCTAssertEqual(Chunker.chunks(of: tokens, chunkSize: 1).count, 7)
        XCTAssertEqual(Chunker.chunks(of: tokens, chunkSize: 2).map { $0.tokens.count }, [2, 2, 2, 1])
        XCTAssertEqual(Chunker.chunks(of: tokens, chunkSize: 3).map { $0.tokens.count }, [3, 3, 1])
        XCTAssertEqual(Chunker.chunks(of: tokens, chunkSize: 3)[1].tokens.map(\.tokenIndex), [3, 4, 5])
    }

    func testChunkSizeNormalization() {
        XCTAssertEqual(Chunker.normalizedChunkSize(0), 1)
        XCTAssertEqual(Chunker.normalizedChunkSize(-4), 1)
        XCTAssertEqual(Chunker.normalizedChunkSize(2), 2)
        XCTAssertEqual(Chunker.normalizedChunkSize(99), 3)
        let tokens = [token("a"), token("b"), token("c"), token("d")]
        XCTAssertEqual(Chunker.chunks(of: tokens, chunkSize: 0).count, 4)
        XCTAssertEqual(Chunker.chunks(of: tokens, chunkSize: 99).map { $0.tokens.count }, [3, 1])
    }

    func testEmptyChunks() {
        XCTAssertEqual(Chunker.chunks(of: [], chunkSize: 2).count, 0)
        XCTAssertTrue(Chunk(tokens: []).isEmpty)
        XCTAssertNil(Chunk(tokens: []).anchorToken)
    }

    func testChunkTextJoinsWithSpaces() {
        let chunk = Chunk(tokens: [token("one"), token("two"), token("three")])
        XCTAssertEqual(chunk.text, "one two three")
    }

    func testChunkAnchorIsMiddleWord() {
        XCTAssertEqual(Chunk(tokens: [token("a")]).anchorTokenIndex, 0)
        XCTAssertEqual(Chunk(tokens: [token("a"), token("bb")]).anchorTokenIndex, 1)
        XCTAssertEqual(Chunk(tokens: [token("a"), token("bb"), token("ccc")]).anchorTokenIndex, 1)
        XCTAssertEqual(Chunk(tokens: [token("a"), token("bb"), token("ccc")]).anchorToken?.text, "bb")
    }

    func testChunkORPIndexWithinChunkText() {
        // Anchor "bbbbb" (5 letters -> ORP rank 1 => second b).
        let chunk = Chunk(tokens: [token("aa"), token("bbbbb"), token("cc")])
        XCTAssertEqual(chunk.orpIndexInAnchorWord, 1)
        XCTAssertEqual(chunk.orpIndexInChunkText, 4) // "aa" (2) + " " (1) + rank 1
        XCTAssertEqual(Array(chunk.text)[chunk.orpIndexInChunkText], "b")
        // Cross-check: character at that offset is the anchor ORP character.
        XCTAssertEqual(Array(chunk.text)[chunk.orpIndexInChunkText], ORP.orpCharacter(in: "bbbbb"))
    }

    func testArrayChunkConvenience() {
        let tokens = [token("a"), token("b"), token("c")]
        XCTAssertEqual(tokens.rsvpChunks(chunkSize: 2).map { $0.text }, ["a b", "c"])
    }

    func testChunkSizeOneDurationEqualsTokenDuration() {
        let word = token("word.", punctuation: .sentenceEnd)
        let chunk = Chunk(tokens: [word])
        XCTAssertEqual(
            Pacing.chunkDurationMs(for: chunk, wpm: 300, config: noRamp),
            Pacing.durationMs(for: word, wpm: 300, config: noRamp),
            accuracy: 1e-9
        )
        let paraEnd = token("word.", punctuation: .paragraphEnd)
        let paraChunk = Chunk(tokens: [paraEnd])
        XCTAssertEqual(
            Pacing.chunkDurationMs(for: paraChunk, wpm: 300, config: noRamp),
            Pacing.durationMs(for: paraEnd, wpm: 300, config: noRamp),
            accuracy: 1e-9
        )
    }

    func testChunkPacingSumsPerTokenMultipliers() {
        // Per-token: "short" 1.0; "averylongword," 13 letters with comma —
        // max(1.4 display, 1.5 pause) = 1.5 under the non-stacking model;
        // "end." sentence-end 2.0. Frame multiplier is the sum so the
        // frame lasts as long as the three words one at a time.
        let chunk = Chunk(tokens: [
            token("short"),
            token("averylongword,", punctuation: .comma),
            token("end.", punctuation: .sentenceEnd),
        ])
        XCTAssertEqual(Pacing.chunkMultiplier(for: chunk, config: noRamp), 1.0 + 1.5 + 2.0, accuracy: 1e-12)
    }

    func testChunkParagraphFirstFactor() {
        // Paragraph-first applies to its own token (1.2); the other token
        // contributes 1.0. Mid-paragraph chunk sums to 2.0.
        let chunk = Chunk(tokens: [
            token("first", paragraphStart: true),
            token("second."),
        ])
        XCTAssertEqual(Pacing.chunkMultiplier(for: chunk, config: noRamp), 1.2 + 1.0, accuracy: 1e-12)
        let midPara = Chunk(tokens: [token("first"), token("second.")])
        XCTAssertEqual(Pacing.chunkMultiplier(for: midPara, config: noRamp), 2.0, accuracy: 1e-12)
    }

    func testChunkNumberFactorAppliesPerToken() {
        let numberLongest = Chunk(tokens: [
            token("1234567890123"), // 13 digits: 1.4 length x 1.5 number
            token("end"),
        ])
        XCTAssertEqual(Pacing.chunkMultiplier(for: numberLongest, config: noRamp), 1.4 * 1.5 + 1.0, accuracy: 1e-12)

        let numberShorter = Chunk(tokens: [
            token("42"), // number token: 1.5, whether or not it is longest
            token("alongword"), // 9 letters => 1.2 length
        ])
        XCTAssertEqual(Pacing.chunkMultiplier(for: numberShorter, config: noRamp), 1.5 + 1.2, accuracy: 1e-12)
    }

    func testChunkBlankBeatAfterParagraphEnd() {
        let chunk = Chunk(tokens: [
            token("one"),
            token("two.", punctuation: .paragraphEnd),
        ])
        XCTAssertEqual(
            Pacing.chunkDurationMs(for: chunk, wpm: 300, config: noRamp),
            Pacing.chunkWordDurationMs(for: chunk, wpm: 300, config: noRamp) + 250,
            accuracy: 1e-9
        )
    }

    func testChunkSmartPacingOffIsMetronome() {
        let config = PacingConfig(smartPacing: false, rampInEnabled: false)
        let chunk = Chunk(tokens: [
            token("averylongwordhere", paragraphStart: true),
            token("end.", punctuation: .paragraphEnd),
        ])
        // Metronome per word: each token contributes 1.0, so a 2-word frame
        // lasts 2 x 200ms at 300wpm (effective wpm still matches displayed).
        XCTAssertEqual(Pacing.chunkMultiplier(for: chunk, config: config), 2.0, accuracy: 1e-12)
        XCTAssertEqual(Pacing.chunkDurationMs(for: chunk, wpm: 300, config: config), 400, accuracy: 1e-9)
    }

    func testChunkThreeAt450WpmFrameIsThreeWordDurations() {
        // Regression: chunk 3 must not deliver 3x the displayed speed.
        // Three plain words at 450wpm: frame = 3 x (60_000/450), and four
        // such frames (12 tokens) cost the same as twelve 1-word frames.
        let base = 60_000.0 / 450.0
        let words = (0..<12).map { token("word\($0)") }
        let chunks = Chunker.chunks(of: words, chunkSize: 3)
        XCTAssertEqual(chunks.count, 4)
        for chunk in chunks {
            XCTAssertEqual(Pacing.chunkDurationMs(for: chunk, wpm: 450, config: noRamp), 3 * base, accuracy: 1e-9)
        }
        let chunkTotal = chunks.reduce(0.0) { $0 + Pacing.chunkDurationMs(for: $1, wpm: 450, config: noRamp) }
        let singleTotal = words.reduce(0.0) { $0 + Pacing.durationMs(for: $1, wpm: 450, config: noRamp) }
        XCTAssertEqual(chunkTotal, singleTotal, accuracy: 1e-9)
        XCTAssertEqual(chunkTotal, 12 * base, accuracy: 1e-9)
    }

    func testChunkDurationEqualsSumOfTokenDurations() {
        // Mixed multipliers incl. paragraph-first, comma, number and a
        // paragraph-end terminator (2.5x + blank beat on that token).
        let tokens = [
            token("first", paragraphStart: true),
            token("word,", punctuation: .comma),
            token("12345"),
            token("end.", punctuation: .paragraphEnd),
        ]
        let chunk = Chunk(tokens: tokens)
        let expected = tokens.reduce(0.0) { $0 + Pacing.durationMs(for: $1, wpm: 450, config: noRamp) }
        XCTAssertEqual(Pacing.chunkDurationMs(for: chunk, wpm: 450, config: noRamp), expected, accuracy: 1e-9)
    }

    func testChunkDurationWithRampEqualsSequentialTokenDurations() {
        // Ramp applies per word at successive session indices, so a chunk
        // starting mid-ramp costs exactly the same as its words singly.
        let config = PacingConfig() // ramp on
        let tokens = [
            token("one"),
            token("two,", punctuation: .comma),
            token("three.", punctuation: .paragraphEnd),
        ]
        let chunk = Chunk(tokens: tokens)
        let expectedWord = tokens.enumerated().reduce(0.0) { sum, pair in
            sum + Pacing.wordDurationMs(for: pair.element, wpm: 300, config: config, sessionIndex: pair.offset)
        }
        XCTAssertEqual(
            Pacing.chunkWordDurationMs(for: chunk, wpm: 300, config: config, sessionIndex: 0),
            expectedWord, accuracy: 1e-9
        )
        let expectedFull = tokens.enumerated().reduce(0.0) { sum, pair in
            sum + Pacing.durationMs(for: pair.element, wpm: 300, config: config, sessionIndex: pair.offset)
        }
        XCTAssertEqual(
            Pacing.chunkDurationMs(for: chunk, wpm: 300, config: config, sessionIndex: 0),
            expectedFull, accuracy: 1e-9
        )
    }

    func testSessionPacerChunkAdvancesByWordCount() {
        var pacer = SessionPacer(wpm: 300, config: noRamp)
        let chunk = Chunk(tokens: [token("a"), token("b"), token("c")])
        _ = pacer.chunkDuration(for: chunk)
        XCTAssertEqual(pacer.sessionIndex, 3)
    }

    // MARK: - Cursor

    private func sampleChapters() -> [[Token]] {
        [
            [token("a", tokenIndex: 0), token("b", tokenIndex: 1), token("c", tokenIndex: 2)],
            [],
            [token("d", tokenIndex: 0), token("e", tokenIndex: 1)],
        ]
    }

    func testCursorInitClampsPosition() {
        var cursor = RsvpCursor(chapters: sampleChapters(), position: BookPosition(chapterIndex: 99, tokenIndex: 99))
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 1))
        cursor.go(to: BookPosition(chapterIndex: -3, tokenIndex: -9))
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 0, tokenIndex: 0))
    }

    func testCursorInitInEmptyChapterMovesToNextNonEmpty() {
        let cursor = RsvpCursor(chapters: sampleChapters(), position: BookPosition(chapterIndex: 1, tokenIndex: 0))
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 0))
        XCTAssertEqual(cursor.currentToken?.text, "d")
    }

    func testCursorEmptyBook() {
        let cursor = RsvpCursor(chapters: [[], []])
        XCTAssertTrue(cursor.isEmpty)
        XCTAssertNil(cursor.currentToken)
        XCTAssertEqual(cursor.totalTokenCount, 0)
        XCTAssertEqual(cursor.remainingTokenCount, 0)
        var mutable = cursor
        XCTAssertFalse(mutable.advance())
        XCTAssertEqual(mutable.position, BookPosition())
    }

    func testCursorAdvanceCrossesChaptersSkippingEmpty() {
        var cursor = RsvpCursor(chapters: sampleChapters(), position: BookPosition(chapterIndex: 0, tokenIndex: 2))
        XCTAssertTrue(cursor.advance())
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 0))
        XCTAssertEqual(cursor.currentToken?.text, "d")
    }

    func testCursorAdvanceAtEndStays() {
        var cursor = RsvpCursor(chapters: sampleChapters(), position: BookPosition(chapterIndex: 2, tokenIndex: 1))
        XCTAssertTrue(cursor.isAtEnd)
        XCTAssertFalse(cursor.advance())
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 1))
    }

    func testCursorAdvanceByWordsClampsAndCounts() {
        var cursor = RsvpCursor(chapters: sampleChapters())
        XCTAssertEqual(cursor.advance(byWords: 4), 4)
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 1))
        XCTAssertEqual(cursor.advance(byWords: 10), 0) // already at end
        cursor.reset()
        XCTAssertEqual(cursor.advance(byWords: 99), 4) // 5 tokens, 4 steps
        XCTAssertEqual(cursor.advance(byWords: 0), 0)
    }

    func testCursorRetreatCrossesChapterBackward() {
        var cursor = RsvpCursor(chapters: sampleChapters(), position: BookPosition(chapterIndex: 2, tokenIndex: 0))
        XCTAssertTrue(cursor.retreat())
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 0, tokenIndex: 2))
        XCTAssertEqual(cursor.advance(byWords: -2), -2)
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 0, tokenIndex: 0))
        XCTAssertFalse(cursor.retreat())
        XCTAssertTrue(cursor.isAtStart)
    }

    func testCursorAdvanceByChunk() {
        var cursor = RsvpCursor(chapters: sampleChapters(), chunkSize: 3)
        XCTAssertEqual(cursor.advanceByChunk(), 3)
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 0))
        cursor.reset()
        XCTAssertEqual(cursor.advance(byChunkSize: 2), 2)
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 0, tokenIndex: 2))
        XCTAssertEqual(RsvpCursor(chapters: sampleChapters(), chunkSize: 99).chunkSize, 3)
    }

    func testCursorGoToChapter() {
        var cursor = RsvpCursor(chapters: sampleChapters())
        XCTAssertTrue(cursor.goToChapter(2))
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 0))
        // Already at the landing position: position did not change.
        XCTAssertFalse(cursor.goToChapter(2))
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 0))
        // Empty chapter resolves forward to chapter 2, which is where the
        // cursor already is — again no movement, so false.
        XCTAssertFalse(cursor.goToChapter(1))
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 0))
        // Out of range leaves the cursor unchanged.
        XCTAssertFalse(cursor.goToChapter(42))
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 0))
    }

    func testCursorGoToChapterEmptyRequestReportsChangeWhenItMoves() {
        // Requesting empty chapter 1 from chapter 0 resolves forward to
        // chapter 2. The landing chapter differs from the request, but the
        // position changed, so the return is true (documented semantics:
        // callers confirm the exact chapter via position.chapterIndex).
        var cursor = RsvpCursor(chapters: sampleChapters())
        XCTAssertTrue(cursor.goToChapter(1))
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 0))
    }

    /// Chapters whose last chapter is empty, so a request for it has no
    /// later non-empty chapter to fall forward to.
    private func trailingEmptyChapters() -> [[Token]] {
        [
            [token("a", tokenIndex: 0), token("b", tokenIndex: 1), token("c", tokenIndex: 2)],
            [],
        ]
    }

    func testCursorGoToChapterEmptyTrailingChapterLandsOnPreviousLastToken() {
        // Backward fallback (issue #143): with no later non-empty chapter,
        // requesting the empty trailing chapter lands on the LAST token
        // of the previous non-empty chapter — the same landing
        // normalizedPosition/go(to:) and retreat() use — not its first.
        var cursor = RsvpCursor(chapters: trailingEmptyChapters())
        XCTAssertTrue(cursor.goToChapter(1))
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 0, tokenIndex: 2))
        XCTAssertEqual(cursor.currentToken?.text, "c")
        // Already at the landing position: requesting it again does not move.
        XCTAssertFalse(cursor.goToChapter(1))
        // Several trailing empty chapters fall back past all of them.
        var multiEmpty = RsvpCursor(chapters: [[token("a", tokenIndex: 0), token("b", tokenIndex: 1)], [], []])
        XCTAssertTrue(multiEmpty.goToChapter(2))
        XCTAssertEqual(multiEmpty.position, BookPosition(chapterIndex: 0, tokenIndex: 1))
    }

    func testCursorEmptyTrailingChapterPathsAgree() {
        // goToChapter, go(to:), init/normalizedPosition, and an
        // out-of-range request clamped onto the empty trailing chapter
        // must all land on the same position: the last token of the
        // previous non-empty chapter.
        let chapters = trailingEmptyChapters()
        let expected = BookPosition(chapterIndex: 0, tokenIndex: 2)

        var viaChapterJump = RsvpCursor(chapters: chapters)
        XCTAssertTrue(viaChapterJump.goToChapter(1))

        var viaGoTo = RsvpCursor(chapters: chapters)
        viaGoTo.go(to: BookPosition(chapterIndex: 1, tokenIndex: 0))

        var viaOutOfRange = RsvpCursor(chapters: chapters)
        viaOutOfRange.go(to: BookPosition(chapterIndex: 99, tokenIndex: 0))

        let viaInit = RsvpCursor(chapters: chapters, position: BookPosition(chapterIndex: 1, tokenIndex: 0))
        let viaNormalized = RsvpCursor.normalizedPosition(BookPosition(chapterIndex: 1, tokenIndex: 0), in: chapters)

        XCTAssertEqual(viaChapterJump.position, expected)
        XCTAssertEqual(viaGoTo.position, expected)
        XCTAssertEqual(viaOutOfRange.position, expected)
        XCTAssertEqual(viaInit.position, expected)
        XCTAssertEqual(viaNormalized, expected)
        XCTAssertEqual(viaChapterJump.position, viaGoTo.position)
    }

    func testCursorNextAndPreviousChapterSkipEmpty() {
        var cursor = RsvpCursor(chapters: sampleChapters())
        XCTAssertTrue(cursor.goToNextChapter())
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 0))
        XCTAssertFalse(cursor.goToNextChapter()) // no later chapter
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 2, tokenIndex: 0))
        XCTAssertTrue(cursor.goToPreviousChapter())
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 0, tokenIndex: 0))
        XCTAssertFalse(cursor.goToPreviousChapter())
    }

    func testCursorPreviousChapterFromMidChapter() {
        var cursor = RsvpCursor(chapters: sampleChapters(), position: BookPosition(chapterIndex: 2, tokenIndex: 1))
        XCTAssertTrue(cursor.goToPreviousChapter())
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 0, tokenIndex: 0))
    }

    func testCursorValueSemantics() {
        let cursor = RsvpCursor(chapters: sampleChapters())
        var copy = cursor
        copy.advance()
        copy.advance()
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 0, tokenIndex: 0))
        XCTAssertEqual(copy.position, BookPosition(chapterIndex: 0, tokenIndex: 2))
    }

    func testCursorCountsAndFlags() {
        var cursor = RsvpCursor(chapters: sampleChapters())
        XCTAssertEqual(cursor.totalTokenCount, 5)
        XCTAssertTrue(cursor.isAtStart)
        XCTAssertFalse(cursor.isAtEnd)
        XCTAssertEqual(cursor.remainingTokenCount, 5)
        cursor.advance(byWords: 2)
        XCTAssertEqual(cursor.remainingTokenCount, 3)
        XCTAssertFalse(cursor.isAtStart)
        cursor.advance(byWords: 2)
        XCTAssertTrue(cursor.isAtEnd)
        XCTAssertEqual(cursor.remainingTokenCount, 1)
    }

    func testCursorResetSkipsLeadingEmptyChapters() {
        let chapters: [[Token]] = [[], [token("x", tokenIndex: 0), token("y", tokenIndex: 1)]]
        var cursor = RsvpCursor(chapters: chapters, position: BookPosition(chapterIndex: 1, tokenIndex: 1))
        cursor.reset()
        XCTAssertEqual(cursor.position, BookPosition(chapterIndex: 1, tokenIndex: 0))
        XCTAssertEqual(cursor.currentToken?.text, "x")
    }

    func testBookPositionComparableOrdering() {
        XCTAssertLessThan(BookPosition(chapterIndex: 0, tokenIndex: 99), BookPosition(chapterIndex: 1, tokenIndex: 0))
        XCTAssertLessThan(BookPosition(chapterIndex: 1, tokenIndex: 0), BookPosition(chapterIndex: 1, tokenIndex: 1))
        XCTAssertEqual(BookPosition(chapterIndex: 1, tokenIndex: 1), BookPosition(chapterIndex: 1, tokenIndex: 1))
        XCTAssertGreaterThan(BookPosition(chapterIndex: 2, tokenIndex: 0), BookPosition(chapterIndex: 1, tokenIndex: 5))
    }
}
