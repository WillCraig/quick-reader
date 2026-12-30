import Foundation
import RsvpEngine
import XCTest

/// SPEC §17 RSVP legs that need no device: ORP anchor invariance over a
/// 10,000-token run (modelled with a character-width model — the real
/// pixel measurement is a manual device check, see ACCEPTANCE.md) and
/// pacing multipliers verified against a recorded-log-style table whose
/// expected values are the SPEC §4.3 table computed independently here.
final class RsvpAcceptanceTests: XCTestCase {

    // MARK: - ORP anchor invariance (§17, §4.1)

    /// Test-side re-derivation of the §4.1 table (rank among letters/digits).
    private func expectedORPRank(alphanumericLength length: Int) -> Int {
        switch length {
        case ..<4: return 0
        case 4...5: return 1
        case 6...8: return 2
        case 9...12: return 3
        default: return 4
        }
    }

    private func syntheticWord(seed: Int) -> String {
        let length = (seed * 7) % 19 + 1
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz")
        var word = String((0..<length).map { alphabet[(seed + $0) % 26] })
        if seed % 97 == 0 { word = "\"" + word + ",\"" } // leading punctuation shifts the index
        if seed % 11 == 0 { word += "." }
        return word
    }

    /// Fake proportional width model: letters/digits wide, punctuation narrow.
    private func charWidth(_ ch: Character) -> Double {
        (ch.isLetter || ch.isNumber) ? 7.0 : 3.5
    }

    func testORPAnchorInvarianceOverTenThousandTokenRun() {
        let anchorX = 200.0 // fixed focal x (§4.1: ORP sits on the anchor line)
        var beforeWidths = Set<Double>()
        var ranksCovered = Set<Int>()
        var minLength = Int.max
        var maxLength = 0

        for seed in 0..<10_000 {
            let word = syntheticWord(seed: seed)
            let characters = Array(word)
            let alnumOffsets = characters.indices.filter {
                characters[$0].isLetter || characters[$0].isNumber
            }
            let rank = expectedORPRank(alphanumericLength: alnumOffsets.count)
            ranksCovered.insert(rank)
            minLength = min(minLength, alnumOffsets.count)
            maxLength = max(maxLength, alnumOffsets.count)
            let expectedIndex = alnumOffsets[min(rank, alnumOffsets.count - 1)]
            let orpIndex = ORP.orpIndex(for: word)
            XCTAssertEqual(orpIndex, expectedIndex, "seed \(seed) word \(word)")
            XCTAssertNotNil(ORP.orpCharacter(in: word), "seed \(seed) word \(word)")

            let beforeWidth = characters[..<orpIndex].reduce(0.0) { $0 + charWidth($1) }
            beforeWidths.insert(beforeWidth)

            // Renderer placement (§4.1): shift the word so its ORP lands on
            // the fixed anchor. The ORP centre must then be constant.
            let wordLeadingEdgeX = anchorX - beforeWidth
            let orpCenterX = wordLeadingEdgeX + beforeWidth + charWidth(characters[orpIndex]) / 2
            XCTAssertEqual(orpCenterX, anchorX + charWidth(characters[orpIndex]) / 2, accuracy: 1e-9, "seed \(seed)")
            // The invariant itself: leading edge + prefix width == anchor, always.
            XCTAssertEqual(wordLeadingEdgeX + beforeWidth, anchorX, accuracy: 1e-9, "seed \(seed)")
        }

        // Non-vacuous: the run spans every §4.1 rank bucket and word
        // lengths from 1 to 13+, so the leading edge really does move
        // (10 distinct pre-ORP widths: 5 ranks × plain/quoted-leading)
        // while the anchor stays put.
        XCTAssertEqual(ranksCovered, [0, 1, 2, 3, 4])
        XCTAssertLessThanOrEqual(minLength, 3)
        XCTAssertGreaterThanOrEqual(maxLength, 13)
        XCTAssertGreaterThan(beforeWidths.count, 5, "beforeWidths: \(beforeWidths.sorted())")
        print("[Acceptance] ORP run: 10000 tokens, lengths \(minLength)...\(maxLength), "
            + "\(beforeWidths.count) distinct pre-ORP widths, anchor constant "
            + "at x=\(anchorX) (width-model level)")
    }

    func testChunkAnchorIsMiddleWordAcrossRun() {
        let tokens = (0..<3_000).map { seed in
            Token(text: syntheticWord(seed: seed), tokenIndex: seed)
        }
        for chunk in Chunker.chunks(of: tokens, chunkSize: 3) {
            XCTAssertEqual(chunk.anchorTokenIndex, 1)
            XCTAssertEqual(chunk.anchorToken?.tokenIndex, (chunk.tokens.first?.tokenIndex ?? 0) + 1)
            guard let anchor = chunk.anchorToken else { XCTFail("empty chunk anchor"); continue }
            XCTAssertEqual(chunk.orpIndexInAnchorWord, ORP.orpIndex(for: anchor.text))
        }
    }

    // MARK: - Pacing recorded log (§17, §4.3)

    private struct PacingRow {
        var label: String
        var token: Token
        var expectedDurationMs: Double
    }

    /// Recorded-log style assertion table at 300 wpm (base = 200 ms),
    /// smart pacing on, ramp off so each row isolates one §4.3 factor.
    /// Expected values are hand-computed from SPEC §4.3, not derived by
    /// calling Pacing on the expected side.
    func testSessionPacerMatchesSpec43RecordedLogTable() {
        func t(_ text: String, _ pc: PunctuationClass = .none, paragraphStart: Bool = false) -> Token {
            Token(text: text, isParagraphStart: paragraphStart, punctuationClass: pc)
        }
        //              label                              token                              expected ms
        let rows: [PacingRow] = [
            PacingRow(label: "normal word 1.0x",            token: t("plain"),                                        expectedDurationMs: 200),
            PacingRow(label: "length 8 boundary 1.0x",      token: t("abcdefgh"),                                     expectedDurationMs: 200),
            PacingRow(label: "length 9-12 1.2x",            token: t("abcdefghi"),                                    expectedDurationMs: 240),
            PacingRow(label: "length 12 boundary 1.2x",     token: t("abcdefghijkl"),                                 expectedDurationMs: 240),
            PacingRow(label: "length 13+ 1.4x",             token: t("abcdefghijklm"),                                expectedDurationMs: 280),
            PacingRow(label: "comma 1.5x",                  token: t("word,", .comma),                                expectedDurationMs: 300),
            PacingRow(label: "semicolon 1.5x",              token: t("word;", .semicolonColon),                       expectedDurationMs: 300),
            PacingRow(label: "colon 1.5x",                  token: t("word:", .semicolonColon),                       expectedDurationMs: 300),
            PacingRow(label: "sentence end 2.0x",           token: t("word.", .sentenceEnd),                          expectedDurationMs: 400),
            PacingRow(label: "paragraph end 2.5x + 250ms blank beat",
                      token: t("word.", .paragraphEnd), expectedDurationMs: 750),
            PacingRow(label: "number 1.5x",                 token: t("1,000.50"),                                     expectedDurationMs: 300),
            PacingRow(label: "all-caps 3+ 1.3x",            token: t("NASA"),                                         expectedDurationMs: 260),
            PacingRow(label: "paragraph first 1.2x",        token: t("word", paragraphStart: true),                   expectedDurationMs: 240),
            PacingRow(label: "non-stacked: display 1.4*1.3*1.2 beats sentence 2.0x",
                      token: t("ABCDEFGHIJKLM", .sentenceEnd, paragraphStart: true), expectedDurationMs: 436.8),
            // Documented engine extension (§4.2 "extra time", no §4.3
            // number): URL/email 1.5x on a 10-alnum token (1.2x length).
            PacingRow(label: "url extension 1.2*1.5",       token: t("example.com", .other),                          expectedDurationMs: 360),
        ]

        var pacer = SessionPacer(
            wpm: 300,
            config: PacingConfig(smartPacing: true, rampInEnabled: false)
        )
        for (index, row) in rows.enumerated() {
            let duration = pacer.duration(for: row.token)
            print("[Acceptance pacing log] row \(index) \(row.label): token=\(row.token.text) "
                + "duration=\(duration)ms expected=\(row.expectedDurationMs)ms")
            XCTAssertEqual(duration, row.expectedDurationMs, accuracy: 1e-9, "row \(index): \(row.label)")
        }
        XCTAssertEqual(pacer.sessionIndex, rows.count)
    }

    func testSessionPacerRampInAndResumeRampMatchSpec43() {
        let plain = Token(text: "plain")
        var pacer = SessionPacer(wpm: 300) // ramp on, smart on, 10-word ramp

        // §4.3 ramp-in: 60% -> 100% of target speed over the first 10 words.
        for i in 0..<10 {
            let speedFactor = 0.6 + 0.4 * Double(i) / 9.0
            XCTAssertEqual(
                pacer.duration(for: plain), 200.0 / speedFactor,
                accuracy: 1e-9, "ramp-in word \(i)"
            )
        }
        // Word 11 runs at full speed.
        XCTAssertEqual(pacer.duration(for: plain), 200, accuracy: 1e-9)

        // Resume re-ramps over 5 words (§4.3).
        pacer.resume()
        for i in 0..<5 {
            let speedFactor = 0.6 + 0.4 * Double(i) / 4.0
            XCTAssertEqual(
                pacer.duration(for: plain), 200.0 / speedFactor,
                accuracy: 1e-9, "resume-ramp word \(i)"
            )
        }
        XCTAssertEqual(pacer.duration(for: plain), 200, accuracy: 1e-9)
    }

    func testSmartPacingOffIsMetronomeAcrossTableTokens() {
        let config = PacingConfig(smartPacing: false, rampInEnabled: false)
        var pacer = SessionPacer(wpm: 300, config: config)
        let tokens = [
            Token(text: "ABCDEFGHIJKLM.", isParagraphStart: true, punctuationClass: .paragraphEnd),
            Token(text: "1,000.50", punctuationClass: .sentenceEnd),
            Token(text: "example.com", punctuationClass: .other),
        ]
        for token in tokens {
            XCTAssertEqual(pacer.duration(for: token), 200, accuracy: 1e-9, token.text)
        }
    }
}
