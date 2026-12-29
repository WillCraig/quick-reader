import XCTest
@testable import RsvpEngine

final class TokenizerTests: XCTestCase {
    private func tokenize(_ text: String) -> [Token] {
        Tokenizer.tokenize(chapterIndex: 0, paragraphs: [ParagraphInput(text: text)])
    }

    private func texts(_ tokens: [Token]) -> [String] { tokens.map(\.text) }

    func testNumberWithCommasAndDecimalIsOneToken() {
        let tokens = tokenize("It cost 1,000.50 dollars today.")
        XCTAssertEqual(texts(tokens), ["It", "cost", "1,000.50", "dollars", "today."])
        XCTAssertTrue(tokens[2].isNumberToken)
        XCTAssertEqual(tokens[2].punctuationClass, .none)
    }

    func testDecimalPointInsideNumberIsNotSentenceEnd() {
        let tokens = tokenize("Pi is 3.14 roughly speaking.")
        XCTAssertEqual(tokens[2].text, "3.14")
        XCTAssertTrue(tokens[2].isNumberToken)
        XCTAssertEqual(tokens[2].punctuationClass, .none)
    }

    func testHonorificAbbreviationsDoNotEndSentences() {
        let tokens = tokenize("Dr. Smith met Mr. Jones and Mrs. Adams today.")
        XCTAssertEqual(tokens[0].punctuationClass, .none) // Dr.
        XCTAssertEqual(tokens[2].punctuationClass, .none) // Mr.
        XCTAssertEqual(tokens[5].punctuationClass, .none) // Mrs.
    }

    func testLatinAbbreviationsDoNotEndSentences() {
        let tokens = tokenize("Use e.g. this or i.e. that, etc. right now.")
        XCTAssertEqual(texts(tokens), ["Use", "e.g.", "this", "or", "i.e.", "that,", "etc.", "right", "now."])
        XCTAssertEqual(tokens[1].punctuationClass, .none)
        XCTAssertEqual(tokens[4].punctuationClass, .none)
        XCTAssertEqual(tokens[6].punctuationClass, .none)
    }

    func testDottedAndOtherAbbreviationsDoNotEndSentences() {
        let tokens = tokenize("In the U.S. and U.K. store vs. St. Louis approx. five miles away.")
        XCTAssertEqual(tokens[2].punctuationClass, .none) // U.S.
        XCTAssertEqual(tokens[5].punctuationClass, .none) // U.K.
        XCTAssertEqual(tokens[7].punctuationClass, .none) // vs.
        XCTAssertEqual(tokens[8].punctuationClass, .none) // St.
        XCTAssertEqual(tokens[10].punctuationClass, .none) // approx.
    }

    func testSentenceEndPunctuation() {
        let tokens = tokenize("Stop! Wait? Go now.")
        XCTAssertEqual(tokens[0].punctuationClass, .sentenceEnd)
        XCTAssertEqual(tokens[1].punctuationClass, .sentenceEnd)
        XCTAssertEqual(tokens[2].punctuationClass, .none)
    }

    func testSentenceEndWithClosingQuote() {
        let tokens = tokenize("She said \"Go home.\" Then left.")
        XCTAssertEqual(tokens[2].text, "\"Go")
        XCTAssertEqual(tokens[3].text, "home.\"")
        XCTAssertEqual(tokens[3].punctuationClass, .sentenceEnd)
    }

    func testSentenceEndWithClosingBracket() {
        let tokens = tokenize("(Really!) Yes indeed.")
        XCTAssertEqual(tokens[0].text, "(Really!)")
        XCTAssertEqual(tokens[0].punctuationClass, .sentenceEnd)
    }

    func testCommaSemicolonColonClasses() {
        let tokens = tokenize("one, two; three: four five.")
        XCTAssertEqual(tokens[0].punctuationClass, .comma)
        XCTAssertEqual(tokens[1].punctuationClass, .semicolonColon)
        XCTAssertEqual(tokens[2].punctuationClass, .semicolonColon)
        XCTAssertEqual(tokens[3].punctuationClass, .none)
        XCTAssertEqual(tokens[4].punctuationClass, .paragraphEnd)
    }

    func testParagraphEndSupersedesSentenceEnd() {
        let tokens = Tokenizer.tokenize(chapterIndex: 0, paragraphs: [
            ParagraphInput(text: "Hello world."),
            ParagraphInput(text: "Next para here."),
        ])
        XCTAssertEqual(tokens[1].punctuationClass, .paragraphEnd)
        XCTAssertEqual(tokens[4].punctuationClass, .paragraphEnd)
    }

    func testParagraphStartFlags() {
        let tokens = Tokenizer.tokenize(chapterIndex: 0, paragraphs: [
            ParagraphInput(text: "One two three."),
            ParagraphInput(text: "Four five."),
        ])
        XCTAssertEqual(tokens.map(\.isParagraphStart), [true, false, false, true, false])
    }

    func testHeadingAndChapterAndTokenIndices() {
        let chapters = Tokenizer.tokenize(chapters: [
            [ParagraphInput(text: "Chapter one starts here.")],
            [ParagraphInput(text: "A Heading", isHeading: true), ParagraphInput(text: "Body text follows.")],
        ])
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters[1][0].chapterIndex, 1)
        XCTAssertEqual(chapters[1][0].tokenIndex, 0)
        XCTAssertTrue(chapters[1][0].isHeading)
        XCTAssertTrue(chapters[1][1].isHeading)
        XCTAssertEqual(chapters[1][2].tokenIndex, 2)
        XCTAssertFalse(chapters[1][2].isHeading)
        XCTAssertTrue(chapters[1][2].isParagraphStart)
    }

    func testCharacterOffsetsUseParagraphJoin() {
        let tokens = Tokenizer.tokenize(chapterIndex: 0, paragraphs: [
            ParagraphInput(text: "Hi there."),
            ParagraphInput(text: "Yo now."),
        ])
        XCTAssertEqual(tokens.map(\.characterOffset), [0, 3, 11, 14])
        let chapterText = "Hi there.\n\nYo now."
        for token in tokens {
            let start = chapterText.index(chapterText.startIndex, offsetBy: token.characterOffset)
            XCTAssertTrue(chapterText[start...].hasPrefix(token.text))
        }
    }

    func testHyphenatedLineBreakRejoinedLowercase() {
        let tokens = tokenize("This exam-\nple works well.")
        XCTAssertEqual(texts(tokens), ["This", "example", "works", "well."])
        // Offset points into the original text (start of "exam-").
        XCTAssertEqual(tokens[1].characterOffset, 5)
        XCTAssertEqual(tokens[3].characterOffset, 21)
    }

    func testHyphenatedLineBreakKeepsHyphenBeforeUppercase() {
        let tokens = tokenize("New-\nYork city lights.")
        XCTAssertEqual(texts(tokens), ["New-York", "city", "lights."])
    }

    func testHyphenatedCompoundSplitKeepsHyphenBeforeLowercase() {
        // Compound split at its own hyphen: the hyphen is part of the word.
        let tokens = tokenize("twenty-\none people waited here.")
        XCTAssertEqual(texts(tokens), ["twenty-one", "people", "waited", "here."])
        XCTAssertEqual(tokens[0].characterOffset, 0)
    }

    func testSoftHyphenRejoinDropsHyphenInLongWord() {
        let tokens = tokenize("The examina-\ntion results came in.")
        XCTAssertEqual(texts(tokens), ["The", "examination", "results", "came", "in."])
    }

    func testHyphenatedWellKnownKeepsHyphenBeforeLowercase() {
        let tokens = tokenize("a well-\nknown author spoke today.")
        XCTAssertEqual(texts(tokens), ["a", "well-known", "author", "spoke", "today."])
    }

    func testMergedWordWithCompleteFragmentsDropsHyphen() {
        // Both fragments are complete words, but the rejoined form is a
        // known single word, so the hyphen is soft hyphenation.
        XCTAssertEqual(texts(tokenize("some-\nthing broke here.")), ["something", "broke", "here."])
        XCTAssertEqual(texts(tokenize("with-\nout any doubt at all.")), ["without", "any", "doubt", "at", "all."])
    }

    func testMultiPartCompoundSplitKeepsHyphenBeforeLowercase() {
        let tokens = tokenize("her mother-\nin-law smiled warmly.")
        XCTAssertEqual(texts(tokens), ["her", "mother-in-law", "smiled", "warmly."])
    }

    // MARK: - Issue #135 verified cases

    func testDigitHyphenLineBreakKeepsHyphen() {
        // Left fragment is digits: `24-\nhour` is the compound `24-hour`,
        // not `24hour` (the hyphen was dropped when the left scan took
        // letters only).
        XCTAssertEqual(texts(tokenize("A 24-\nhour shift.")), ["A", "24-hour", "shift."])
        XCTAssertEqual(texts(tokenize("A 24-\r\nhour shift.")), ["A", "24-hour", "shift."])
        XCTAssertEqual(texts(tokenize("A 3-\nday wait here.")), ["A", "3-day", "wait", "here."])
    }

    func testSoftHyphenLineBreakJoinsWithoutHyphen() {
        let tokens = tokenize("This exam\u{00AD}\nple works well.")
        XCTAssertEqual(texts(tokens), ["This", "example", "works", "well."])
        XCTAssertEqual(tokens[1].characterOffset, 5)
    }

    func testInlineSoftHyphenIsDropped() {
        XCTAssertEqual(texts(tokenize("This exam\u{00AD}ple works.")), ["This", "example", "works."])
    }

    func testUnicodeHyphenLineBreakJoinsSoftSplit() {
        // U+2010 at a line break before a lowercase continuation follows
        // the same soft/compound decision as ASCII `-`.
        XCTAssertEqual(texts(tokenize("This exam\u{2010}\nple works well.")),
                       ["This", "example", "works", "well."])
    }

    func testUnicodeHyphenCompoundKeepsHyphen() {
        XCTAssertEqual(texts(tokenize("New\u{2010}\nYork city lights.")),
                       ["New\u{2010}York", "city", "lights."])
        XCTAssertEqual(texts(tokenize("a well\u{2010}\nknown author spoke.")),
                       ["a", "well\u{2010}known", "author", "spoke."])
    }

    func testFullWidthCommaGetsCommaPause() {
        let tokens = tokenize("one， two three four.")
        XCTAssertEqual(texts(tokens), ["one，", "two", "three", "four."])
        XCTAssertEqual(tokens[0].punctuationClass, .comma)
        // Standalone full-width comma orphans onto the previous token.
        let orphan = tokenize("Hello ， world again now.")
        XCTAssertEqual(texts(orphan), ["Hello，", "world", "again", "now."])
        XCTAssertEqual(orphan[0].punctuationClass, .comma)
    }

    func testLoneCRIsNormalizedToParagraphBreak() {
        let tokens = Tokenizer.tokenize(text: "One two.\r\rThree four.")
        XCTAssertEqual(texts(tokens), ["One", "two.", "Three", "four."])
        XCTAssertEqual(tokens[1].punctuationClass, .paragraphEnd)
        XCTAssertTrue(tokens[2].isParagraphStart)
        // A single lone CR is an in-paragraph line break, not a break.
        let single = Tokenizer.tokenize(text: "One two.\rThree four.")
        XCTAssertEqual(texts(single), ["One", "two.", "Three", "four."])
        XCTAssertFalse(single[2].isParagraphStart)
        XCTAssertEqual(single[1].punctuationClass, .sentenceEnd)
    }

    func testStandaloneEmDashAttachesToPreviousToken() {
        let tokens = tokenize("Hello — world again.")
        XCTAssertEqual(texts(tokens), ["Hello—", "world", "again."])
        XCTAssertEqual(tokens[0].punctuationClass, .other)
    }

    func testUnspacedEmDashStaysAttached() {
        let tokens = tokenize("Hello—world again now.")
        XCTAssertEqual(texts(tokens), ["Hello—world", "again", "now."])
    }

    func testStandaloneEllipsisAttachesToPreviousToken() {
        let tokens = tokenize("Wait ... what happened here.")
        XCTAssertEqual(texts(tokens), ["Wait...", "what", "happened", "here."])
        XCTAssertEqual(tokens[0].punctuationClass, .other)
    }

    func testDialogueDashAtParagraphStartAttachesToNextToken() {
        let tokens = tokenize("— Hello there friend.")
        XCTAssertEqual(texts(tokens), ["—Hello", "there", "friend."])
        XCTAssertTrue(tokens[0].isParagraphStart)
    }

    func testURLIsSingleFlaggedToken() {
        let tokens = tokenize("Visit https://example.com/path today now.")
        XCTAssertEqual(tokens[1].text, "https://example.com/path")
        XCTAssertTrue(tokens[1].isURLOrEmail)
        XCTAssertEqual(tokens[1].punctuationClass, .other)
    }

    func testEmailIsSingleFlaggedToken() {
        let tokens = tokenize("Mail ana@example.com please soon.")
        XCTAssertEqual(tokens[1].text, "ana@example.com")
        XCTAssertTrue(tokens[1].isURLOrEmail)
        XCTAssertEqual(tokens[1].punctuationClass, .other)
    }

    func testBareDomainIsFlaggedAsURL() {
        let tokens = tokenize("See example.com today please.")
        XCTAssertEqual(tokens[1].text, "example.com")
        XCTAssertTrue(tokens[1].isURLOrEmail)
    }

    func testMissingSpaceSentenceBoundaryIsNotURL() {
        // "ends.Now" has no space after the period: it is a run-on pair of
        // words, not a bare domain, and must not get URL pacing.
        let tokens = tokenize("This ends.Now we go on.")
        XCTAssertEqual(tokens[1].text, "ends.Now")
        XCTAssertFalse(tokens[1].isURLOrEmail)
        XCTAssertEqual(tokens[1].punctuationClass, .none)
    }

    func testBareDomainRequiresKnownTLD() {
        let unknown = tokenize("See example.zzz today please.")
        XCTAssertFalse(unknown[1].isURLOrEmail)
        let filename = tokenize("Open file.txt today please.")
        XCTAssertFalse(filename[1].isURLOrEmail)
    }

    func testSentenceFinalAbbreviationGetsSentencePause() {
        let tokens = tokenize("He bought apples, etc. She left quickly.")
        XCTAssertEqual(texts(tokens), ["He", "bought", "apples,", "etc.", "She", "left", "quickly."])
        XCTAssertEqual(tokens[3].punctuationClass, .sentenceEnd) // etc. before capital She
    }

    func testAbbreviationWithLowercaseContinuationStaysNone() {
        let tokens = tokenize("He bought apples, etc. right now he left.")
        XCTAssertEqual(tokens[3].punctuationClass, .none) // etc. before lowercase right
    }

    func testTitleAbbreviationBeforeCapitalNameStaysNone() {
        // Capitalized next token is the title's complement, not a new
        // sentence: Dr./Mr. never end a sentence.
        let tokens = tokenize("Dr. Smith met Mr. Jones today.")
        XCTAssertEqual(tokens[0].punctuationClass, .none)
        XCTAssertEqual(tokens[3].punctuationClass, .none)
    }

    func testAbbreviationAtParagraphEndGetsParagraphPause() {
        let tokens = Tokenizer.tokenize(chapterIndex: 0, paragraphs: [
            ParagraphInput(text: "They brought chairs, etc."),
            ParagraphInput(text: "Next para starts here."),
        ])
        XCTAssertEqual(tokens[3].text, "etc.")
        XCTAssertEqual(tokens[3].punctuationClass, .paragraphEnd)
    }

    func testNumberTokenWithCommaKeepsNumberFlag() {
        let tokens = tokenize("I have 42, not 3.5 things.")
        XCTAssertEqual(tokens[2].text, "42,")
        XCTAssertTrue(tokens[2].isNumberToken)
        XCTAssertEqual(tokens[2].punctuationClass, .comma)
        XCTAssertEqual(tokens[4].text, "3.5")
        XCTAssertTrue(tokens[4].isNumberToken)
    }

    func testAllCapsFlag() {
        let tokens = tokenize("The NASA and US budgets grow.")
        XCTAssertTrue(tokens[1].isAllCaps)
        XCTAssertFalse(tokens[0].isAllCaps)
        XCTAssertFalse(tokens[3].isAllCaps) // "US": only 2 letters (< 3+ rule)
    }

    func testEmphasisRunsMarkTokens() {
        // "plain italic bold end": italic at 6..<12, bold at 13..<17.
        let paragraph = ParagraphInput(text: "plain italic bold end", emphasisRuns: [
            EmphasisRun(start: 6, length: 6, isItalic: true),
            EmphasisRun(start: 13, length: 4, isBold: true),
        ])
        let tokens = Tokenizer.tokenize(chapterIndex: 0, paragraphs: [paragraph])
        XCTAssertEqual(texts(tokens), ["plain", "italic", "bold", "end"])
        XCTAssertFalse(tokens[0].isItalic || tokens[0].isBold)
        XCTAssertTrue(tokens[1].isItalic)
        XCTAssertFalse(tokens[1].isBold)
        XCTAssertTrue(tokens[2].isBold)
        XCTAssertFalse(tokens[2].isItalic)
        XCTAssertFalse(tokens[3].isItalic || tokens[3].isBold)
    }

    func testUnsortedOverlappingEmphasisRunsMarkTokens() {
        // Sweep must match the old per-token scan when runs arrive out of
        // order and overlap (#126). "aa bb cc": italic 0..<5, bold 3..<8.
        let paragraph = ParagraphInput(text: "aa bb cc", emphasisRuns: [
            EmphasisRun(start: 3, length: 5, isBold: true),
            EmphasisRun(start: 0, length: 5, isItalic: true),
        ])
        let tokens = Tokenizer.tokenize(chapterIndex: 0, paragraphs: [paragraph])
        XCTAssertEqual(texts(tokens), ["aa", "bb", "cc"])
        XCTAssertTrue(tokens[0].isItalic)
        XCTAssertFalse(tokens[0].isBold)
        XCTAssertTrue(tokens[1].isItalic)
        XCTAssertTrue(tokens[1].isBold)
        XCTAssertFalse(tokens[2].isItalic)
        XCTAssertTrue(tokens[2].isBold)
    }

    func testWholeParagraphEmphasisConvenience() {
        let tokens = Tokenizer.tokenize(chapterIndex: 0, paragraphs: [
            ParagraphInput(text: "Softly spoken words.", isHeading: false, isItalic: true, isBold: false)
        ])
        XCTAssertTrue(tokens.allSatisfy(\.isItalic))
        XCTAssertFalse(tokens[0].isBold)
    }

    func testCJKCharactersBecomeSingleCharacterTokens() {
        let tokens = tokenize("世界你好 hello")
        XCTAssertEqual(texts(tokens), ["世", "界", "你", "好", "hello"])
        XCTAssertEqual(tokens.map(\.characterOffset), [0, 1, 2, 3, 5])
        XCTAssertTrue(tokens[0].isParagraphStart)
        XCTAssertFalse(tokens[4].isParagraphStart)
    }

    func testCJKPunctuationAttachesAsSentenceEnd() {
        let tokens = tokenize("你好。世界")
        XCTAssertEqual(texts(tokens), ["你", "好。", "世", "界"])
        XCTAssertEqual(tokens[1].punctuationClass, .sentenceEnd)
    }

    func testEmptyParagraphsProduceNoTokens() {
        let tokens = Tokenizer.tokenize(chapterIndex: 0, paragraphs: [
            ParagraphInput(text: ""),
            ParagraphInput(text: "   "),
            ParagraphInput(text: "Only this remains."),
        ])
        XCTAssertEqual(texts(tokens), ["Only", "this", "remains."])
        XCTAssertTrue(tokens[0].isParagraphStart)
        XCTAssertEqual(tokens[0].characterOffset, 7) // "" + "\n\n" + "   " + "\n\n"
    }

    func testPunctuationOnlyParagraphIsSingleToken() {
        let tokens = tokenize("—")
        XCTAssertEqual(texts(tokens), ["—"])
        XCTAssertEqual(tokens[0].punctuationClass, .paragraphEnd)
    }

    func testInternalPunctuationDoesNotSplitWords() {
        let tokens = tokenize("don't can't e-mail o'clock now.")
        XCTAssertEqual(texts(tokens), ["don't", "can't", "e-mail", "o'clock", "now."])
    }

    func testTokenIndicesSequentialAcrossParagraphs() {
        let tokens = Tokenizer.tokenize(chapterIndex: 3, paragraphs: [
            ParagraphInput(text: "One two."),
            ParagraphInput(text: "Three four five."),
        ])
        XCTAssertEqual(tokens.map(\.tokenIndex), [0, 1, 2, 3, 4])
        XCTAssertTrue(tokens.allSatisfy { $0.chapterIndex == 3 })
    }

    func testPlainTextSplitsOnBlankLines() {
        let tokens = Tokenizer.tokenize(text: "One two.\n\nThree four.\n\nFive six.")
        XCTAssertEqual(texts(tokens), ["One", "two.", "Three", "four.", "Five", "six."])
        XCTAssertEqual(tokens.filter(\.isParagraphStart).map(\.text), ["One", "Three", "Five"])
    }

    func testInitialsDoNotEndSentences() {
        let tokens = tokenize("J. R. Tolkien wrote books.")
        XCTAssertEqual(tokens[0].punctuationClass, .none)
        XCTAssertEqual(tokens[1].punctuationClass, .none)
    }

    func testFootnoteRefAndPositionContract() {
        let footnote = FootnoteRef(id: "n1", chapterIndex: 2, text: "A note.")
        XCTAssertEqual(footnote.id, "n1")
        XCTAssertEqual(footnote.chapterIndex, 2)
        let a = BookPosition(chapterIndex: 1, tokenIndex: 9)
        let b = BookPosition(chapterIndex: 2, tokenIndex: 0)
        let c = BookPosition(chapterIndex: 1, tokenIndex: 10)
        XCTAssertLessThan(a, b) // chapter dominates token
        XCTAssertLessThan(a, c)
    }
}
