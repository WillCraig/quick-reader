import CoreGraphics
import Foundation
import RsvpEngine
import Testing
import UIKit
@testable import QuickReader

// Workstream E tests (SPEC §4.1 ORP anchor, §4.5 Peek, §5 sync, §7.4 duplicates).
// UI gestures/rendering are not XCTest-driven here — see PR notes.

private func token(_ text: String, _ index: Int, _ cls: PunctuationClass = .none, paragraphStart: Bool = false) -> Token {
    Token(text: text, chapterIndex: 0, tokenIndex: index, characterOffset: index * 7,
          isParagraphStart: paragraphStart, punctuationClass: cls)
}

@Suite("ORP anchor invariance (§4.1)")
struct ORPAnchorTests {
    @Test("ORP center is invariant across words at stub-measured widths")
    func anchorInvariance() {
        // Direct ORP index mapping (§4.1 table, issue #151): rank by
        // letter/digit count (1–3→0, 4–5→1, 6–8→2, 9–12→3, 13+→4),
        // returned as a Character offset into the original word, so
        // punctuation never becomes the focal character (`1,000` → the
        // second digit; `Don't` → `o`).
        let expected: [(word: String, index: Int, char: Character)] = [
            ("a", 0, "a"),
            ("I", 0, "I"),
            ("the", 0, "t"),
            ("reading", 2, "a"),
            ("phenomenology", 4, "o"),
            ("Recommendations", 4, "m"),
            ("1,000", 2, "0"),
            ("x9!", 0, "x"),
            ("antidisestablishmentarianism", 4, "d"),
            ("Don't", 1, "o"),
        ]
        for (word, index, char) in expected {
            #expect(ORP.orpIndex(for: word) == index, "ORP index for \(word)")
            #expect(ORP.orpCharacter(in: word) == char, "ORP character for \(word)")
        }
        let width: CGFloat = 500
        let anchor = ORPGeometry.anchorX(width: width)
        #expect(anchor == 200)
        // Stub measurer: 10pt per Character, ORP width 10pt. Placed by
        // the asserted index above, the ORP center stays at the anchor.
        for (word, orpIndex, _) in expected {
            let preWidth = CGFloat(orpIndex) * 10
            let orpWidth: CGFloat = 10
            let origin = ORPGeometry.wordOriginX(anchorX: anchor, preORPWidth: preWidth, orpWidth: orpWidth)
            let center = ORPGeometry.orpCenterX(originX: origin, preORPWidth: preWidth, orpWidth: orpWidth)
            #expect(center == anchor, "word \(word) ORP drifted to \(center)")
        }
    }

    @Test("Pixel snapping lands on the display grid so glyphs never resample")
    func pixelSnapping() {
        // @3x: values snap to thirds; already-snapped values are stable.
        #expect(ORPGeometry.pixelSnapped(10.0, scale: 3) == 10.0)
        #expect(abs(ORPGeometry.pixelSnapped(10.2, scale: 3) - 31.0 / 3.0) < 0.001)
        #expect(abs(ORPGeometry.pixelSnapped(10.4, scale: 3) - 31.0 / 3.0) < 0.001)
        #expect(abs(ORPGeometry.pixelSnapped(10.6, scale: 3) - 32.0 / 3.0) < 0.001)
        // Degenerate scale passes the value through untouched.
        #expect(ORPGeometry.pixelSnapped(10.2, scale: 0) == 10.2)
        // Snapped ORP origins stay within half a pixel of the anchor.
        let anchor = ORPGeometry.pixelSnapped(ORPGeometry.anchorX(width: 390), scale: 3)
        #expect(abs(anchor - ORPGeometry.anchorX(width: 390)) <= 1.0 / 6.0 + 0.001)
    }

    @Test("Long words scale down around the anchor, short words never shrink")
    func fitScale() {
        #expect(ORPGeometry.fitScale(wordWidth: 100, availableWidth: 200) == 1)
        #expect(ORPGeometry.fitScale(wordWidth: 400, availableWidth: 200) == 0.5)
        #expect(ORPGeometry.fitScale(wordWidth: 0, availableWidth: 200) == 1)
    }

    @Test("Trail compresses to 2 in narrow windows and clamps to 0...6")
    func trailCompression() {
        #expect(ORPGeometry.effectiveTrailCount(setting: 4, width: 390) == 2)
        #expect(ORPGeometry.effectiveTrailCount(setting: 4, width: 800) == 4)
        #expect(ORPGeometry.effectiveTrailCount(setting: 0, width: 800) == 0)
        #expect(ORPGeometry.effectiveTrailCount(setting: 99, width: 800) == 6)
        #expect(ORPGeometry.effectiveTrailCount(setting: -3, width: 800) == 0)
    }

    @Test("Trail opacities follow §4.1 (2026-12 revision: subordinate trail)")
    func trailOpacities() {
        // The first upcoming word is no longer full-opacity: the trail must
        // read as clearly secondary to the current word (research doc).
        #expect(ORPGeometry.nextTrailOpacity(index: 0) == 0.55)
        #expect(ORPGeometry.nextTrailOpacity(index: 1) == 0.38)
        #expect(ORPGeometry.nextTrailOpacity(index: 2) == 0.26)
        #expect(ORPGeometry.nextTrailOpacity(index: 3) == 0.16)
        #expect(ORPGeometry.prevTrailOpacity(index: 0) == 0.35)
        #expect(ORPGeometry.prevTrailOpacity(index: 1) == 0.18)
        // Gentle recession: 1.0 / 0.92 / 0.84 / 0.76, floored at 0.6.
        #expect(ORPGeometry.trailScale(index: 0) == 1.0)
        #expect(ORPGeometry.trailScale(index: 1) == 0.92)
        #expect(ORPGeometry.trailScale(index: 2) == 0.84)
        #expect(ORPGeometry.trailScale(index: 9) == 0.6)
    }
}

@Suite("Real-font ORP shaping (§4.1/§14)")
struct RealFontShapingTests {
    @Test("Shaped words have sane ORP metrics at real SF sizes")
    func shapedMetrics() {
        let font = UIFont.systemFont(ofSize: 34, weight: .semibold)
        for word in ["a", "reading", "phenomenology", "antidisestablishmentarianism"] {
            let shaped = WordShaper.shape(
                text: word, font: font, orpCharIndex: orpIndex(word),
                orpColor: .systemRed, textColor: .white, orpBold: false, orpUnderline: false
            )
            #expect(shaped.totalWidth > 0)
            #expect(shaped.height > 0)
            #expect(shaped.preWidth >= 0)
            #expect(shaped.orpWidth > 0)
            #expect(shaped.preWidth + shaped.orpWidth <= shaped.totalWidth + 1.0)
            // Anchor invariance with real metrics (exact by construction).
            let anchor: CGFloat = 200
            let origin = ORPGeometry.wordOriginX(anchorX: anchor, preORPWidth: shaped.preWidth, orpWidth: shaped.orpWidth)
            #expect(ORPGeometry.orpCenterX(originX: origin, preORPWidth: shaped.preWidth, orpWidth: shaped.orpWidth) == anchor)
        }
    }
    private func orpIndex(_ word: String) -> Int { ORP.orpIndex(for: word) }

    // #90: rasterizing a shaped word must never trap when the bitmap
    // allocation/makeImage fails — degenerate sizes (empty word,
    // zero bounds, zero scale) still yield a valid >=1px image so
    // layout stays sane. A nil makeImage() under memory pressure
    // cannot be forced from a unit test; this pins the degenerate
    // end of the same fallback chain, and normal words still get a
    // real raster (not the transparent fallback).
    @Test("Degenerate shaping never crashes and yields a valid image (#90)")
    func degenerateShapingYieldsImage() {
        let font = UIFont.systemFont(ofSize: 34, weight: .semibold)
        for (word, scale) in [("", 1), ("a", 0)] as [(String, CGFloat)] {
            let shaped = WordShaper.shape(
                text: word, font: font, orpCharIndex: 0,
                orpColor: .systemRed, textColor: .white, orpBold: false, orpUnderline: false,
                contentsScale: scale)
            #expect(shaped.image.width >= 1)
            #expect(shaped.image.height >= 1)
        }
        // Normal word: real raster at the shaped pixel size.
        let shaped = WordShaper.shape(
            text: "reading", font: font, orpCharIndex: orpIndex("reading"),
            orpColor: .systemRed, textColor: .white, orpBold: false, orpUnderline: false)
        #expect(shaped.image.width >= Int(shaped.totalWidth.rounded(.up)))
        #expect(shaped.image.height >= 1)
    }
}

@Suite("RsvpStrip ORP shape cache and change detection (#104)")
@MainActor
struct RsvpStripORPCacheTests {
    private final class PrepareCounter { var count = 0 }

    private func color(_ word: ShapedWord, at charIndex: Int) -> UIColor? {
        word.attributed.attribute(.foregroundColor, at: charIndex, effectiveRange: nil) as? UIColor
    }

    @Test("Same text shaped with a different ORP index does not reuse the stale cache entry")
    func orpIndexIsPartOfCacheKey() {
        let view = RsvpStripUIView(frame: CGRect(x: 0, y: 0, width: 390, height: 80))
        view.currentORPIndex = 0
        let first = view.shaped(text: "reading", isORP: true)
        view.currentORPIndex = 2
        let second = view.shaped(text: "reading", isORP: true)
        // The ORP colour moved from index 0 to index 2.
        #expect(color(first, at: 0) != color(second, at: 0), "index 0 stays ORP-coloured after the anchor moved")
        #expect(color(first, at: 0) == color(second, at: 2), "ORP colour should land on index 2")
        #expect(color(first, at: 2) == color(second, at: 0), "index 2 was plain text colour before the move")
        #expect(first.preWidth == 0)
        #expect(second.preWidth > first.preWidth, "pre-ORP width must follow the new anchor")
        // Derived index (-1) for "reading" is 2, so it must hit the second entry.
        view.currentORPIndex = -1
        let derived = view.shaped(text: "reading", isORP: true)
        #expect(derived.preWidth == second.preWidth)
        #expect(color(derived, at: 2) == color(second, at: 2))
        // Non-ORP (trail) shaping uses the -1 sentinel: no ORP colour anywhere,
        // and it must not collide with an ORP shaping of the same text.
        let trail = view.shaped(text: "reading", isORP: false)
        #expect(trail.preWidth == 0)
        #expect(color(trail, at: 2) == color(trail, at: 0), "trail words must have no ORP colour")
        #expect(color(trail, at: 2) != color(second, at: 2), "trail entry must not reuse the ORP shaping")
    }

    private func strip(orpIndex: Int) -> RsvpStripView {
        RsvpStripView(
            style: RsvpStripStyle(), currentText: "hello world", currentORPIndex: orpIndex,
            previousTexts: [], nextTexts: [], chapterTitle: nil, isPlaying: true,
            frameDurationSeconds: 60.0 / 450, showsTitleCard: false,
            onAdvance: {}, onTapPlayPause: {}, onDoubleTap: {}, onLongPressPeek: {},
            onSpeedSwipe: { _ in }, onEdgeTap: { _ in }, onPinchFont: { _ in },
            onShowControls: {}, onPrepareAhead: { [] })
    }

    @Test("apply treats an ORP-only change as a change, so applyFrame redraws")
    func orpOnlyChangeAppliesFrame() {
        let view = RsvpStripUIView(frame: CGRect(x: 0, y: 0, width: 390, height: 80))
        let counter = PrepareCounter()
        // applyFrame buffers via onPrepareAhead; make/updateUIView install
        // callbacks, so set it here to count applyFrame runs.
        view.onPrepareAhead = { counter.count += 1; return [] }
        strip(orpIndex: 0).apply(to: view)
        #expect(counter.count == 1)
        strip(orpIndex: 4).apply(to: view)
        #expect(view.currentORPIndex == 4)
        #expect(counter.count == 2, "ORP-only change must trigger applyFrame")
        strip(orpIndex: 4).apply(to: view)
        #expect(counter.count == 2, "an unchanged frame must not re-apply")
    }
}

@Suite("RsvpStrip table-card accessibility (#105)")
@MainActor
struct RsvpStripTableCardAccessibilityTests {
    private func makeView() -> RsvpStripUIView {
        let view = RsvpStripUIView(frame: CGRect(x: 0, y: 0, width: 390, height: 80))
        view.currentText = "hello"
        return view
    }

    @Test("Layout without a table card leaves the strip label and button trait alone")
    func noCardLeavesStripAccessibilityAlone() {
        let view = makeView()
        view.applyFrame()
        #expect(view.accessibilityLabel == "hello")
        #expect(view.accessibilityTraits.contains(.button))
        view.layoutSubviews() // every subsequent layout pass
        #expect(view.accessibilityLabel == "hello", "layout wiped the strip label")
        #expect(view.accessibilityTraits.contains(.button), "layout removed the button trait")
    }

    @Test("Table card overrides the label while shown and restores the strip state when it goes away")
    func cardShownThenGoneRestoresStripAccessibility() {
        let view = makeView()
        view.tableCardCaption = "Chapter table"
        view.tableCardID = "0:5:Chapter table"
        view.applyFrame()
        #expect(view.accessibilityLabel == "Table — view. Tap to open the table in Full Page.")
        #expect(view.accessibilityTraits.contains(.button))
        view.layoutSubviews()
        #expect(view.accessibilityLabel == "Table — view. Tap to open the table in Full Page.")
        view.tableCardCaption = nil
        view.tableCardID = ""
        view.applyFrame()
        #expect(view.accessibilityLabel == "hello", "strip label was not restored after the card")
        #expect(view.accessibilityTraits.contains(.button), "button trait was not restored after the card")
        view.layoutSubviews()
        #expect(view.accessibilityLabel == "hello")
        #expect(view.accessibilityTraits.contains(.button))
    }
}

@Suite("Sentence splitting for Peek (§4.5)")
struct SentencePeekTests {
    private var chapter: [Token] {
        [
            token("Hello", 0, paragraphStart: true),
            token("world.", 1, .sentenceEnd),
            token("Second", 2),
            token("sentence!", 3, .sentenceEnd),
            token("A", 4, paragraphStart: true),
            token("fragment", 5, .paragraphEnd),
            token("Trailing", 6),
        ]
    }

    @Test("Sentences split on sentenceEnd and paragraphEnd")
    func splitting() {
        let sentences = SentencePeekModel.sentences(in: chapter)
        #expect(sentences.count == 4)
        #expect(sentences[0].tokenRange == 0..<2)
        #expect(sentences[1].tokenRange == 2..<4)
        #expect(sentences[2].tokenRange == 4..<6)
        #expect(sentences[3].tokenRange == 6..<7)
        #expect(sentences[1].text == "Second sentence!")
    }

    @Test("Peek around a middle word gives prev/current/next")
    func peekMiddle() throws {
        let peek = try #require(SentencePeekModel.peek(in: chapter, around: 3))
        #expect(peek.current.tokenRange == 2..<4)
        #expect(peek.previous?.tokenRange == 0..<2)
        #expect(peek.next?.tokenRange == 4..<6)
        #expect(peek.currentTokenIndex == 3)
    }

    @Test("Peek at book edges has nil neighbours, never crashes")
    func peekEdges() throws {
        let first = try #require(SentencePeekModel.peek(in: chapter, around: 0))
        #expect(first.previous == nil)
        #expect(first.current.tokenRange == 0..<2)
        let last = try #require(SentencePeekModel.peek(in: chapter, around: 6))
        #expect(last.next == nil)
        #expect(last.current.tokenRange == 6..<7)
        #expect(SentencePeekModel.peek(in: [], around: 0) == nil)
    }

    @Test("Heading tokens belong to no sentence and heading positions resolve forward (#253)")
    func headingsExcluded() throws {
        let chapter = [
            Token(text: "Chapter", tokenIndex: 0, isParagraphStart: true, isHeading: true),
            Token(text: "One", tokenIndex: 1, isHeading: true),
            token("Alpha", 2, paragraphStart: true),
            token("beta.", 3, .sentenceEnd),
            Token(text: "Section", tokenIndex: 4, isHeading: true),
            token("Gamma", 5, paragraphStart: true),
            token("delta!", 6, .sentenceEnd),
        ]
        let sentences = SentencePeekModel.sentences(in: chapter)
        #expect(sentences.count == 2)
        #expect(sentences[0].text == "Alpha beta.")
        #expect(sentences[0].tokenRange == 2..<4)
        #expect(sentences[1].text == "Gamma delta!")
        #expect(sentences[1].tokenRange == 5..<7)

        let atStart = try #require(SentencePeekModel.peek(in: chapter, around: 0))
        #expect(atStart.current.text == "Alpha beta.")
        #expect(atStart.currentTokenIndex == 2)
        #expect(atStart.previous == nil)

        let atMidHeading = try #require(SentencePeekModel.peek(in: chapter, around: 4))
        #expect(atMidHeading.current.text == "Gamma delta!")
        #expect(atMidHeading.previous?.text == "Alpha beta.")
        #expect(atMidHeading.currentTokenIndex == 5)
    }

    @Test("Paragraph-start token starts a new sentence without a prior terminator (#253)")
    func paragraphStartSplits() {
        let chapter = [
            token("One", 0, paragraphStart: true),
            token("two", 1),
            token("Three", 2, paragraphStart: true),
            token("four", 3, .sentenceEnd),
        ]
        let sentences = SentencePeekModel.sentences(in: chapter)
        #expect(sentences.map(\.text) == ["One two", "Three four"])
        #expect(sentences.map(\.tokenRange) == [0..<2, 2..<4])
    }
}

@Suite("Position sync: character offset <-> token (§5)")
struct PositionSyncTests {
    private var tokens: [Token] {
        [
            token("The", 0, paragraphStart: true),
            token("quick", 1),
            token("brown.", 2, .sentenceEnd),
            token("New", 3, paragraphStart: true),
            token("paragraph", 4),
        ]
    }

    @Test("Every token round-trips offset -> token -> offset")
    func roundTrip() throws {
        let built = ChapterTextBuilder.build(tokens: tokens)
        for index in tokens.indices {
            let offset = try #require(ChapterTextBuilder.characterOffset(ofToken: index, in: built))
            #expect(ChapterTextBuilder.tokenIndex(forCharacterOffset: offset, in: built) == index)
            // Middle of the token maps back to the same token.
            let mid = offset + max(0, (tokens[index].text.count - 1) / 2)
            #expect(ChapterTextBuilder.tokenIndex(forCharacterOffset: mid, in: built) == index)
        }
    }

    @Test("Offsets clamp to first/last token")
    func clamping() {
        let built = ChapterTextBuilder.build(tokens: tokens)
        #expect(ChapterTextBuilder.tokenIndex(forCharacterOffset: -10, in: built) == 0)
        #expect(ChapterTextBuilder.tokenIndex(forCharacterOffset: 10_000, in: built) == 4)
        #expect(ChapterTextBuilder.tokenIndex(forCharacterOffset: 0, in: ChapterTextBuilder.build(tokens: [])) == nil)
    }

    @Test("Paragraph break is \\n\\n in built text")
    func paragraphBreak() {
        let built = ChapterTextBuilder.build(tokens: tokens)
        #expect(built.text.contains("brown.\n\nNew"))
    }

    @Test("Multi-word heading uses spaces internally and breaks before body (#252)")
    func headingSpacing() {
        let tokens = [
            Token(text: "Chapter", tokenIndex: 0, isParagraphStart: true, isHeading: true),
            Token(text: "One", tokenIndex: 1, isHeading: true),
            token("Alpha", 2, paragraphStart: true),
            token("beta.", 3, .sentenceEnd),
        ]
        let built = ChapterTextBuilder.build(tokens: tokens)
        #expect(built.text == "Chapter One\n\nAlpha beta.")
        #expect(ChapterTextBuilder.characterOffset(ofToken: 1, in: built) == 8)
        #expect(ChapterTextBuilder.tokenIndex(
            forCharacterOffset: built.ranges[1].lowerBound, in: built
        ) == 1)
    }

    @Test("Footnote dagger shifts following ranges but token lookup still syncs")
    func footnoteShift() throws {
        let notes = [FootnoteRef(id: "n1", chapterIndex: 0, tokenIndex: 1, text: "A note.")]
        let content = FullPageContent.build(chapterTokens: tokens, footnotes: notes, tableMarkers: [], chapterIndex: 0)
        #expect(content.footnotes.count == 1)
        #expect(content.footnotes.first?.text == "A note.")
        // Token 2 ("brown.") still resolves by its (shifted) start offset.
        let range = try #require(content.characterRange(ofToken: 2))
        #expect(content.tokenIndex(forCharacterOffset: range.lowerBound) == 2)
        #expect(content.built.text.contains("†"))
    }

    @Test("RSVP<->FullPage exact sync: same BookPosition resolves in both")
    func exactSync() throws {
        let position = BookPosition(chapterIndex: 0, tokenIndex: 3)
        let built = ChapterTextBuilder.build(tokens: tokens)
        let offset = try #require(ChapterTextBuilder.characterOffset(ofToken: position.tokenIndex, in: built))
        let back = try #require(ChapterTextBuilder.tokenIndex(forCharacterOffset: offset, in: built))
        #expect(BookPosition(chapterIndex: 0, tokenIndex: back) == position)
    }
}

@Suite("Importer duplicates and hashing (§7.4)")
struct DuplicateTests {
    @Test("File hash is deterministic and content-sensitive")
    func hash() {
        let a = BookImporter.fileHash(data: Data("same".utf8))
        let b = BookImporter.fileHash(data: Data("same".utf8))
        let c = BookImporter.fileHash(data: Data("different".utf8))
        #expect(a == b)
        #expect(a != c)
        #expect(a.count == 64)
    }

    @Test("Same hash is a duplicate")
    func sameHash() {
        let existing = [ExistingBookIdentity(hash: "abc", title: "Other", author: "Someone")]
        let decision = DuplicateDetector.decide(existing: existing, candidateHash: "abc", candidateTitle: "New", candidateAuthor: "New")
        #expect(decision == .duplicate(existingIndex: 0, sameHash: true))
    }

    @Test("Same normalized title+author with different hash is a duplicate")
    func sameTitleAuthor() {
        let existing = [ExistingBookIdentity(hash: "xyz", title: "Utilitarianism", author: "John Stuart Mill")]
        let decision = DuplicateDetector.decide(
            existing: existing, candidateHash: "other",
            candidateTitle: "utilitarianism!", candidateAuthor: "john stuart mill"
        )
        #expect(decision == .duplicate(existingIndex: 0, sameHash: false))
    }

    @Test("Unrelated book is not a duplicate")
    func noDuplicate() {
        let existing = [ExistingBookIdentity(hash: "xyz", title: "Utilitarianism", author: "Mill")]
        let decision = DuplicateDetector.decide(existing: existing, candidateHash: "other", candidateTitle: "Middlemarch", candidateAuthor: "Eliot")
        #expect(decision == .none)
        #expect(DuplicateDetector.decide(existing: [], candidateHash: "x", candidateTitle: "T", candidateAuthor: "A") == .none)
    }
}

@Suite("Linear search (§5 fallback)")
struct LinearSearchTests {
    @Test("Phrase search returns token positions")
    func phrase() {
        let chapters: [[Token]] = [[
            token("The", 0), token("quick", 1), token("brown", 2), token("fox.", 3, .sentenceEnd),
        ], [
            token("Another", 0), token("quick", 1), token("one.", 2, .sentenceEnd),
        ]]
        // tokenIndexes in chapter 1 here reuse helper (chapterIndex 0 in tokens);
        // search uses enumeration index for chapter, which is what we assert.
        let results = LinearSearch.search(query: "quick brown", chapters: chapters)
        #expect(results == [BookPosition(chapterIndex: 0, tokenIndex: 1)])
        let single = LinearSearch.search(query: "QUICK", chapters: chapters)
        #expect(single == [
            BookPosition(chapterIndex: 0, tokenIndex: 1),
            BookPosition(chapterIndex: 1, tokenIndex: 1),
        ])
        #expect(LinearSearch.search(query: "quick", chapters: chapters, limit: 1) == [BookPosition(chapterIndex: 0, tokenIndex: 1)])
        #expect(LinearSearch.search(query: "", chapters: chapters).isEmpty)
    }

    @Test("Match beside U+0130 maps to its starting token (#120)")
    func dottedCapitalI() {
        // U+0130 lowercases to two scalars (i + combining dot above);
        // matches inside or after such a token belong to that token.
        let chapters: [[Token]] = [[
            token("İİx", 0), token("y", 1), token("target", 2),
        ]]
        #expect(LinearSearch.search(query: "x", chapters: chapters) == [BookPosition(chapterIndex: 0, tokenIndex: 0)])
        #expect(LinearSearch.search(query: "target", chapters: chapters) == [BookPosition(chapterIndex: 0, tokenIndex: 2)])
        #expect(LinearSearch.search(query: "İ", chapters: chapters) == [
            BookPosition(chapterIndex: 0, tokenIndex: 0),
            BookPosition(chapterIndex: 0, tokenIndex: 0),
        ])
    }
}

@Suite("Canonical contract (unified §4.2)")
struct CanonicalContractTests {
    @Test("FootnoteRef decodes pre-unification JSON without tokenIndex")
    func footnoteBackwardDecode() throws {
        let json = #"{"id":"n1","chapterIndex":2,"text":"A note."}"#
        let decoded = try JSONDecoder().decode(FootnoteRef.self, from: Data(json.utf8))
        #expect(decoded.tokenIndex == 0)
        #expect(decoded.text == "A note.")
    }

    @Test("FootnoteRef with tokenIndex round-trips (EpubKit anchor)")
    func footnoteRoundTrip() throws {
        let note = FootnoteRef(id: "n1", chapterIndex: 1, tokenIndex: 42, text: "Anchor.")
        let data = try JSONEncoder().encode(note)
        #expect(try JSONDecoder().decode(FootnoteRef.self, from: data) == note)
    }

    @Test("BookPosition is Hashable (EpubKit index sets)")
    func positionHashable() {
        let set: Set<BookPosition> = [BookPosition(chapterIndex: 0, tokenIndex: 1), BookPosition(chapterIndex: 0, tokenIndex: 1)]
        #expect(set.count == 1)
    }
}

@Suite("Block building: images/tables/verse in reading order (§5, #19–#21)")
struct FullPageBlockTests {
    private var tokens: [Token] {
        [
            Token(text: "Title", chapterIndex: 0, tokenIndex: 0, characterOffset: 0,
                  isParagraphStart: true, isHeading: true),
            token("One", 1, paragraphStart: true),
            token("two", 2),
            token("three.", 3, .sentenceEnd),
            token("Roses", 4, paragraphStart: true),
            token("red", 5),
            token("blue", 6),
        ]
    }

    private func content() -> FullPageContent {
        let image = TokenCacheFile.ImagePlacementData(
            chapterIndex: 0, tokenIndex: 3, href: "img.png", altText: "Diagram",
            data: Data([0x89, 0x50, 0x4E, 0x47]))
        let table = TokenCacheFile.TableMarker(chapterIndex: 0, tokenIndex: 4, rows: [["A", "B"]], caption: "T")
        let verse = TokenCacheFile.VerseBlockData(
            chapterIndex: 0, startTokenIndex: 4, kind: "verse",
            lines: [.init(start: 4, end: 6), .init(start: 6, end: 7)])
        return FullPageContent.build(
            chapterTokens: tokens, footnotes: [], tableMarkers: [table], chapterIndex: 0,
            imagePlacements: [image], verseBlocks: [verse])
    }

    @Test("Blocks interleave image/table at insertion tokens, verse stays one block")
    func blockOrder() throws {
        let blocks = content().blocks
        let kinds = blocks.map { block -> String in
            switch block.kind {
            case .heading: return "heading"
            case .paragraph: return "paragraph"
            case .verse: return "verse"
            case .image: return "image"
            case .table: return "table"
            }
        }
        // heading, "One two three." paragraph (image at its end token 3
        // lands before it? image tokenIndex 3 = before "three."), then
        // table+verse at 4.
        #expect(kinds.first == "heading")
        #expect(kinds.contains("image"))
        #expect(kinds.contains("verse"))
        #expect(kinds.contains("table"))
        let imageIdx = try #require(kinds.firstIndex(of: "image"))
        #expect(blocks[imageIdx].tokenRange == 3..<3)
        #expect(blocks[imageIdx].firstTokenIndex == 3)
        let verseIdx = try #require(kinds.firstIndex(of: "verse"))
        if case .verse(let kind, let lines) = blocks[verseIdx].kind {
            #expect(kind == "verse")
            #expect(lines.map { $0.map(\.text) } == [["Roses", "red"], ["blue"]])
        } else {
            Issue.record("expected verse block")
        }
        #expect(blocks[verseIdx].tokenRange == 4..<7)
    }

    @Test("Text blocks cover every token exactly once, in order")
    func tokenCoverage() {
        let covered = content().blocks.flatMap { block -> [Int] in
            Array(block.tokenRange)
        }
        #expect(covered == Array(0..<7))
    }

    @Test("Table rows survive into the block; empty-range sync unaffected")
    func tableBlock() throws {
        let content = content()
        let table = try #require(content.blocks.first { $0.isTable })
        if case .table(let marker) = table.kind {
            #expect(marker.rows == [["A", "B"]])
            #expect(marker.caption == "T")
        } else { Issue.record("expected table block") }
        // Token mapping still resolves through the built text (§4.2).
        let range = try #require(content.characterRange(ofToken: 5))
        #expect(content.tokenIndex(forCharacterOffset: range.lowerBound) == 5)
    }

    private func kindName(_ block: ContentBlock) -> String {
        switch block.kind {
        case .heading: return "heading"
        case .paragraph: return "paragraph"
        case .verse: return "verse"
        case .image: return "image"
        case .table: return "table"
        }
    }

    @Test("Image and table markers inside a verse range still appear (#119)")
    func insertionsInsideVerseRange() throws {
        // Tokens 0-1 prose, 2-6 verse, 7-8 prose. Image at 4 and table at
        // 5 sit strictly inside the verse token span, which the builder
        // consumes in one jump.
        let chapter = (0..<9).map { token("w\($0)", $0, paragraphStart: $0 == 0 || $0 == 7) }
        let image = TokenCacheFile.ImagePlacementData(
            chapterIndex: 0, tokenIndex: 4, href: "inside.png", altText: "Inside verse", data: nil)
        let table = TokenCacheFile.TableMarker(
            chapterIndex: 0, tokenIndex: 5, rows: [["V"]], caption: "Inside")
        let verse = TokenCacheFile.VerseBlockData(
            chapterIndex: 0, startTokenIndex: 2, kind: "verse",
            lines: [.init(start: 2, end: 4), .init(start: 4, end: 6)])
        let blocks = FullPageContent.build(
            chapterTokens: chapter, footnotes: [], tableMarkers: [table], chapterIndex: 0,
            imagePlacements: [image], verseBlocks: [verse]).blocks
        let kinds = blocks.map(kindName)

        #expect(kinds.contains("image"), "image inside verse range was dropped: \(kinds)")
        #expect(kinds.contains("table"), "table inside verse range was dropped: \(kinds)")
        let imageIdx = try #require(kinds.firstIndex(of: "image"))
        let tableIdx = try #require(kinds.firstIndex(of: "table"))
        let verseIdx = try #require(kinds.firstIndex(of: "verse"))
        #expect(blocks[imageIdx].tokenRange == 4..<4)
        #expect(blocks[tableIdx].tokenRange == 5..<5)
        // Verse stays one block; interior insertions attach after it and
        // before the following prose, in token order.
        #expect(verseIdx < imageIdx)
        #expect(imageIdx < tableIdx)
        let trailingParagraph = try #require(blocks.lastIndex { kindName($0) == "paragraph" && $0.tokenRange.lowerBound >= 6 })
        #expect(tableIdx < trailingParagraph)
    }

    @Test("Code-block interior insertions still appear, including at chapter end (#119)")
    func insertionsInsideCodeAtChapterEnd() throws {
        let chapter = (0..<5).map { token("c\($0)", $0, paragraphStart: $0 == 0) }
        let image = TokenCacheFile.ImagePlacementData(
            chapterIndex: 0, tokenIndex: 3, href: "code.png", altText: "Inside code", data: nil)
        let verse = TokenCacheFile.VerseBlockData(
            chapterIndex: 0, startTokenIndex: 1, kind: "code",
            lines: [.init(start: 1, end: 3), .init(start: 3, end: 5)])
        let blocks = FullPageContent.build(
            chapterTokens: chapter, footnotes: [], tableMarkers: [], chapterIndex: 0,
            imagePlacements: [image], verseBlocks: [verse]).blocks
        let kinds = blocks.map(kindName)
        #expect(kinds.contains("image"), "image inside trailing code block was dropped: \(kinds)")
        #expect(kinds.contains("verse"))
        let imageIdx = try #require(kinds.firstIndex(of: "image"))
        if case .image(let placement) = blocks[imageIdx].kind {
            #expect(placement.href == "code.png")
        } else {
            Issue.record("expected image block")
        }
    }

    @Test("Insertions stay in token order across prose, verse, and chapter end (#119)")
    func insertionOrder() throws {
        let chapter = (0..<8).map { token("w\($0)", $0, paragraphStart: $0 == 0 || $0 == 6) }
        let images = [
            TokenCacheFile.ImagePlacementData(chapterIndex: 0, tokenIndex: 1, href: "a.png", altText: "A", data: nil),
            TokenCacheFile.ImagePlacementData(chapterIndex: 0, tokenIndex: 4, href: "b.png", altText: "B", data: nil),
            TokenCacheFile.ImagePlacementData(chapterIndex: 0, tokenIndex: 8, href: "c.png", altText: "C", data: nil),
        ]
        let verse = TokenCacheFile.VerseBlockData(
            chapterIndex: 0, startTokenIndex: 2, kind: "verse",
            lines: [.init(start: 2, end: 4), .init(start: 4, end: 6)])
        let blocks = FullPageContent.build(
            chapterTokens: chapter, footnotes: [], tableMarkers: [], chapterIndex: 0,
            imagePlacements: images, verseBlocks: [verse]).blocks
        let hrefs = blocks.compactMap { block -> String? in
            if case .image(let placement) = block.kind { return placement.href }
            return nil
        }
        #expect(hrefs == ["a.png", "b.png", "c.png"])
        let kinds = blocks.map(kindName)
        let a = try #require(kinds.firstIndex(of: "image"))
        let verseIdx = try #require(kinds.firstIndex(of: "verse"))
        #expect(a < verseIdx)
    }
}

@Suite("True pagination: greedy pages + fragmentation (§5, #18)")
struct PaginationTests {
    @Test("Greedy packing: whole blocks, oversize block alone")
    func greedy() {
        let pages = BlockPaginator.pages(blockHeights: [100, 100, 100, 900, 100], pageHeight: 250, spacing: 10)
        #expect(pages == [0..<2, 2..<3, 3..<4, 4..<5])
        #expect(BlockPaginator.pages(blockHeights: [], pageHeight: 250, spacing: 10).isEmpty)
        #expect(BlockPaginator.pages(blockHeights: [50, 50], pageHeight: 250, spacing: 10) == [0..<2])
    }

    @Test("Page containing a token resolves through blocks to pages")
    func pageContaining() {
        let blocks = (0..<4).map { ContentBlock(kind: .paragraph([token("w\($0)", $0 * 10)]), tokenRange: ($0 * 10)..<($0 * 10 + 10)) }
        let pages = [0..<2, 2..<4]
        #expect(BlockPaginator.pageIndex(containing: 25, in: blocks, pages: pages) == 1)
        #expect(BlockPaginator.pageIndex(containing: 0, in: blocks, pages: pages) == 0)
        #expect(BlockPaginator.pageIndex(containing: 999, in: blocks, pages: pages) == 1)
    }

    @Test("Oversize paragraph fragments without losing or reordering tokens")
    func fragmentation() {
        let many = (0..<400).map { token("word\($0)", $0, paragraphStart: $0 == 0) }
        let block = ContentBlock(kind: .paragraph(many), tokenRange: 0..<400)
        let fragments = BlockPaginator.fragment([block], width: 300, fontSize: 17, pageHeight: 220)
        #expect(fragments.count > 1)
        let flattened = fragments.flatMap { fragment -> [Token] in
            if case .paragraph(let tokens) = fragment.kind { return tokens }
            return []
        }
        #expect(flattened.map(\.tokenIndex) == Array(0..<400))
        // Each fragment fits the page (no overflow slack, issue #151).
        for fragment in fragments {
            let height = BlockMeasurer.height(of: fragment, width: 300, fontSize: 17, maxHeight: 220)
            #expect(height <= 220, "fragment height \(height) exceeds page height 220")
        }
        assertMaximalParagraphFragments(fragments, width: 300, fontSize: 17, pageHeight: 220)
    }

    @Test("Paragraph prefix heights are non-decreasing so binary-search splits stay valid")
    func paragraphPrefixMonotonic() {
        let many = (0..<80).map { token("word\($0)", $0, paragraphStart: $0 == 0) }
        var previous = 0.0
        for end in 1...many.count {
            let prefix = ContentBlock(kind: .paragraph(Array(many[0..<end])), tokenRange: 0..<end)
            let height = BlockMeasurer.height(of: prefix, width: 300, fontSize: 17, maxHeight: .infinity)
            #expect(height + 0.001 >= previous, "prefix of \(end) tokens shrank from \(previous) to \(height)")
            previous = height
        }
    }

    @Test("Oversize heading fragments keep every token and stay within the page")
    func headingFragmentation() {
        let many = (0..<120).map { index in
            Token(text: "Head\(index)", chapterIndex: 0, tokenIndex: index, characterOffset: index * 7,
                  isParagraphStart: index == 0, isHeading: true)
        }
        let block = ContentBlock(kind: .heading(many), tokenRange: 0..<120)
        let fragments = BlockPaginator.fragment([block], width: 280, fontSize: 18, pageHeight: 160)
        #expect(fragments.count > 1)
        let flattened = fragments.flatMap { fragment -> [Token] in
            if case .heading(let tokens) = fragment.kind { return tokens }
            return []
        }
        #expect(flattened.map(\.tokenIndex) == Array(0..<120))
        for fragment in fragments {
            let height = BlockMeasurer.height(of: fragment, width: 280, fontSize: 18, maxHeight: 160)
            #expect(height <= 160, "heading fragment height \(height) exceeds page height 160")
        }
        assertMaximalHeadingFragments(fragments, width: 280, fontSize: 18, pageHeight: 160)
    }

    @Test("Oversize verse fragments by whole lines without dropping tokens")
    func verseFragmentation() {
        var lines: [[Token]] = []
        var tokens: [Token] = []
        var index = 0
        for line in 0..<40 {
            let lineTokens = (0..<6).map { offset -> Token in
                let tok = token("v\(line)w\(offset)", index, paragraphStart: index == 0)
                index += 1
                return tok
            }
            lines.append(lineTokens)
            tokens.append(contentsOf: lineTokens)
        }
        let block = ContentBlock(kind: .verse(kind: "verse", lines: lines), tokenRange: 0..<tokens.count)
        let fragments = BlockPaginator.fragment([block], width: 260, fontSize: 17, pageHeight: 180)
        #expect(fragments.count > 1)
        let flattened = fragments.flatMap { fragment -> [Token] in
            if case .verse(_, let fragmentLines) = fragment.kind { return fragmentLines.flatMap { $0 } }
            return []
        }
        #expect(flattened.map(\.tokenIndex) == tokens.map(\.tokenIndex))
        for fragment in fragments {
            if case .verse(_, let fragmentLines) = fragment.kind {
                #expect(!fragmentLines.isEmpty)
            }
            let height = BlockMeasurer.height(of: fragment, width: 260, fontSize: 17, maxHeight: 180)
            #expect(height <= 180, "verse fragment height \(height) exceeds page height 180")
        }
        assertMaximalVerseFragments(fragments, width: 260, fontSize: 17, pageHeight: 180)
    }

    @Test("Oversize table fragments by row groups covering every row")
    func tableFragmentation() {
        let rows = (0..<30).map { row in ["R\(row)C0 wrapping cell text", "R\(row)C1 wrapping cell text"] }
        let marker = TokenCacheFile.TableMarker(chapterIndex: 0, tokenIndex: 0, rows: rows, caption: "Grid")
        let block = ContentBlock(kind: .table(marker), tokenRange: 0..<0)
        let fragments = BlockPaginator.fragment([block], width: 280, fontSize: 17, pageHeight: 200)
        #expect(fragments.count > 1)
        var covered: [Int] = []
        for fragment in fragments {
            let range = fragment.tableRowRange ?? 0..<rows.count
            covered.append(contentsOf: range)
            let height = BlockMeasurer.tableHeight(rows: Array(rows[range]), width: 280, fontSize: 17)
            #expect(height <= 200 || range.count == 1, "table fragment height \(height) exceeds page height 200")
        }
        #expect(covered == Array(0..<rows.count))
        assertMaximalTableFragments(fragments, rows: rows, width: 280, fontSize: 17, pageHeight: 200)
    }

    @Test("A single overflowing token still becomes its own fragment")
    func singleTokenOverflow() {
        let tokens = [token("supercalifragilistic", 0, paragraphStart: true), token("expialidocious", 1)]
        let block = ContentBlock(kind: .paragraph(tokens), tokenRange: 0..<2)
        let fragments = BlockPaginator.fragment([block], width: 80, fontSize: 28, pageHeight: 8)
        #expect(fragments.count == 2)
        let flattened = fragments.flatMap { fragment -> [Token] in
            if case .paragraph(let slice) = fragment.kind { return slice }
            return []
        }
        #expect(flattened.map(\.tokenIndex) == [0, 1])
        for fragment in fragments {
            if case .paragraph(let slice) = fragment.kind {
                #expect(slice.count == 1)
            }
        }
    }

    @Test("Footnote lookup is precomputed on FullPageContent")
    func footnoteMap() {
        let notes = [
            FootnoteRef(id: "n1", chapterIndex: 0, tokenIndex: 1, text: "First."),
            FootnoteRef(id: "n3", chapterIndex: 0, tokenIndex: 3, text: "Second."),
        ]
        let chapter = (0..<5).map { token("w\($0)", $0, paragraphStart: $0 == 0) }
        let content = FullPageContent.build(chapterTokens: chapter, footnotes: notes, tableMarkers: [], chapterIndex: 0)
        #expect(content.footnoteByToken[1] == "First.")
        #expect(content.footnoteByToken[3] == "Second.")
        #expect(content.footnoteByToken[0] == nil)
    }

    @Test("Layout signature is stable, cheap, and changes with chapter identity")
    func layoutSignature() {
        let chapter = (0..<12).map { token("word\($0)", $0, paragraphStart: $0 == 0) }
        let first = FullPageContent.build(chapterTokens: chapter, footnotes: [], tableMarkers: [], chapterIndex: 0)
        let again = FullPageContent.build(chapterTokens: chapter, footnotes: [], tableMarkers: [], chapterIndex: 0)
        let otherChapter = FullPageContent.build(chapterTokens: chapter, footnotes: [], tableMarkers: [], chapterIndex: 1)
        var edited = chapter
        edited[5] = token("changed", 5)
        let changed = FullPageContent.build(chapterTokens: edited, footnotes: [], tableMarkers: [], chapterIndex: 0)
        #expect(first.signature == again.signature)
        #expect(first.signature != otherChapter.signature)
        #expect(first.signature != changed.signature)
        #expect(!first.signature.contains(first.built.text))
    }

    private func assertMaximalParagraphFragments(_ fragments: [ContentBlock], width: Double, fontSize: Double, pageHeight: Double) {
        for (index, fragment) in fragments.enumerated() {
            guard case .paragraph(let tokens) = fragment.kind else {
                Issue.record("expected paragraph fragment")
                continue
            }
            #expect(!tokens.isEmpty)
            if index == fragments.count - 1 { continue }
            guard case .paragraph(let nextTokens) = fragments[index + 1].kind, let next = nextTokens.first else { continue }
            if tokens.count == 1 {
                let alone = BlockMeasurer.height(of: fragment, width: width, fontSize: fontSize, maxHeight: .infinity)
                if alone > pageHeight { continue }
            }
            let grown = ContentBlock(kind: .paragraph(tokens + [next]), tokenRange: fragment.tokenRange)
            let grownHeight = BlockMeasurer.height(of: grown, width: width, fontSize: fontSize, maxHeight: .infinity)
            #expect(grownHeight > pageHeight, "paragraph fragment \(index) was not maximal")
        }
    }

    private func assertMaximalHeadingFragments(_ fragments: [ContentBlock], width: Double, fontSize: Double, pageHeight: Double) {
        for (index, fragment) in fragments.enumerated() {
            guard case .heading(let tokens) = fragment.kind else {
                Issue.record("expected heading fragment")
                continue
            }
            #expect(!tokens.isEmpty)
            if index == fragments.count - 1 { continue }
            guard case .heading(let nextTokens) = fragments[index + 1].kind, let next = nextTokens.first else { continue }
            if tokens.count == 1 {
                let alone = BlockMeasurer.height(of: fragment, width: width, fontSize: fontSize, maxHeight: .infinity)
                if alone > pageHeight { continue }
            }
            let grown = ContentBlock(kind: .heading(tokens + [next]), tokenRange: fragment.tokenRange)
            let grownHeight = BlockMeasurer.height(of: grown, width: width, fontSize: fontSize, maxHeight: .infinity)
            #expect(grownHeight > pageHeight, "heading fragment \(index) was not maximal")
        }
    }

    private func assertMaximalVerseFragments(_ fragments: [ContentBlock], width: Double, fontSize: Double, pageHeight: Double) {
        for (index, fragment) in fragments.enumerated() {
            guard case .verse(let kind, let lines) = fragment.kind else {
                Issue.record("expected verse fragment")
                continue
            }
            #expect(!lines.isEmpty)
            if index == fragments.count - 1 { continue }
            guard case .verse(_, let nextLines) = fragments[index + 1].kind, let next = nextLines.first else { continue }
            if lines.count == 1 {
                let alone = BlockMeasurer.height(of: fragment, width: width, fontSize: fontSize, maxHeight: .infinity)
                if alone > pageHeight { continue }
            }
            let grown = ContentBlock(kind: .verse(kind: kind, lines: lines + [next]), tokenRange: fragment.tokenRange)
            let grownHeight = BlockMeasurer.height(of: grown, width: width, fontSize: fontSize, maxHeight: .infinity)
            #expect(grownHeight > pageHeight, "verse fragment \(index) was not maximal")
        }
    }

    private func assertMaximalTableFragments(_ fragments: [ContentBlock], rows: [[String]], width: Double, fontSize: Double, pageHeight: Double) {
        for (index, fragment) in fragments.enumerated() {
            let range = fragment.tableRowRange ?? 0..<rows.count
            #expect(!range.isEmpty)
            if index == fragments.count - 1 { continue }
            if range.count == 1 {
                let alone = BlockMeasurer.tableHeight(rows: Array(rows[range]), width: width, fontSize: fontSize)
                if alone > pageHeight { continue }
            }
            let grown = range.lowerBound..<(range.upperBound + 1)
            guard grown.upperBound <= rows.count else { continue }
            let grownHeight = BlockMeasurer.tableHeight(rows: Array(rows[grown]), width: width, fontSize: fontSize)
            #expect(grownHeight > pageHeight, "table fragment \(index) was not maximal")
        }
    }
}

@Suite("Full Page landing after chapter change (#236)")
struct FullPageLandingTests {
    @Test("Contents jump after paging lands on the new chapter start")
    func contentsJumpAfterPaging() {
        var landing = FullPagePaginationLanding()
        landing.applyHighlight(0)
        let start = landing.tokenAfterPagination(chapterIndex: 0)
        #expect(start == 0)
        // Paging updates the anchor, not highlightToken. TOC then sets
        // highlightToken = 0 again, so onChange does not run.
        landing.applyPageTurn(firstVisibleToken: 80)
        let jumped = landing.tokenAfterPagination(chapterIndex: 1)
        #expect(jumped == 0)
    }

    @Test("Search jump lands on the hit even when highlightToken is unchanged")
    func searchJumpSameTokenIndex() {
        var landing = FullPagePaginationLanding()
        landing.applyHighlight(50)
        let start = landing.tokenAfterPagination(chapterIndex: 0)
        #expect(start == 50)
        landing.applyPageTurn(firstVisibleToken: 120)
        // Same token index in another chapter leaves highlightToken at 50.
        let jumped = landing.tokenAfterPagination(chapterIndex: 1)
        #expect(jumped == 50)
    }

    @Test("Same-chapter re-pagination keeps the current page anchor")
    func sameChapterKeepsAnchor() {
        var landing = FullPagePaginationLanding()
        landing.applyHighlight(0)
        let start = landing.tokenAfterPagination(chapterIndex: 0)
        #expect(start == 0)
        landing.applyPageTurn(firstVisibleToken: 80)
        let relaid = landing.tokenAfterPagination(chapterIndex: 0)
        #expect(relaid == 80)
    }

    @Test("Chapter jump with no highlight lands on the chapter start")
    func chapterJumpWithoutHighlight() {
        var landing = FullPagePaginationLanding()
        landing.applyHighlight(nil)
        let start = landing.tokenAfterPagination(chapterIndex: 0)
        #expect(start == 0)
        landing.applyPageTurn(firstVisibleToken: 40)
        let jumped = landing.tokenAfterPagination(chapterIndex: 2)
        #expect(jumped == 0)
    }

    @Test("Opening directly in Full Page lands on the restored token when no highlight is set (#244)")
    func initialRestoredToken() {
        #expect(FullPagePaginationLanding.initialToken(highlightToken: nil, initialToken: 500) == 500)
        #expect(FullPagePaginationLanding.initialToken(highlightToken: 42, initialToken: 500) == 42)
        #expect(FullPagePaginationLanding.initialToken(highlightToken: nil, initialToken: nil) == 0)
        #expect(FullPagePaginationLanding.initialToken(highlightToken: nil, initialToken: -3) == 0)

        var landing = FullPagePaginationLanding()
        let token = FullPagePaginationLanding.initialToken(highlightToken: nil, initialToken: 500)
        landing.applyHighlight(token)
        // Parent highlight is still nil on direct Full Page open and must
        // not erase the restored landing token before first pagination.
        landing.syncParentHighlight(nil)
        #expect(landing.tokenAfterPagination(chapterIndex: 0) == 500)
        // A real Contents jump supplies highlight 0, which must win.
        landing.syncParentHighlight(0)
        #expect(landing.tokenAfterPagination(chapterIndex: 1) == 0)
    }

    @Test("Same-chapter landing falls back through highlight then target")
    func sameChapterFallbacks() {
        var landing = FullPagePaginationLanding()
        landing.applyHighlight(0)
        let start = landing.tokenAfterPagination(chapterIndex: 0)
        #expect(start == 0)

        landing.anchorToken = nil
        landing.highlightToken = 12
        landing.targetToken = 7
        let highlightFallback = landing.tokenAfterPagination(chapterIndex: 0)
        #expect(highlightFallback == 12)

        landing.anchorToken = nil
        landing.highlightToken = nil
        landing.targetToken = 7
        let targetFallback = landing.tokenAfterPagination(chapterIndex: 0)
        #expect(targetFallback == 7)
    }
}

@Suite("Reader progress commit and Teleprompter navigation (#246/#247)")
struct ReaderProgressSyncTests {
    @Test("Full Page save commits the visible token over the stale entry token")
    func fullPageCommitsVisibleToken() {
        let entry = BookPosition(chapterIndex: 2, tokenIndex: 10)
        let saved = ReaderPositionCommitPolicy.positionToSave(
            position: entry,
            mode: .fullPage,
            fullPageVisibleToken: 42
        )
        #expect(saved == BookPosition(chapterIndex: 2, tokenIndex: 42))
        #expect(ReaderPositionCommitPolicy.positionToSave(
            position: entry, mode: .fullPage, fullPageVisibleToken: -1
        ) == BookPosition(chapterIndex: 2, tokenIndex: 0))
    }

    @Test("RSVP and Teleprompter save their live position unchanged")
    func otherModesKeepPosition() {
        let live = BookPosition(chapterIndex: 1, tokenIndex: 30)
        #expect(ReaderPositionCommitPolicy.positionToSave(
            position: live, mode: .rsvp, fullPageVisibleToken: 99
        ) == live)
        #expect(ReaderPositionCommitPolicy.positionToSave(
            position: live, mode: .teleprompter, fullPageVisibleToken: 99
        ) == live)
    }

    @Test("External Teleprompter jumps restart the view at the target token (#247)")
    func teleprompterExternalJumpRestarts() {
        var session = TeleprompterSessionState()
        let initialViewID = session.viewID
        session.open(at: BookPosition(chapterIndex: 0, tokenIndex: 20))
        #expect(session.startToken == 20)
        #expect(session.viewID == initialViewID + 1)

        let openViewID = session.viewID
        // Same-chapter Contents pick back to token 0 must still recreate
        // the view even though startToken moves from 20 to 0.
        session.jumpExternally(to: BookPosition(chapterIndex: 0, tokenIndex: 0))
        #expect(session.startToken == 0)
        #expect(session.viewID == openViewID + 1)

        // A chapter jump lands at chapter start instead of clamping the
        // previous chapter's token index into the new chapter.
        session.jumpExternally(to: BookPosition(chapterIndex: 1, tokenIndex: 0))
        let chapterOneTokens = [Token(text: "a", chapterIndex: 1, tokenIndex: 0),
                                Token(text: "b", chapterIndex: 1, tokenIndex: 1)]
        let playback = TeleprompterPlayback(
            tokens: chapterOneTokens,
            startTokenIndex: session.startToken,
            pacer: TeleprompterPacer(wpm: 300)
        )
        #expect(playback.currentTokenIndex == 0)
    }

    @Test("Restored token adopt does not recreate an existing Teleprompter view")
    func adoptRestoredTokenKeepsViewID() {
        var session = TeleprompterSessionState()
        session.open(at: BookPosition(chapterIndex: 0, tokenIndex: 10))
        let viewID = session.viewID
        session.adoptRestoredToken(25)
        #expect(session.startToken == 25)
        #expect(session.viewID == viewID)
    }
}

@Suite("Dictionary term cleaning (§5, #22)")
struct DictionaryTermTests {
    @Test("Strips surrounding punctuation and quotes")
    func cleaning() {
        #expect(DictionaryTerm.term(from: "\"hello,\"") == "hello")
        #expect(DictionaryTerm.term(from: "(reading)") == "reading")
        #expect(DictionaryTerm.term(from: "well-known") == "well-known")
    }

    @Test("Rejects single letters, numbers and pure punctuation")
    func rejecting() {
        #expect(DictionaryTerm.term(from: "a") == nil)
        #expect(DictionaryTerm.term(from: "42") == nil)
        #expect(DictionaryTerm.term(from: "—") == nil)
        #expect(DictionaryTerm.term(from: "") == nil)
    }
}

@Suite("Verse line stepping (§5, #21)")
struct VerseStepperTests {
    private var blocks: [TokenCacheFile.VerseBlockData] {
        [
            .init(chapterIndex: 0, startTokenIndex: 4, kind: "verse",
                  lines: [.init(start: 4, end: 6), .init(start: 6, end: 9), .init(start: 9, end: 10)]),
            .init(chapterIndex: 1, startTokenIndex: 4, kind: "code",
                  lines: [.init(start: 4, end: 5)]),
        ]
    }

    @Test("Next line start from anywhere in a line; nil past the last line")
    func stepping() {
        #expect(VerseLineStepper.nextLineStart(after: 4, chapterIndex: 0, in: blocks) == 6)
        #expect(VerseLineStepper.nextLineStart(after: 5, chapterIndex: 0, in: blocks) == 6)
        #expect(VerseLineStepper.nextLineStart(after: 8, chapterIndex: 0, in: blocks) == 9)
        #expect(VerseLineStepper.nextLineStart(after: 9, chapterIndex: 0, in: blocks) == nil)
    }

    @Test("Chapter-scoped: same token index in another chapter is not verse")
    func chapterScoped() {
        #expect(VerseLineStepper.verseBlock(containing: 5, chapterIndex: 0, in: blocks) != nil)
        #expect(VerseLineStepper.verseBlock(containing: 5, chapterIndex: 1, in: blocks) == nil)
        #expect(VerseLineStepper.nextLineStart(after: 0, chapterIndex: 0, in: blocks) == nil)
    }
}

@Suite("Token cache backcompatibility (issues #19–#21 additive fields)")
struct TokenCacheBackcompatTests {
    @Test("Pre-#19 cache JSON (no new keys, bare table markers) still decodes")
    func legacyDecode() throws {
        let cache = TokenCacheFile(
            chapters: [[token("Hello", 0, paragraphStart: true)]],
            chapterTitles: ["Ch"],
            tableRefs: [.init(chapterIndex: 0, tokenIndex: 1)])
        let rawObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(cache))
        var object = try #require(rawObject as? [String: Any])
        object.removeValue(forKey: "imagePlacements")
        object.removeValue(forKey: "verseBlocks")
        object["tableRefs"] = [["chapterIndex": 0, "tokenIndex": 1]]
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(TokenCacheFile.self, from: legacy)
        #expect(decoded.imagePlacements.isEmpty)
        #expect(decoded.verseBlocks.isEmpty)
        #expect(decoded.tableRefs == [.init(chapterIndex: 0, tokenIndex: 1)])
        #expect(decoded.chapters.first?.first?.text == "Hello")
    }

    @Test("New fields round-trip")
    func roundTrip() throws {
        let cache = TokenCacheFile(
            chapters: [[token("Hello", 0, paragraphStart: true)]],
            chapterTitles: ["Ch"],
            tableRefs: [.init(chapterIndex: 0, tokenIndex: 1, rows: [["A"]], caption: "Cap")],
            imagePlacements: [.init(chapterIndex: 0, tokenIndex: 0, href: "i.png", altText: "Alt", data: Data([1, 2]))],
            verseBlocks: [.init(chapterIndex: 0, startTokenIndex: 0, kind: "verse", lines: [.init(start: 0, end: 1)])])
        let decoded = try JSONDecoder().decode(TokenCacheFile.self, from: JSONEncoder().encode(cache))
        #expect(decoded.chapters == cache.chapters)
        #expect(decoded.chapterTitles == cache.chapterTitles)
        #expect(decoded.tableRefs == cache.tableRefs)
        #expect(decoded.verseBlocks == cache.verseBlocks)
        #expect(decoded.imagePlacements.count == 1)
        #expect(decoded.imagePlacements[0].href == "i.png")
        #expect(decoded.imagePlacements[0].altText == "Alt")
        // #124: image bytes live in sidecar files, not cache JSON.
        #expect(decoded.imagePlacements[0].data == nil)
    }
}

@Suite("Selected-font measurement (§10, #30)")
struct SelectedFontMeasurementTests {
    // Short tokens: at the widths below SF fits more words per line
    // than Monospaced (whose advance + space is wider), so the mono
    // measurements must wrap to strictly more lines. (Long words at
    // narrow widths wrap one-per-line in BOTH fonts and tie.)
    private func words(_ count: Int) -> [Token] {
        (0..<count).map { token("aa", $0) }
    }

    @Test("Paragraph height follows the selected font (mono wraps taller than SF)")
    func paragraphFontSensitivity() {
        let block = ContentBlock(kind: .paragraph(words(60)), tokenRange: 0..<60)
        let sf = BlockMeasurer.height(of: block, width: 160, fontSize: 20, maxHeight: 1000, fontName: "SF Pro")
        let mono = BlockMeasurer.height(of: block, width: 160, fontSize: 20, maxHeight: 1000, fontName: "Monospaced")
        #expect(mono > sf)
        // Default parameter is the pre-#30 SF behaviour (call-site compat).
        #expect(BlockMeasurer.height(of: block, width: 160, fontSize: 20, maxHeight: 1000) == sf)
    }

    @Test("Heading measurement uses the selected font at bold weight")
    func headingFontSensitivity() {
        let block = ContentBlock(kind: .heading(words(24)), tokenRange: 0..<24)
        let sf = BlockMeasurer.height(of: block, width: 160, fontSize: 18, maxHeight: 1000, fontName: "SF Pro")
        let mono = BlockMeasurer.height(of: block, width: 160, fontSize: 18, maxHeight: 1000, fontName: "Monospaced")
        #expect(mono > sf)
        #expect(qrFont(name: "SF Pro", size: 20, weight: .bold).pointSize == 20)
    }

    @Test("Verse honours the selected font; code stays monospaced regardless")
    func verseFontSensitivity() {
        let lines = [words(12), words(12)]
        let verse = ContentBlock(kind: .verse(kind: "verse", lines: lines), tokenRange: 0..<24)
        let sf = BlockMeasurer.height(of: verse, width: 150, fontSize: 18, maxHeight: 1000, fontName: "SF Pro")
        let mono = BlockMeasurer.height(of: verse, width: 150, fontSize: 18, maxHeight: 1000, fontName: "Monospaced")
        #expect(mono > sf)
        let code = ContentBlock(kind: .verse(kind: "code", lines: lines), tokenRange: 0..<24)
        let codeSF = BlockMeasurer.height(of: code, width: 150, fontSize: 18, maxHeight: 1000, fontName: "SF Pro")
        let codeGeo = BlockMeasurer.height(of: code, width: 150, fontSize: 18, maxHeight: 1000, fontName: "Georgia")
        #expect(codeSF == codeGeo)
    }

    @Test("Table cell height follows the selected font")
    func tableFontSensitivity() {
        let cell = (0..<24).map { _ in "aa" }.joined(separator: " ")
        let rows = [[cell, cell]]
        let sf = BlockMeasurer.tableHeight(rows: rows, width: 240, fontSize: 17, fontName: "SF Pro")
        let mono = BlockMeasurer.tableHeight(rows: rows, width: 240, fontSize: 17, fontName: "Monospaced")
        #expect(mono > sf)
    }

    @Test("Fragmentation in a wide font needs at least as many fragments, all fitting")
    func fragmentationFontSensitivity() {
        let many = (0..<300).map { token("word\($0)", $0, paragraphStart: $0 == 0) }
        let block = ContentBlock(kind: .paragraph(many), tokenRange: 0..<300)
        let sfFragments = BlockPaginator.fragment([block], width: 260, fontSize: 19, pageHeight: 240, fontName: "SF Pro")
        let monoFragments = BlockPaginator.fragment([block], width: 260, fontSize: 19, pageHeight: 240, fontName: "Monospaced")
        #expect(monoFragments.count >= sfFragments.count)
        for fragment in monoFragments {
            let height = BlockMeasurer.height(of: fragment, width: 260, fontSize: 19, maxHeight: 240, fontName: "Monospaced")
            #expect(height <= 240, "fragment height \(height) exceeds page height 240")
        }
        let flattened = monoFragments.flatMap { fragment -> [Token] in
            if case .paragraph(let tokens) = fragment.kind { return tokens }
            return []
        }
        #expect(flattened.map(\.tokenIndex) == Array(0..<300))
    }

    @Test("Unknown/imported-missing font names fall back to a sized system font")
    func unknownFontFallback() {
        // Verify the fallback face itself (issue #151), not just the size:
        // an unavailable name resolves to the regular system font.
        let system = UIFont.systemFont(ofSize: 22)
        for name in ["NoSuchImportedFaceXYZ", "OpenDyslexic"] {
            let font = qrFont(name: name, size: 22)
            #expect(font.pointSize == 22)
            #expect(font.familyName == system.familyName, "\(name) should fall back to the system family")
            #expect(font.fontName == system.fontName, "\(name) should fall back to the system face")
            #expect(font.fontName != name)
        }
    }
}

@Suite("RSVP table card decision (§5, #20 remainder)")
struct RsvpTableCardTests {
    private var markers: [TokenCacheFile.TableMarker] {
        [
            .init(chapterIndex: 0, tokenIndex: 4, rows: [["A"]], caption: "Tides"),
            .init(chapterIndex: 0, tokenIndex: 10, rows: [["B"]]),
            .init(chapterIndex: 1, tokenIndex: 4, rows: [["C"]], caption: "Other"),
        ]
    }

    @Test("Exact insertion-token match; neighbours and other chapters miss")
    func exactMatch() {
        #expect(RsvpTableCardPolicy.marker(at: BookPosition(chapterIndex: 0, tokenIndex: 4), in: markers)?.caption == "Tides")
        #expect(RsvpTableCardPolicy.marker(at: BookPosition(chapterIndex: 0, tokenIndex: 3), in: markers) == nil)
        #expect(RsvpTableCardPolicy.marker(at: BookPosition(chapterIndex: 0, tokenIndex: 5), in: markers) == nil)
        #expect(RsvpTableCardPolicy.marker(at: BookPosition(chapterIndex: 1, tokenIndex: 4), in: markers)?.caption == "Other")
        #expect(RsvpTableCardPolicy.marker(at: BookPosition(chapterIndex: 0, tokenIndex: 4), in: []) == nil)
    }

    @Test("End-of-chapter marker matches only at the chapter's last token")
    func endOfChapter() {
        let endOnly = [TokenCacheFile.TableMarker(chapterIndex: 0, tokenIndex: 10, rows: [["B"]])]
        #expect(RsvpTableCardPolicy.endOfChapterMarker(at: BookPosition(chapterIndex: 0, tokenIndex: 9), chapterTokenCount: 10, in: endOnly) != nil)
        #expect(RsvpTableCardPolicy.endOfChapterMarker(at: BookPosition(chapterIndex: 0, tokenIndex: 8), chapterTokenCount: 10, in: endOnly) == nil)
        #expect(RsvpTableCardPolicy.endOfChapterMarker(at: BookPosition(chapterIndex: 1, tokenIndex: 9), chapterTokenCount: 10, in: endOnly) == nil)
        #expect(RsvpTableCardPolicy.endOfChapterMarker(at: BookPosition(chapterIndex: 0, tokenIndex: 9), chapterTokenCount: 0, in: endOnly) == nil)
        // A mid-chapter marker at the last token is not an end marker.
        let mid = [TokenCacheFile.TableMarker(chapterIndex: 0, tokenIndex: 9, rows: [["B"]])]
        #expect(RsvpTableCardPolicy.endOfChapterMarker(at: BookPosition(chapterIndex: 0, tokenIndex: 9), chapterTokenCount: 10, in: mid) == nil)
        #expect(RsvpTableCardPolicy.marker(at: BookPosition(chapterIndex: 0, tokenIndex: 9), in: mid) != nil)
    }

    @Test("Card IDs are stable per marker and distinct across insertions")
    func cardIDs() {
        let a = TokenCacheFile.TableMarker(chapterIndex: 0, tokenIndex: 4, rows: [["A"]], caption: "Tides")
        let b = TokenCacheFile.TableMarker(chapterIndex: 0, tokenIndex: 10, rows: [["B"]])
        #expect(RsvpTableCardPolicy.cardID(for: a) == RsvpTableCardPolicy.cardID(for: a))
        #expect(RsvpTableCardPolicy.cardID(for: a) != RsvpTableCardPolicy.cardID(for: b))
    }

    @Test("Advance visits every token once; card fires exactly at insertion (no double-skip)")
    func noDoubleSkip() {
        let chapter = (0..<10).map { token("w\($0)", $0) }
        let table = TokenCacheFile.TableMarker(chapterIndex: 0, tokenIndex: 4, rows: [["A", "B"]], caption: "T")
        var cursor = RsvpCursor(chapters: [chapter], position: BookPosition(chapterIndex: 0, tokenIndex: 0), chunkSize: 1)
        var visited: [BookPosition] = [cursor.position]
        var cardPositions: [BookPosition] = []
        if RsvpTableCardPolicy.marker(at: cursor.position, in: [table]) != nil { cardPositions.append(cursor.position) }
        while cursor.advanceByChunk() != 0 {
            visited.append(cursor.position)
            if RsvpTableCardPolicy.marker(at: cursor.position, in: [table]) != nil { cardPositions.append(cursor.position) }
        }
        #expect(visited.map(\.tokenIndex) == Array(0..<10))
        #expect(cardPositions == [BookPosition(chapterIndex: 0, tokenIndex: 4)])
        // Table cell text is not in the token stream (#58) — card ≠ tokens.
        #expect(!chapter.map(\.text).contains("A"))
    }
}

// MARK: - Accessibility & edge cases (SPEC §12, #36) — pure helpers

@Suite("RTL language detection (§12, #36)")
struct RTLDetectionTests {
    @Test("Arabic/Hebrew-family codes and script subtags are RTL")
    func rtlCodes() {
        for language in ["ar", "ar-EG", "ar_EG", "he", "iw", "fa", "fa-IR", "ur", "ps", "sd", "ug", "dv", "yi", "ckb"] {
            #expect(BookLanguagePolicy.isRTLLanguage(language), "\(language) should be RTL")
        }
        // Script subtag wins even for a normally-LTR language code.
        #expect(BookLanguagePolicy.isRTLLanguage("az-Arab"))
        #expect(BookLanguagePolicy.isRTLLanguage("fa-Arab"))
        // Plain-language names some EPUBs carry instead of codes.
        #expect(BookLanguagePolicy.isRTLLanguage("Arabic"))
        #expect(BookLanguagePolicy.isRTLLanguage("Hebrew"))
        #expect(BookLanguagePolicy.isRTLLanguage("Persian"))
    }

    @Test("LTR languages, explicit Latin script, and missing metadata are not RTL")
    func nonRTL() {
        for language in ["en", "en-US", "fr", "de", "ja", "zh-Hans", "es"] {
            #expect(!BookLanguagePolicy.isRTLLanguage(language), "\(language) should not be RTL")
        }
        #expect(!BookLanguagePolicy.isRTLLanguage("ar-Latn")) // explicit Latin script wins
        #expect(!BookLanguagePolicy.isRTLLanguage(nil))
        #expect(!BookLanguagePolicy.isRTLLanguage(""))
        #expect(!BookLanguagePolicy.isRTLLanguage("   "))
    }
}

@Suite("Reduce Motion trail/title helpers (§12, #36)")
struct ReduceMotionTests {
    @Test("Trail is static under Reduce Motion: full opacity, uniform scale")
    func staticTrail() {
        for index in 0..<6 {
            #expect(ORPGeometry.nextTrailOpacity(index: index, reduceMotion: true) == 1.0)
            #expect(ORPGeometry.trailScale(index: index, reduceMotion: true) == 1.0)
        }
        #expect(ORPGeometry.prevTrailOpacity(index: 0, reduceMotion: true) == 1.0)
        #expect(ORPGeometry.prevTrailOpacity(index: 1, reduceMotion: true) == 1.0)
    }

    @Test("Without Reduce Motion the fading trail is the standard curve")
    func normalTrailUnchanged() {
        for index in 0..<6 {
            #expect(ORPGeometry.nextTrailOpacity(index: index, reduceMotion: false)
                == ORPGeometry.nextTrailOpacity(index: index))
            #expect(ORPGeometry.trailScale(index: index, reduceMotion: false)
                == ORPGeometry.trailScale(index: index))
        }
        #expect(ORPGeometry.prevTrailOpacity(index: 0, reduceMotion: false) == 0.35)
    }

    @Test("Title cards shorten under Reduce Motion, never lengthen")
    func titleCardShortens() {
        #expect(ORPGeometry.effectiveTitleCardDuration(1.2, reduceMotion: true) == 0.6)
        #expect(ORPGeometry.effectiveTitleCardDuration(3.0, reduceMotion: true) == 0.6)
        #expect(ORPGeometry.effectiveTitleCardDuration(0.4, reduceMotion: true) == 0.4)
        #expect(ORPGeometry.effectiveTitleCardDuration(1.2, reduceMotion: false) == 1.2)
        #expect(ORPGeometry.effectiveTitleCardDuration(0.4, reduceMotion: false) == 0.4)
    }
}

@Suite("Very long words: scale-to-fit + 1.4× time (§12, #36 audit)")
struct LongWordTests {
    @Test("A 13+ letter token gets exactly the default 1.4× length multiplier")
    func longWordTime() {
        let compound = token("Donaudampfschifffahrtsgesellschaftskapitän", 0)
        #expect(compound.alphanumericLength >= 13)
        #expect(Pacing.multiplier(for: compound) == 1.4)
        // Duration ratio vs a plain short word, ramp settled (index past ramp).
        let config = PacingConfig(rampInEnabled: false)
        let plain = token("word", 1)
        let longMs = Pacing.wordDurationMs(for: compound, wpm: 450, config: config, sessionIndex: 20)
        let plainMs = Pacing.wordDurationMs(for: plain, wpm: 450, config: config, sessionIndex: 20)
        #expect(abs(longMs / plainMs - 1.4) < 0.0001)
    }

    @Test("A German compound wider than the strip scales to fit, never truncates")
    func longWordFits() {
        let scale = ORPGeometry.fitScale(wordWidth: 800, availableWidth: 366)
        #expect(scale < 1)
        #expect(abs(800 * scale - 366) < 0.0001)
        // Real shaping: the compound really is wider than a phone strip at
        // the default size, and the scaled layer fits the available width.
        let font = UIFont.systemFont(ofSize: 34, weight: .semibold)
        let word = "Donaudampfschifffahrtsgesellschaftskapitän"
        let shaped = WordShaper.shape(
            text: word, font: font, orpCharIndex: ORP.orpIndex(for: word),
            orpColor: .systemRed, textColor: .white, orpBold: false, orpUnderline: false)
        let available: CGFloat = 390 - 24
        let fit = ORPGeometry.fitScale(wordWidth: shaped.totalWidth, availableWidth: available)
        #expect(shaped.totalWidth > available)
        #expect(fit < 1)
        #expect(shaped.totalWidth * fit <= available + 0.5)
    }
}

@Suite("Missing source file vs demo stream (#116)")
struct ReaderMissingSourcePolicyTests {
    @Test("Production books with no source file report a missing-file error, not demo text")
    func productionMissingSourceReportsError() {
        #expect(
            ReaderMissingSourcePolicy.action(sourceFileName: nil, allowsDemoStream: false)
                == .reportMissingFile
        )
        #expect(!ReaderMissingSourcePolicy.missingFileMessage.isEmpty)
    }

    @Test("Preview and test books may still synthesize a demo stream")
    func previewAllowsDemoStream() {
        #expect(
            ReaderMissingSourcePolicy.action(sourceFileName: nil, allowsDemoStream: true)
                == .synthesizeDemo
        )
    }

    @Test("A stored source file name never takes the demo fallback")
    func storedSourceNeverSynthesizesDemo() {
        #expect(
            ReaderMissingSourcePolicy.action(sourceFileName: "book.epub", allowsDemoStream: true)
                == .reportMissingFile
        )
        #expect(
            ReaderMissingSourcePolicy.action(sourceFileName: "book.epub", allowsDemoStream: false)
                == .reportMissingFile
        )
    }

    @Test("Demo streams stay available in DEBUG builds used by previews and tests")
    func debugBuildsAllowDemoStream() {
        #if DEBUG
        #expect(ReaderMissingSourcePolicy.allowsDemoStream)
        #else
        #expect(!ReaderMissingSourcePolicy.allowsDemoStream)
        #endif
    }
}

@Suite("PDF page pane stale render results (#110)")
struct PdfPagePaneLoadPolicyTests {
    @Test("A finished render applies only when it still matches the current request")
    func matchingUncancelledRequestApplies() {
        #expect(
            PdfPagePaneLoadPolicy.shouldApplyResult(
                requestID: 3, currentRequestID: 3, isCancelled: false
            )
        )
    }

    @Test("A render for an older request is ignored after the page or retry changes")
    func staleRequestIsIgnored() {
        #expect(
            !PdfPagePaneLoadPolicy.shouldApplyResult(
                requestID: 2, currentRequestID: 3, isCancelled: false
            )
        )
    }

    @Test("A cancelled render is ignored even if its request id still matches")
    func cancelledRequestIsIgnored() {
        #expect(
            !PdfPagePaneLoadPolicy.shouldApplyResult(
                requestID: 4, currentRequestID: 4, isCancelled: true
            )
        )
    }

    @Test("Missing source and render failure surface distinct retryable messages")
    func failureMessagesArePresentAndDistinct() {
        let missing = PdfPagePaneLoadPolicy.message(for: .missingSource)
        let failed = PdfPagePaneLoadPolicy.message(for: .renderFailed)
        #expect(!missing.isEmpty)
        #expect(!failed.isEmpty)
        #expect(missing != failed)
    }
}

@Suite("PDF page mode OCR error visibility (#111)")
struct PdfPageModeLoadErrorPolicyTests {
    @Test("OCR/load errors in page mode are surfaced to the page pane")
    func pageModeSurfacesLoadError() {
        let message = "OCR couldn't finish. Vision failed."
        #expect(
            PdfPageModeLoadErrorPolicy.paneMessage(
                loadError: message,
                isPdfPageMode: true
            ) == message
        )
    }

    @Test("Page mode does not surface a pane message when there is no load error")
    func pageModeWithoutErrorHasNoPaneMessage() {
        #expect(
            PdfPageModeLoadErrorPolicy.paneMessage(
                loadError: nil,
                isPdfPageMode: true
            ) == nil
        )
    }

    @Test("Empty load errors are not shown in the page pane")
    func emptyLoadErrorIsIgnored() {
        #expect(
            PdfPageModeLoadErrorPolicy.paneMessage(
                loadError: "",
                isPdfPageMode: true
            ) == nil
        )
    }

    @Test("Non-page-mode books keep using the full-screen load error, not the page pane")
    func nonPageModeDoesNotUsePaneMessage() {
        #expect(
            PdfPageModeLoadErrorPolicy.paneMessage(
                loadError: "Couldn't open",
                isPdfPageMode: false
            ) == nil
        )
        #expect(
            PdfPageModeLoadErrorPolicy.showsFullScreenError(
                loadError: "Couldn't open",
                chaptersEmpty: true,
                isPdfPageMode: false
            )
        )
    }

    @Test("Page mode never replaces scanned pages with the full-screen load error")
    func pageModeDoesNotUseFullScreenError() {
        #expect(
            !PdfPageModeLoadErrorPolicy.showsFullScreenError(
                loadError: "OCR couldn't finish.",
                chaptersEmpty: true,
                isPdfPageMode: true
            )
        )
    }

    @Test("Page-pane render errors stay independent of OCR load errors")
    func renderFailureMessagesRemainDistinctFromOCR() {
        let ocr = PdfPageModeLoadErrorPolicy.paneMessage(
            loadError: "OCR couldn't finish. boom",
            isPdfPageMode: true
        )
        let render = PdfPagePaneLoadPolicy.message(for: .renderFailed)
        #expect(ocr != nil)
        #expect(ocr != render)
    }
}

@Suite("Reader pacing cache refresh (#113)")
struct ReaderPacingCacheRefreshTests {
    private func freshDefaults() throws -> (defaults: UserDefaults, suite: String) {
        let suite = "qr-reader-pacing-cache-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @Test("A cached snapshot stays stale after a global Advanced Pacing save until refresh")
    func staleUntilRefreshAfterGlobalSave() throws {
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var cache = ReaderPacingCache()
        cache.refresh(perBookJSON: nil, defaults: defaults)
        let before = cache.config
        #expect(before.sentenceEndMultiplier == PacingConfig.defaultSentenceEndMultiplier)

        var edited = before
        edited.sentenceEndMultiplier = 3.5
        edited.commaMultiplier = 2.25
        PacingSettings.saveGlobal(edited, defaults: defaults)

        #expect(cache.config == before)
        cache.refresh(perBookJSON: nil, defaults: defaults)
        #expect(cache.config.sentenceEndMultiplier == 3.5)
        #expect(cache.config.commaMultiplier == 2.25)
        #expect(cache.config == PacingSettings.globalConfig(defaults: defaults))
    }

    @Test("Refresh picks up a per-book pacing override saved while the reader is open")
    func refreshPicksUpPerBookOverride() throws {
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var cache = ReaderPacingCache()
        cache.refresh(perBookJSON: nil, defaults: defaults)
        let global = cache.config

        var perBook = global
        perBook.smartPacing = false
        perBook.numberMultiplier = 2.4
        perBook.paragraphBlankBeatMs = 400
        let json = try #require(PacingSettings.encode(perBook))

        #expect(cache.config == global)
        cache.refresh(perBookJSON: json, defaults: defaults)
        #expect(cache.config == perBook)
        #expect(cache.config != global)
        #expect(!cache.config.smartPacing)
        #expect(cache.config.numberMultiplier == 2.4)
    }

    @Test("Refresh falls back to the global config after the per-book override is cleared")
    func refreshFallsBackWhenOverrideCleared() throws {
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var global = PacingConfig()
        global.sentenceEndMultiplier = 2.75
        PacingSettings.saveGlobal(global, defaults: defaults)

        var perBook = global
        perBook.urlEmailMultiplier = 3.1
        let json = try #require(PacingSettings.encode(perBook))

        var cache = ReaderPacingCache()
        cache.refresh(perBookJSON: json, defaults: defaults)
        #expect(cache.config == perBook)

        cache.refresh(perBookJSON: nil, defaults: defaults)
        #expect(cache.config == PacingSettings.sanitized(global))
        #expect(cache.config.urlEmailMultiplier == PacingConfig.defaultUrlEmailMultiplier)
    }

    @Test("Resolved config prefers per-book JSON over later global Advanced Pacing edits")
    func perBookOverrideWinsOverGlobalEdits() throws {
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var perBook = PacingConfig()
        perBook.commaMultiplier = 2.8
        let json = try #require(PacingSettings.encode(perBook))

        var cache = ReaderPacingCache()
        cache.refresh(perBookJSON: json, defaults: defaults)
        #expect(cache.config.commaMultiplier == 2.8)

        var editedGlobal = PacingConfig()
        editedGlobal.commaMultiplier = 0.5
        editedGlobal.sentenceEndMultiplier = 4.0
        PacingSettings.saveGlobal(editedGlobal, defaults: defaults)

        #expect(cache.config.commaMultiplier == 2.8)
        cache.refresh(perBookJSON: json, defaults: defaults)
        #expect(cache.config.commaMultiplier == 2.8)
        #expect(cache.config.sentenceEndMultiplier == PacingConfig.defaultSentenceEndMultiplier)
    }
}
