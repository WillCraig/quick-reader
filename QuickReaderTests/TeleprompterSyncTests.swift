import CoreGraphics
import Foundation
import RsvpEngine
import Testing
@testable import QuickReader

// Issue #25 / SPEC §6 + §4.2/§4.3: teleprompter shares the exact
// BookPosition token model with RSVP/Full Page, and its speed comes from
// the shared SessionPacer (minus the paragraph blank beat). Pure logic
// only — UIKit layout/gestures are not driven here.

private func token(_ text: String, _ index: Int, chapter: Int = 0, _ cls: PunctuationClass = .none, paragraphStart: Bool = false) -> Token {
    Token(text: text, chapterIndex: chapter, tokenIndex: index, characterOffset: index * 7,
          isParagraphStart: paragraphStart, punctuationClass: cls)
}

private func makeTokens(count: Int, chapter: Int = 0) -> [Token] {
    (0..<count).map { i in
        token("word\(i)", i, chapter: chapter, i % 10 == 9 ? .sentenceEnd : .none,
              paragraphStart: i % 10 == 0)
    }
}

/// Synthetic laid-out flow Ys: 4 tokens per line, line height 36, intra-line
/// progress in quarters of the line height — mirroring
/// TeleprompterSync.flowY from real line fragments.
private func syntheticFlowY(count: Int, topPadding: CGFloat = 105) -> [CGFloat] {
    (0..<count).map { i in
        TeleprompterSync.flowY(
            lineY: CGFloat(i / 4) * 36,
            glyphX: CGFloat(i % 4) * 50,
            lineHeight: 36,
            containerWidth: 200,
            topPadding: topPadding
        )
    }
}

@Suite("Teleprompter exact token sync (§6/§4.2)")
struct TeleprompterSyncTests {
    private let viewportHeight: CGFloat = 300
    private func makeContentHeight() throws -> CGFloat {
        // Generous content so no token's anchored offset clamps short.
        let last = try #require(syntheticFlowY(count: 80).last)
        return last + TeleprompterSync.bottomPadding(viewportHeight: viewportHeight, lineHeight: 36)
    }

    @Test("Every token round-trips: anchored offset -> token at anchor")
    func everyTokenRoundTrips() throws {
        let contentHeight = try makeContentHeight()
        let flowY = syntheticFlowY(count: 80)
        for index in flowY.indices {
            let offset = TeleprompterSync.anchoredOffsetY(
                forToken: index, tokenFlowY: flowY,
                viewportHeight: viewportHeight, contentHeight: contentHeight
            )
            let anchorContentY = offset + TeleprompterSync.anchorY(viewportHeight: viewportHeight)
            #expect(TeleprompterSync.tokenIndex(atAnchorContentY: anchorContentY, tokenFlowY: flowY) == index,
                    "token \(index) did not round-trip (offset \(offset))")
        }
    }

    @Test("Anchored offsets are strictly increasing, including within a line")
    func offsetsStrictlyIncreasing() throws {
        let contentHeight = try makeContentHeight()
        let flowY = syntheticFlowY(count: 80)
        var previous: CGFloat = -1
        for index in flowY.indices {
            let offset = TeleprompterSync.anchoredOffsetY(
                forToken: index, tokenFlowY: flowY,
                viewportHeight: viewportHeight, contentHeight: contentHeight
            )
            #expect(offset > previous, "token \(index) offset \(offset) not after \(previous)")
            previous = offset
        }
    }

    @Test("Teleprompter <-> RSVP core: BookPosition round-trip at a known token")
    func teleprompterRSVPPositionRoundTrip() throws {
        let contentHeight = try makeContentHeight()
        let chapter0 = makeTokens(count: 12, chapter: 0)
        let chapter2 = makeTokens(count: 40, chapter: 2)
        let chapters = [chapter0, makeTokens(count: 0, chapter: 1), chapter2]
        // RSVP core position (what ReaderView holds / RsvpCursor navigates).
        let rsvpPosition = BookPosition(chapterIndex: 2, tokenIndex: 17)

        // Entering teleprompter: anchor token 17 of its chapter.
        let flowY = syntheticFlowY(count: chapter2.count)
        let offset = TeleprompterSync.anchoredOffsetY(
            forToken: rsvpPosition.tokenIndex, tokenFlowY: flowY,
            viewportHeight: viewportHeight, contentHeight: contentHeight
        )
        // Leaving teleprompter: token at the anchor becomes the position.
        let backToken = try #require(TeleprompterSync.tokenIndex(
            atAnchorContentY: offset + TeleprompterSync.anchorY(viewportHeight: viewportHeight),
            tokenFlowY: flowY
        ))
        let teleprompterPosition = BookPosition(chapterIndex: 2, tokenIndex: backToken)
        #expect(teleprompterPosition == rsvpPosition)

        // And the same BookPosition resolves to the same token text in the
        // RSVP cursor core both directions.
        var cursor = RsvpCursor(chapters: chapters, position: teleprompterPosition)
        #expect(cursor.currentToken?.text == chapter2[17].text)
        cursor.go(to: rsvpPosition)
        #expect(cursor.position == teleprompterPosition)
    }

    @Test("Manual scrub: anchor between tokens derives the token above it")
    func scrubDerivation() {
        let flowY = syntheticFlowY(count: 20)
        // Halfway between token 5 and 6 flow Y -> token 5.
        let between = (flowY[5] + flowY[6]) / 2
        #expect(TeleprompterSync.tokenIndex(atAnchorContentY: between, tokenFlowY: flowY) == 5)
        // Exactly on a token -> that token. Before first -> 0. Past last -> last.
        #expect(TeleprompterSync.tokenIndex(atAnchorContentY: flowY[7], tokenFlowY: flowY) == 7)
        #expect(TeleprompterSync.tokenIndex(atAnchorContentY: -50, tokenFlowY: flowY) == 0)
        #expect(TeleprompterSync.tokenIndex(atAnchorContentY: 100_000, tokenFlowY: flowY) == 19)
        #expect(TeleprompterSync.tokenIndex(atAnchorContentY: 0, tokenFlowY: []) == nil)
    }

    @Test("Fractional playhead interpolates between token anchors")
    func playheadInterpolation() throws {
        let contentHeight = try makeContentHeight()
        let flowY = syntheticFlowY(count: 20)
        let anchor = TeleprompterSync.anchorY(viewportHeight: viewportHeight)
        let mid = TeleprompterSync.offsetY(
            forPlayhead: 2.5, tokenFlowY: flowY,
            viewportHeight: viewportHeight, contentHeight: contentHeight
        )
        #expect(mid == (flowY[2] + flowY[3]) / 2 - anchor)
        #expect(TeleprompterSync.tokenIndex(forPlayhead: 2.5, tokenCount: 20) == 2)
        // Clamps at both ends.
        #expect(TeleprompterSync.tokenIndex(forPlayhead: 99, tokenCount: 20) == 19)
        #expect(TeleprompterSync.tokenIndex(forPlayhead: -3, tokenCount: 20) == 0)
        #expect(TeleprompterSync.tokenIndex(forPlayhead: 0, tokenCount: 0) == nil)
    }

    @Test("Last token reaches the anchor exactly (bottom padding, no clamp-short)")
    func lastTokenAnchorsExactly() throws {
        let contentHeight = try makeContentHeight()
        let flowY = syntheticFlowY(count: 80)
        let offset = TeleprompterSync.anchoredOffsetY(
            forToken: 79, tokenFlowY: flowY,
            viewportHeight: viewportHeight, contentHeight: contentHeight
        )
        let anchor = TeleprompterSync.anchorY(viewportHeight: viewportHeight)
        #expect(offset + anchor == flowY[79])
        // First token likewise.
        let first = TeleprompterSync.anchoredOffsetY(
            forToken: 0, tokenFlowY: flowY,
            viewportHeight: viewportHeight, contentHeight: contentHeight
        )
        #expect(first + anchor == flowY[0])
    }

    @Test("Out-of-range token indexes clamp to first/last anchored offsets")
    func anchoredOffsetClamps() throws {
        let contentHeight = try makeContentHeight()
        let flowY = syntheticFlowY(count: 20)
        let first = TeleprompterSync.anchoredOffsetY(forToken: 0, tokenFlowY: flowY, viewportHeight: viewportHeight, contentHeight: contentHeight)
        let last = TeleprompterSync.anchoredOffsetY(forToken: 19, tokenFlowY: flowY, viewportHeight: viewportHeight, contentHeight: contentHeight)
        #expect(TeleprompterSync.anchoredOffsetY(forToken: -5, tokenFlowY: flowY, viewportHeight: viewportHeight, contentHeight: contentHeight) == first)
        #expect(TeleprompterSync.anchoredOffsetY(forToken: 999, tokenFlowY: flowY, viewportHeight: viewportHeight, contentHeight: contentHeight) == last)
        #expect(TeleprompterSync.anchoredOffsetY(forToken: 3, tokenFlowY: [], viewportHeight: viewportHeight, contentHeight: 0) == 0)
    }

    @Test("flowY is monotonic across line breaks (last-in-line < first-next-line)")
    func flowYMonotonicAcrossLines() {
        // Token 3 is last on line 0 (x fraction 0.75), token 4 first on line 1.
        let flowY = syntheticFlowY(count: 8)
        #expect(flowY[3] < flowY[4])
        #expect(flowY[4] - flowY[3] == 9) // 36 (line) - 27 (0.75*36)
    }
}

@Suite("Teleprompter pacing shares SessionPacer (§4.3/§6)")
struct TeleprompterPacingTests {
    private let noRampSmart = PacingConfig(smartPacing: true, rampInEnabled: false)
    private let noRampMetronome = PacingConfig(smartPacing: false, rampInEnabled: false)

    @Test("Normal word at 450wpm consumes exactly the base SessionPacer word time")
    func normalWordDuration() {
        var pacer = TeleprompterPacer(wpm: 450, config: noRampSmart)
        let seconds = pacer.consumeWordDurationSeconds(for: token("plain", 0))
        #expect(abs(seconds - 60.0 / 450.0) < 1e-9)
    }

    @Test("Paragraph-end token: 2.5x word time, blank beat dropped (§6 minus pauses)")
    func paragraphEndExcludesBlankBeat() {
        let paragraphEnd = token("end.", 0, .paragraphEnd)
        var telePacer = TeleprompterPacer(wpm: 450, config: noRampSmart)
        let teleSeconds = telePacer.consumeWordDurationSeconds(for: paragraphEnd)
        #expect(abs(teleSeconds - 2.5 * 60.0 / 450.0) < 1e-9)

        // Same token through the shared SessionPacer: exactly one 250ms
        // blank beat more. That difference is the documented §6 delta.
        var sessionPacer = SessionPacer(wpm: 450, config: noRampSmart)
        let sessionSeconds = sessionPacer.duration(for: paragraphEnd) / 1000.0
        #expect(abs((sessionSeconds - teleSeconds) - 0.250) < 1e-9)
    }

    @Test("Smart multipliers apply; metronome (smart off) is constant")
    func smartMultipliersAndMetronome() {
        // Sentence-end 2.0x, long word 1.4x, number 1.5x.
        let cases: [(Token, Double)] = [
            (token("stop.", 0, .sentenceEnd), 2.0),
            (token("antidisestablishmentarianism", 0), 1.4),
            (token("1,000", 0), 1.5),
        ]
        for (word, multiplier) in cases {
            var smart = TeleprompterPacer(wpm: 600, config: noRampSmart)
            #expect(abs(smart.consumeWordDurationSeconds(for: word) - multiplier * 60.0 / 600.0) < 1e-9, "smart \(word.text)")
            var metro = TeleprompterPacer(wpm: 600, config: noRampMetronome)
            #expect(abs(metro.consumeWordDurationSeconds(for: word) - 60.0 / 600.0) < 1e-9, "metronome \(word.text)")
        }
    }

    @Test("Ramp-in: first word at 60% speed, full speed by word 10; resume re-ramps over 5")
    func rampInAndResume() {
        let config = PacingConfig(smartPacing: true, rampInEnabled: true)
        let base = 60.0 / 450.0
        var pacer = TeleprompterPacer(wpm: 450, config: config)
        let word = token("plain", 0)
        #expect(abs(pacer.consumeWordDurationSeconds(for: word) - base / 0.6) < 1e-9)
        // Consume the remaining ramp words (indexes 1...9); index 9 is full speed.
        var last = 0.0
        for _ in 1...9 { last = pacer.consumeWordDurationSeconds(for: word) }
        #expect(abs(last - base) < 1e-9)
        // Resume: re-ramp over 5 — first word slow again, index 4 full speed.
        pacer.resume()
        #expect(abs(pacer.consumeWordDurationSeconds(for: word) - base / 0.6) < 1e-9)
        for _ in 1...4 { last = pacer.consumeWordDurationSeconds(for: word) }
        #expect(abs(last - base) < 1e-9)
    }

    @Test("wpm is snapped like SessionPacer and duration scales inversely")
    func snappedWpmAndScaling() {
        #expect(TeleprompterPacer(wpm: 467, config: noRampSmart).wpm == Pacing.snappedWpm(467))
        #expect(TeleprompterPacer(wpm: 50, config: noRampSmart).wpm == 100)
        var slow = TeleprompterPacer(wpm: 300, config: noRampSmart)
        var fast = TeleprompterPacer(wpm: 600, config: noRampSmart)
        let word = token("plain", 0)
        #expect(abs(slow.consumeWordDurationSeconds(for: word) - 2 * fast.consumeWordDurationSeconds(for: word)) < 1e-9)
    }

    @Test("Peek does not consume (same value, counter untouched)")
    func peekDoesNotConsume() {
        var pacer = TeleprompterPacer(wpm: 450, config: noRampSmart)
        let word = token("plain", 0)
        let peeked = pacer.peekWordDurationSeconds(for: word)
        #expect(pacer.consumeWordDurationSeconds(for: word) == peeked)
    }
}

@Suite("Teleprompter uses the effective pacing config (#106)")
struct TeleprompterEffectivePacingConfigTests {
    @Test("Injected effective config keeps advanced multipliers and per-book overrides")
    func injectedEffectiveConfigIsPreserved() throws {
        var global = PacingConfig(smartPacing: true, rampInEnabled: false)
        global.sentenceEndMultiplier = 3.5
        global.length13PlusMultiplier = 2.1

        var perBook = global
        perBook.commaMultiplier = 2.75
        perBook.numberMultiplier = 2.4
        let json = try #require(PacingSettings.encode(perBook))
        let effective = PacingSettings.effectiveConfig(global: global, perBookJSON: json)
        #expect(effective == perBook)

        // The pre-#106 Teleprompter construction: toggles only, spec-default
        // multipliers, per-book JSON ignored.
        let toggleOnly = PacingConfig(
            smartPacing: effective.smartPacing,
            rampInEnabled: effective.rampInEnabled
        )
        #expect(toggleOnly != effective)
        #expect(toggleOnly.sentenceEndMultiplier == PacingConfig.defaultSentenceEndMultiplier)
        #expect(toggleOnly.commaMultiplier == PacingConfig.defaultCommaMultiplier)

        let resolved = TeleprompterPacing.resolvedConfig(
            injected: effective,
            smartPacing: true,
            rampInEnabled: false
        )
        #expect(resolved == effective)
        #expect(resolved.sentenceEndMultiplier == 3.5)
        #expect(resolved.commaMultiplier == 2.75)
        #expect(resolved.numberMultiplier == 2.4)
        #expect(resolved.length13PlusMultiplier == 2.1)
    }

    @Test("Teleprompter durations follow injected custom multipliers, not spec defaults")
    func teleprompterHonorsCustomMultipliers() {
        var custom = PacingConfig(smartPacing: true, rampInEnabled: false)
        custom.sentenceEndMultiplier = 3.0
        let resolved = TeleprompterPacing.resolvedConfig(
            injected: custom,
            smartPacing: true,
            rampInEnabled: false
        )
        var injected = TeleprompterPacer(wpm: 600, config: resolved)
        let injectedSeconds = injected.consumeWordDurationSeconds(for: token("stop.", 0, .sentenceEnd))
        #expect(abs(injectedSeconds - 3.0 * 60.0 / 600.0) < 1e-9)

        var defaults = TeleprompterPacer(
            wpm: 600,
            config: PacingConfig(smartPacing: true, rampInEnabled: false)
        )
        let defaultSeconds = defaults.consumeWordDurationSeconds(for: token("stop.", 0, .sentenceEnd))
        #expect(abs(defaultSeconds - 2.0 * 60.0 / 600.0) < 1e-9)
        #expect(injectedSeconds != defaultSeconds)
    }

    @Test("Nil injection falls back to the Smart Pacing and Ramp-in toggles")
    func nilInjectionUsesToggles() {
        let resolved = TeleprompterPacing.resolvedConfig(
            injected: nil,
            smartPacing: false,
            rampInEnabled: true
        )
        #expect(resolved.smartPacing == false)
        #expect(resolved.rampInEnabled == true)
        #expect(resolved.sentenceEndMultiplier == PacingConfig.defaultSentenceEndMultiplier)
    }
}

@Suite("Teleprompter playback playhead (§6)")
struct TeleprompterPlaybackTests {
    /// Metronome, no ramp: every token exactly 0.1s at 600wpm.
    private var metronome: PacingConfig { PacingConfig(smartPacing: false, rampInEnabled: false) }

    private func playback(count: Int = 40, start: Int = 0, wpm: Int = 600) -> TeleprompterPlayback {
        TeleprompterPlayback(
            tokens: makeTokens(count: count),
            startTokenIndex: start,
            pacer: TeleprompterPacer(wpm: wpm, config: metronome)
        )
    }

    @Test("Entry seek lands on the exact start token, fraction zero")
    func entrySeekExact() {
        let player = playback(start: 17)
        #expect(player.currentTokenIndex == 17)
        #expect(player.playhead == 17)
        // Out-of-range starts clamp.
        #expect(playback(count: 5, start: 99).currentTokenIndex == 4)
        #expect(playback(count: 5, start: -2).currentTokenIndex == 0)
    }

    @Test("Advance crosses tokens at pacer durations and reports landed tokens")
    func advanceLandsExactTokens() {
        var playback = playback(start: 10)
        #expect(playback.advance(bySeconds: 0.05) == nil) // half of token 10
        #expect(playback.currentTokenIndex == 10)
        #expect(abs(playback.playhead - 10.5) < 1e-6)
        #expect(playback.advance(bySeconds: 0.05) == 11) // completes token 10
        #expect(playback.currentTokenIndex == 11)
        #expect(abs(playback.playhead - 11.0) < 1e-6)
        // One big step crosses multiple tokens, lands exact.
        #expect(playback.advance(bySeconds: 0.35) == 14)
        #expect(abs(playback.playhead - 14.5) < 1e-6)
    }

    @Test("Seek (scrub/entry/external jump) resets fraction on the exact token")
    func seekExact() {
        var playback = playback(start: 0)
        _ = playback.advance(bySeconds: 0.07)
        playback.seek(to: 23)
        #expect(playback.currentTokenIndex == 23)
        #expect(playback.playhead == 23)
        #expect(playback.advance(bySeconds: 0.1) == 24)
    }

    @Test("End of chapter stops on the last token and stays there")
    func endOfChapter() {
        var playback = playback(count: 5, start: 3)
        _ = playback.advance(bySeconds: 0.1) // token 4 (last)
        #expect(playback.currentTokenIndex == 4)
        #expect(!playback.isAtEnd)
        _ = playback.advance(bySeconds: 0.1) // last token elapses
        #expect(playback.isAtEnd)
        #expect(playback.currentTokenIndex == 4)
        #expect(playback.advance(bySeconds: 10) == nil)
        #expect(playback.currentTokenIndex == 4)
    }

    @Test("Empty chapter never crashes and reports no token")
    func emptyChapter() {
        var playback = TeleprompterPlayback(
            tokens: [], startTokenIndex: 3,
            pacer: TeleprompterPacer(wpm: 450, config: metronome)
        )
        #expect(playback.isAtEnd)
        #expect(playback.advance(bySeconds: 1) == nil)
        #expect(playback.playhead == 0)
    }

    @Test("Live rate change preserves fraction and rescales the remainder")
    func updateRatePreservesFraction() {
        var playback = playback(start: 0, wpm: 300) // 0.2s per token
        _ = playback.advance(bySeconds: 0.1) // halfway through token 0
        #expect(abs(playback.progressInCurrentToken - 0.5) < 1e-9)
        playback.updateRate(wpm: 600, config: metronome) // now 0.1s per token
        #expect(abs(playback.progressInCurrentToken - 0.5) < 1e-9)
        #expect(playback.advance(bySeconds: 0.04) == nil) // 0.09 elapsed of 0.1
        #expect(playback.advance(bySeconds: 0.02) == 1) // crosses at new rate
    }

    @Test("Resume restarts the current token under the resume ramp")
    func resumeRestartsCurrentToken() {
        // Ramp on: first token takes base/0.6; after partial advance + resume,
        // a full base duration only covers 60% (resume ramp factor).
        let config = PacingConfig(smartPacing: false, rampInEnabled: true)
        var playback = TeleprompterPlayback(
            tokens: makeTokens(count: 10), startTokenIndex: 4,
            pacer: TeleprompterPacer(wpm: 600, config: config)
        )
        let base = 60.0 / 600.0
        _ = playback.advance(bySeconds: base * 0.3)
        playback.resume()
        #expect(playback.currentTokenIndex == 4)
        #expect(playback.playhead == 4)
        _ = playback.advance(bySeconds: base)
        #expect(playback.currentTokenIndex == 4) // still on token (ramp-slowed)
        #expect(abs(playback.progressInCurrentToken - 0.6) < 1e-9)
    }

    @Test("Scrub derivation feeds playback seek: same token both directions")
    func scrubThenPlaySameToken() throws {
        let tokens = makeTokens(count: 40)
        let flowY = syntheticFlowY(count: tokens.count)
        // User scrubs so token 21 sits at the anchor.
        let offset = TeleprompterSync.anchoredOffsetY(
            forToken: 21, tokenFlowY: flowY,
            viewportHeight: 300, contentHeight: 10_000
        )
        let scrubbed = try #require(TeleprompterSync.tokenIndex(
            atAnchorContentY: offset + TeleprompterSync.anchorY(viewportHeight: 300),
            tokenFlowY: flowY
        ))
        var playback = TeleprompterPlayback(
            tokens: tokens, startTokenIndex: 0,
            pacer: TeleprompterPacer(wpm: 600, config: metronome)
        )
        playback.seek(to: scrubbed)
        #expect(BookPosition(chapterIndex: 0, tokenIndex: playback.currentTokenIndex)
                == BookPosition(chapterIndex: 0, tokenIndex: 21))
        // Playing from there crosses to 22 after exactly one token duration.
        #expect(playback.advance(bySeconds: 0.1) == 22)
    }
}

@Suite("Teleprompter playback session consumption (#114)")
struct TeleprompterSessionConsumptionTests {
    /// Metronome, no ramp: every token exactly 0.1s at 600wpm.
    private var metronome: PacingConfig { PacingConfig(smartPacing: false, rampInEnabled: false) }

    private func playback(count: Int = 40, start: Int = 0, wpm: Int = 600) -> TeleprompterPlayback {
        TeleprompterPlayback(
            tokens: makeTokens(count: count),
            startTokenIndex: start,
            pacer: TeleprompterPacer(wpm: wpm, config: metronome)
        )
    }

    @Test("Advance credits consumed words and playing seconds")
    func advanceCreditsWordsAndSeconds() {
        var player = playback(start: 0)
        #expect(player.consumedWords == 0)
        #expect(player.consumedSeconds == 0)
        #expect(player.advance(bySeconds: 0.05) == nil) // mid-token: time only
        #expect(player.consumedWords == 0)
        #expect(abs(player.consumedSeconds - 0.05) < 1e-9)
        #expect(player.advance(bySeconds: 0.05) == 1) // token 0 consumed
        #expect(player.consumedWords == 1)
        #expect(abs(player.consumedSeconds - 0.10) < 1e-9)
        // One tick can cross several tokens; credit every word left behind.
        #expect(player.advance(bySeconds: 0.35) == 4)
        #expect(player.consumedWords == 4)
        #expect(abs(player.consumedSeconds - 0.45) < 1e-9)
    }

    @Test("Seek/scrub does not credit skipped words or seconds")
    func seekDoesNotCreditConsumption() {
        var player = playback(start: 0)
        _ = player.advance(bySeconds: 0.1)
        #expect(player.consumedWords == 1)
        player.seek(to: 20)
        #expect(player.currentTokenIndex == 20)
        #expect(player.consumedWords == 1)
        #expect(abs(player.consumedSeconds - 0.1) < 1e-9)
        #expect(player.advance(bySeconds: 0.1) == 21)
        #expect(player.consumedWords == 2)
    }

    @Test("End-of-chapter dwell still counts playing time")
    func endOfChapterCountsSeconds() {
        var player = playback(count: 3, start: 2)
        _ = player.advance(bySeconds: 0.1) // last token elapses
        #expect(player.isAtEnd)
        #expect(player.consumedWords == 0) // last token never left behind, same as RSVP
        #expect(abs(player.consumedSeconds - 0.1) < 1e-9)
        #expect(player.advance(bySeconds: 1) == nil)
        #expect(abs(player.consumedSeconds - 0.1) < 1e-9)
    }
}
