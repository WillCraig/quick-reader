import XCTest
@testable import RsvpEngine

final class PacingTests: XCTestCase {
    private func token(
        _ text: String,
        punctuation: PunctuationClass = .none,
        paragraphStart: Bool = false
    ) -> Token {
        Token(text: text, isParagraphStart: paragraphStart, punctuationClass: punctuation)
    }

    private let noRamp = PacingConfig(rampInEnabled: false)

    func testDefaultConfigMatchesSpecTableExactly() {
        let config = PacingConfig()
        XCTAssertEqual(config.length9To12Multiplier, 1.2)
        XCTAssertEqual(config.length13PlusMultiplier, 1.4)
        XCTAssertEqual(config.commaMultiplier, 1.5)
        XCTAssertEqual(config.semicolonColonMultiplier, 1.5)
        XCTAssertEqual(config.sentenceEndMultiplier, 2.0)
        XCTAssertEqual(config.paragraphEndMultiplier, 2.5)
        XCTAssertEqual(config.numberMultiplier, 1.5)
        XCTAssertEqual(config.allCapsMultiplier, 1.3)
        XCTAssertEqual(config.paragraphFirstMultiplier, 1.2)
        XCTAssertTrue(config.smartPacing)
        XCTAssertTrue(config.rampInEnabled)
        XCTAssertEqual(config.paragraphBlankBeatMs, 250)
    }

    func testSnappedWpmClampingAndSteps() {
        XCTAssertEqual(Pacing.snappedWpm(0), 100)
        XCTAssertEqual(Pacing.snappedWpm(99), 100)
        XCTAssertEqual(Pacing.snappedWpm(100), 100)
        XCTAssertEqual(Pacing.snappedWpm(450), 450)
        XCTAssertEqual(Pacing.snappedWpm(455), 460) // tie rounds up to next 10
        XCTAssertEqual(Pacing.snappedWpm(600), 600)
        XCTAssertEqual(Pacing.snappedWpm(601), 600) // nearest 25 below 600
        XCTAssertEqual(Pacing.snappedWpm(613), 625) // nearest 25 above 600
        XCTAssertEqual(Pacing.snappedWpm(612), 600)
        XCTAssertEqual(Pacing.snappedWpm(999), 1000)
        XCTAssertEqual(Pacing.snappedWpm(5000), 1000)
    }

    func testBaseDurationUsesSnappedWpm() {
        XCTAssertEqual(Pacing.baseDurationMs(wpm: 300), 200, accuracy: 1e-9)
        XCTAssertEqual(Pacing.baseDurationMs(wpm: 455), 60_000.0 / 460.0, accuracy: 1e-9)
        XCTAssertEqual(Pacing.baseDurationMs(wpm: 50), 600, accuracy: 1e-9) // clamped to 100
    }

    func testNormalWordMultiplierAndDuration() {
        let config = noRamp
        let word = token("plain")
        XCTAssertEqual(Pacing.multiplier(for: word, config: config), 1.0, accuracy: 1e-12)
        XCTAssertEqual(Pacing.durationMs(for: word, wpm: 300, config: config), 200, accuracy: 1e-9)
    }

    func testLength9To12Multiplier() {
        XCTAssertEqual(Pacing.multiplier(for: token("abcdefghi"), config: noRamp), 1.2, accuracy: 1e-12)
        XCTAssertEqual(Pacing.multiplier(for: token("abcdefghijkl"), config: noRamp), 1.2, accuracy: 1e-12)
        XCTAssertEqual(Pacing.multiplier(for: token("abcdefgh"), config: noRamp), 1.0, accuracy: 1e-12)
    }

    func testLength13PlusMultiplier() {
        XCTAssertEqual(Pacing.multiplier(for: token("abcdefghijklm"), config: noRamp), 1.4, accuracy: 1e-12)
        XCTAssertEqual(Pacing.multiplier(for: token("abcdefghijklmnopqrst"), config: noRamp), 1.4, accuracy: 1e-12)
    }

    func testLengthIgnoresPunctuation() {
        // 8 letters + comma: length factor stays 1.0, comma factor applies.
        let word = token("abcdefgh,", punctuation: .comma)
        XCTAssertEqual(word.alphanumericLength, 8)
        XCTAssertEqual(Pacing.multiplier(for: word, config: noRamp), 1.5, accuracy: 1e-12)
    }

    func testPunctuationMultipliers() {
        XCTAssertEqual(Pacing.multiplier(for: token("word,", punctuation: .comma), config: noRamp), 1.5, accuracy: 1e-12)
        XCTAssertEqual(Pacing.multiplier(for: token("word;", punctuation: .semicolonColon), config: noRamp), 1.5, accuracy: 1e-12)
        XCTAssertEqual(Pacing.multiplier(for: token("word:", punctuation: .semicolonColon), config: noRamp), 1.5, accuracy: 1e-12)
        XCTAssertEqual(Pacing.multiplier(for: token("word.", punctuation: .sentenceEnd), config: noRamp), 2.0, accuracy: 1e-12)
        XCTAssertEqual(Pacing.multiplier(for: token("word.", punctuation: .paragraphEnd), config: noRamp), 2.5, accuracy: 1e-12)
        XCTAssertEqual(Pacing.multiplier(for: token("word—", punctuation: .other), config: noRamp), 1.0, accuracy: 1e-12)
    }

    func testNumberMultiplier() {
        XCTAssertEqual(Pacing.multiplier(for: token("1,000.50"), config: noRamp), 1.5, accuracy: 1e-12)
        XCTAssertEqual(Pacing.multiplier(for: token("words"), config: noRamp), 1.0, accuracy: 1e-12)
    }

    func testAllCapsMultiplierRequiresThreeCaps() {
        XCTAssertEqual(Pacing.multiplier(for: token("NASA"), config: noRamp), 1.3, accuracy: 1e-12)
        XCTAssertEqual(Pacing.multiplier(for: token("US"), config: noRamp), 1.0, accuracy: 1e-12)
        XCTAssertEqual(Pacing.multiplier(for: token("Nasa"), config: noRamp), 1.0, accuracy: 1e-12)
    }

    func testParagraphFirstMultiplier() {
        XCTAssertEqual(Pacing.multiplier(for: token("word", paragraphStart: true), config: noRamp), 1.2, accuracy: 1e-12)
        XCTAssertEqual(Pacing.multiplier(for: token("word"), config: noRamp), 1.0, accuracy: 1e-12)
    }

    func testMultipliersStackByMultiplication() {
        // 13 caps letters (1.4 length × 1.3 all-caps) + sentence end (2.0)
        // + paragraph first (1.2) = 4.368
        let word = token("ABCDEFGHIJKLM", punctuation: .sentenceEnd, paragraphStart: true)
        XCTAssertEqual(Pacing.multiplier(for: word, config: noRamp), 1.4 * 1.3 * 2.0 * 1.2, accuracy: 1e-12)
    }

    func testNumberAndSentenceEndStack() {
        let word = token("2024.", punctuation: .sentenceEnd)
        XCTAssertEqual(Pacing.multiplier(for: word, config: noRamp), 1.5 * 2.0, accuracy: 1e-12)
    }

    func testURLMultiplierStacksWithLength() {
        // "example.com": 11 alphanumeric chars (1.2 length) × 1.5 URL.
        let word = token("example.com", punctuation: .other)
        XCTAssertTrue(word.isURLOrEmail)
        XCTAssertEqual(Pacing.multiplier(for: word, config: noRamp), 1.2 * 1.5, accuracy: 1e-12)
    }

    func testRunOnSentenceBoundaryGetsNoURLMultiplier() {
        // "end.Start" (missing space) is not a domain: no URL factor, and
        // its 7 alphanumeric chars earn no length factor either.
        let word = token("end.Start")
        XCTAssertFalse(word.isURLOrEmail)
        XCTAssertEqual(Pacing.multiplier(for: word, config: noRamp), 1.0, accuracy: 1e-12)
    }

    func testSmartPacingOffIsMetronome() {
        let config = PacingConfig(smartPacing: false, rampInEnabled: false)
        let word = token("ABCDEFGHIJKLM.", punctuation: .paragraphEnd, paragraphStart: true)
        XCTAssertEqual(Pacing.multiplier(for: word, config: config), 1.0, accuracy: 1e-12)
        XCTAssertEqual(Pacing.durationMs(for: word, wpm: 300, config: config), 200, accuracy: 1e-9)
        XCTAssertEqual(Pacing.blankBeatMs(for: word, config: config), 0, accuracy: 1e-12)
    }

    func testEveryMultiplierIsIndividuallyAdjustable() {
        var config = PacingConfig(rampInEnabled: false)
        config.length13PlusMultiplier = 2.0
        config.sentenceEndMultiplier = 3.0
        config.numberMultiplier = 4.0
        config.allCapsMultiplier = 5.0
        config.paragraphFirstMultiplier = 6.0
        let word = token("1234567890123", punctuation: .sentenceEnd, paragraphStart: true)
        // 13 digits: length 2.0 × sentence 3.0 × number 4.0 × paraFirst 6.0
        // (digits are not all-caps letters, so allCaps does not apply).
        XCTAssertEqual(Pacing.multiplier(for: word, config: config), 2.0 * 3.0 * 4.0 * 6.0, accuracy: 1e-12)

        var capsConfig = PacingConfig(rampInEnabled: false)
        capsConfig.commaMultiplier = 7.0
        XCTAssertEqual(
            Pacing.multiplier(for: token("word,", punctuation: .comma), config: capsConfig),
            7.0, accuracy: 1e-12
        )
    }

    func testRampSpeedFactorEndpointsAndLinearity() {
        XCTAssertEqual(Pacing.rampSpeedFactor(sessionIndex: 0, rampLength: 10), 0.6, accuracy: 1e-12)
        XCTAssertEqual(Pacing.rampSpeedFactor(sessionIndex: 9, rampLength: 10), 1.0, accuracy: 1e-12)
        XCTAssertEqual(Pacing.rampSpeedFactor(sessionIndex: 10, rampLength: 10), 1.0, accuracy: 1e-12)
        XCTAssertEqual(Pacing.rampSpeedFactor(sessionIndex: 500, rampLength: 10), 1.0, accuracy: 1e-12)
        // Midpoint of the 10-word ramp: i=0..9 => progress i/9.
        XCTAssertEqual(Pacing.rampSpeedFactor(sessionIndex: 3, rampLength: 10), 0.6 + 0.4 * (3.0 / 9.0), accuracy: 1e-12)
    }

    func testRampDurationAtSessionStart() {
        let config = PacingConfig() // ramp on, smart on
        let word = token("plain")
        // First word at 60% speed => duration = base / 0.6.
        XCTAssertEqual(
            Pacing.durationMs(for: word, wpm: 300, config: config, sessionIndex: 0),
            200.0 / 0.6, accuracy: 1e-9
        )
        // 10th word (index 9) is back at full speed.
        XCTAssertEqual(
            Pacing.durationMs(for: word, wpm: 300, config: config, sessionIndex: 9),
            200, accuracy: 1e-9
        )
    }

    func testRampDisabledIsFullSpeedImmediately() {
        let config = PacingConfig(rampInEnabled: false)
        XCTAssertEqual(Pacing.rampSpeedFactor(sessionIndex: 0, rampLength: 10, enabled: false), 1.0, accuracy: 1e-12)
        XCTAssertEqual(
            Pacing.durationMs(for: token("plain"), wpm: 300, config: config, sessionIndex: 0),
            200, accuracy: 1e-9
        )
    }

    func testResumeRampIsFiveWords() {
        XCTAssertEqual(Pacing.rampSpeedFactor(sessionIndex: 0, rampLength: 5), 0.6, accuracy: 1e-12)
        XCTAssertEqual(Pacing.rampSpeedFactor(sessionIndex: 2, rampLength: 5), 0.8, accuracy: 1e-12)
        XCTAssertEqual(Pacing.rampSpeedFactor(sessionIndex: 4, rampLength: 5), 1.0, accuracy: 1e-12)
        XCTAssertEqual(Pacing.resumeRampWordCount, 5)
        XCTAssertEqual(Pacing.rampInWordCount, 10)
    }

    func testSessionPacerCountsAndResumeResets() {
        var pacer = SessionPacer(wpm: 300, config: PacingConfig(rampInEnabled: false))
        _ = pacer.duration(for: token("a"))
        _ = pacer.duration(for: token("b"))
        _ = pacer.duration(for: token("c"))
        XCTAssertEqual(pacer.sessionIndex, 3)
        XCTAssertEqual(pacer.rampLength, 10)
        pacer.resume()
        XCTAssertEqual(pacer.sessionIndex, 0)
        XCTAssertEqual(pacer.rampLength, 5)
        _ = pacer.duration(for: token("a"))
        XCTAssertEqual(pacer.sessionIndex, 1)
        pacer.restart()
        XCTAssertEqual(pacer.sessionIndex, 0)
        XCTAssertEqual(pacer.rampLength, 10)
    }

    func testParagraphBlankBeatIsExtraDuration() {
        let config = noRamp
        let end = token("word.", punctuation: .paragraphEnd)
        XCTAssertEqual(Pacing.blankBeatMs(for: end, config: config), 250, accuracy: 1e-12)
        XCTAssertEqual(Pacing.wordDurationMs(for: end, wpm: 300, config: config), 200 * 2.5, accuracy: 1e-9)
        XCTAssertEqual(Pacing.durationMs(for: end, wpm: 300, config: config), 200 * 2.5 + 250, accuracy: 1e-9)
        // Non-paragraph tokens have no blank beat.
        XCTAssertEqual(Pacing.blankBeatMs(for: token("word.", punctuation: .sentenceEnd), config: config), 0, accuracy: 1e-12)
    }

    func testBlankBeatIsAdjustableAndClampedNonNegative() {
        var config = noRamp
        config.paragraphBlankBeatMs = 400
        let end = token("word.", punctuation: .paragraphEnd)
        XCTAssertEqual(Pacing.blankBeatMs(for: end, config: config), 400, accuracy: 1e-12)
        config.paragraphBlankBeatMs = -50
        XCTAssertEqual(Pacing.blankBeatMs(for: end, config: config), 0, accuracy: 1e-12)
    }

    func testNegativeMultiplierIsClampedToZero() {
        var config = noRamp
        config.sentenceEndMultiplier = -2
        XCTAssertEqual(
            Pacing.multiplier(for: token("word.", punctuation: .sentenceEnd), config: config),
            0, accuracy: 1e-12
        )
    }

    func testDurationClampsWpmToRange() {
        let config = noRamp
        XCTAssertEqual(Pacing.durationMs(for: token("plain"), wpm: 10, config: config), 600, accuracy: 1e-9)
        XCTAssertEqual(Pacing.durationMs(for: token("plain"), wpm: 99_999, config: config), 60, accuracy: 1e-9)
    }

    // MARK: - RUN 2 #23: changed config alters SessionPacer durations as the table predicts

    func testSessionPacerHonorsChangedSentenceAndCommaMultipliers() {
        // Base at 300 wpm = 200 ms/word, ramp off. Spec defaults: sentence
        // end 2.0× = 400 ms, comma 1.5× = 300 ms.
        var pacer = SessionPacer(wpm: 300, config: noRamp)
        XCTAssertEqual(pacer.duration(for: token("word.", punctuation: .sentenceEnd)), 400, accuracy: 1e-9)
        XCTAssertEqual(pacer.duration(for: token("word,", punctuation: .comma)), 300, accuracy: 1e-9)

        // The exact edits the Advanced Pacing sheet makes (§4.3/§11):
        // sentence end 3.0×, comma 1.0× — durations follow the new table.
        pacer.config.sentenceEndMultiplier = 3.0
        pacer.config.commaMultiplier = 1.0
        XCTAssertEqual(pacer.duration(for: token("word.", punctuation: .sentenceEnd)), 600, accuracy: 1e-9)
        XCTAssertEqual(pacer.duration(for: token("word,", punctuation: .comma)), 200, accuracy: 1e-9)
    }

    func testSessionPacerHonorsChangedParagraphBlankBeatAndLengthTier() {
        var config = noRamp
        config.paragraphEndMultiplier = 1.0
        config.paragraphBlankBeatMs = 500
        config.length13PlusMultiplier = 2.0
        var pacer = SessionPacer(wpm: 300, config: config)
        // Paragraph end: 200 ms × 1.0 + 500 ms blank beat (§4.3 row + beat).
        XCTAssertEqual(pacer.duration(for: token("word.", punctuation: .paragraphEnd)), 700, accuracy: 1e-9)
        // 13-char word under the raised length tier: 200 × 2.0.
        XCTAssertEqual(pacer.duration(for: token("abcdefghijklm")), 400, accuracy: 1e-9)
    }

    func testSessionPacerSmartOffIgnoresChangedMultipliers() {
        var config = PacingConfig(smartPacing: false, rampInEnabled: false)
        config.sentenceEndMultiplier = 9.0
        config.paragraphBlankBeatMs = 900
        var pacer = SessionPacer(wpm: 300, config: config)
        XCTAssertEqual(pacer.duration(for: token("word.", punctuation: .paragraphEnd)), 200, accuracy: 1e-9)
    }

    func testPacingConfigCodableRoundTripPreservesEveryField() throws {
        // Per-book overrides + the GlobalSettings mirror persist the config
        // as JSON (PacingSettings.encode/decode, #23/#29) — losslessness is
        // the contract those stores rely on.
        var custom = PacingConfig(smartPacing: false, rampInEnabled: false)
        custom.length9To12Multiplier = 1.1
        custom.length13PlusMultiplier = 1.9
        custom.commaMultiplier = 0.7
        custom.semicolonColonMultiplier = 1.8
        custom.sentenceEndMultiplier = 3.25
        custom.paragraphEndMultiplier = 2.75
        custom.numberMultiplier = 2.2
        custom.allCapsMultiplier = 0.9
        custom.paragraphFirstMultiplier = 1.05
        custom.urlEmailMultiplier = 2.5
        custom.paragraphBlankBeatMs = 375
        let data = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(PacingConfig.self, from: data)
        XCTAssertEqual(decoded, custom)
    }
}
