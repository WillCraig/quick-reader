import Foundation

/// Every §4.3 multiplier, individually adjustable. Defaults are exactly the
/// SPEC §4.3 table. `urlEmailMultiplier` (1.5) and `paragraphBlankBeatMs`
/// (250 ms) are package extensions: §4.2 requires URLs/emails to "get extra
/// time" and §4.3 requires a "brief blank beat" after a paragraph, without
/// naming numeric values.
public struct PacingConfig: Codable, Equatable, Sendable {
    /// Off = metronome (1.0× for every smart factor, no blank beat).
    /// Ramp-in is independent of this toggle (SPEC §11 lists it separately).
    public var smartPacing: Bool
    public var rampInEnabled: Bool

    public var length9To12Multiplier: Double
    public var length13PlusMultiplier: Double
    public var commaMultiplier: Double
    public var semicolonColonMultiplier: Double
    public var sentenceEndMultiplier: Double
    public var paragraphEndMultiplier: Double
    public var numberMultiplier: Double
    public var allCapsMultiplier: Double
    public var paragraphFirstMultiplier: Double
    public var urlEmailMultiplier: Double

    /// Extra fixed pause after a paragraph-end token, in milliseconds.
    /// Added by `durationMs`, excluded from `wordDurationMs`, and not
    /// scaled by ramp-in. 0 when smart pacing is off.
    public var paragraphBlankBeatMs: Double

    /// SPEC §4.3 default word-length multipliers.
    public static let defaultLength9To12Multiplier: Double = 1.2
    public static let defaultLength13PlusMultiplier: Double = 1.4
    public static let defaultCommaMultiplier: Double = 1.5
    public static let defaultSemicolonColonMultiplier: Double = 1.5
    public static let defaultSentenceEndMultiplier: Double = 2.0
    public static let defaultParagraphEndMultiplier: Double = 2.5
    public static let defaultNumberMultiplier: Double = 1.5
    public static let defaultAllCapsMultiplier: Double = 1.3
    public static let defaultParagraphFirstMultiplier: Double = 1.2
    public static let defaultUrlEmailMultiplier: Double = 1.5

    public init(
        smartPacing: Bool = true,
        rampInEnabled: Bool = true,
        length9To12Multiplier: Double = PacingConfig.defaultLength9To12Multiplier,
        length13PlusMultiplier: Double = PacingConfig.defaultLength13PlusMultiplier,
        commaMultiplier: Double = PacingConfig.defaultCommaMultiplier,
        semicolonColonMultiplier: Double = PacingConfig.defaultSemicolonColonMultiplier,
        sentenceEndMultiplier: Double = PacingConfig.defaultSentenceEndMultiplier,
        paragraphEndMultiplier: Double = PacingConfig.defaultParagraphEndMultiplier,
        numberMultiplier: Double = PacingConfig.defaultNumberMultiplier,
        allCapsMultiplier: Double = PacingConfig.defaultAllCapsMultiplier,
        paragraphFirstMultiplier: Double = PacingConfig.defaultParagraphFirstMultiplier,
        urlEmailMultiplier: Double = PacingConfig.defaultUrlEmailMultiplier,
        paragraphBlankBeatMs: Double = Pacing.defaultParagraphBlankBeatMs
    ) {
        self.smartPacing = smartPacing
        self.rampInEnabled = rampInEnabled
        self.length9To12Multiplier = length9To12Multiplier
        self.length13PlusMultiplier = length13PlusMultiplier
        self.commaMultiplier = commaMultiplier
        self.semicolonColonMultiplier = semicolonColonMultiplier
        self.sentenceEndMultiplier = sentenceEndMultiplier
        self.paragraphEndMultiplier = paragraphEndMultiplier
        self.numberMultiplier = numberMultiplier
        self.allCapsMultiplier = allCapsMultiplier
        self.paragraphFirstMultiplier = paragraphFirstMultiplier
        self.urlEmailMultiplier = urlEmailMultiplier
        self.paragraphBlankBeatMs = paragraphBlankBeatMs
    }
}

/// SPEC §4.3 pacing math (2026-12 revision: pauses no longer stack — see
/// ``multiplier(for:config:)``). Pure functions; `SessionPacer` holds the
/// counter.
///
/// **Model (researched; see .research/rsvp-readability-research.md):**
/// - **Display factors** (word length, number, all-caps, URL/email,
///   paragraph-first) multiply with each other as before: they all express
///   "this word needs longer on screen to be read".
/// - **Punctuation pauses** no longer *compound* with display factors:
///   the punctuation factor contributes a pause *extra*
///   (`punctuationFactor − 1`) and the token's total is
///   `max(displayFactor, 1 + pauseExtra)`. Stacking produced measured
///   ~3.5×+ dwells on long paragraph-final words (a 717 ms frozen word at
///   450 wpm) that read as the reader stalling on a period.
/// - Sentence/paragraph-end frames are **split into dwell + blank tail**
///   (``dwellMs(for:wpm:config:sessionIndex:rampLength:)`` /
///   ``blankTailMs(for:wpm:config:sessionIndex:rampLength:)``): the word
///   is visible for its display-factor time, then hidden for the
///   punctuation pause, so the boundary reads as a beat rather than a
///   frozen word. Comma/semicolon pauses stay as extra dwell. Token
///   *totals* are unchanged by the split, so wpm math, stats and chunk
///   invariants hold.
///
/// Word length counts letters/digits only (`Token.alphanumericLength`).
public enum Pacing {
    public static let minWpm = 100
    public static let maxWpm = 1000
    public static let rampInWordCount = 10
    public static let resumeRampWordCount = 5
    public static let defaultParagraphBlankBeatMs: Double = 250

    // MARK: - Speed snapping (§4.3: 100–1000 wpm, steps of 10, 25 above 600)

    public static func clampedWpm(_ wpm: Int) -> Int {
        min(max(wpm, minWpm), maxWpm)
    }

    /// Clamps to 100...1000 and rounds to the nearest step (10 up to 600,
    /// 25 above 600; ties round up).
    public static func snappedWpm(_ wpm: Int) -> Int {
        let clamped = clampedWpm(wpm)
        let step = clamped > 600 ? 25 : 10
        let rounded = ((clamped + step / 2) / step) * step
        return clampedWpm(rounded)
    }

    public static func baseDurationMs(wpm: Int) -> Double {
        60_000.0 / Double(snappedWpm(wpm))
    }

    // MARK: - Ramp-in (§4.3)

    /// Speed ramp: `sessionIndex` 0 → 60% of target speed, rising linearly
    /// to 100% at the last ramp word (`rampLength - 1`). Indices at or past
    /// `rampLength` run at 100%. Disabled / non-positive ramp ⇒ 100%.
    public static func rampSpeedFactor(sessionIndex: Int, rampLength: Int = rampInWordCount, enabled: Bool = true) -> Double {
        guard enabled, rampLength > 0, sessionIndex >= 0, sessionIndex < rampLength else {
            return 1.0
        }
        let divisor = Double(max(1, rampLength - 1))
        let progress = min(1.0, Double(sessionIndex) / divisor)
        return 0.6 + 0.4 * progress
    }

    /// Duration multiplier implied by the ramp (1 / speed factor).
    public static func rampDurationMultiplier(sessionIndex: Int, rampLength: Int = rampInWordCount, enabled: Bool = true) -> Double {
        1.0 / rampSpeedFactor(sessionIndex: sessionIndex, rampLength: rampLength, enabled: enabled)
    }

    // MARK: - Multipliers

    static func lengthFactor(forAlphanumericLength length: Int, config: PacingConfig) -> Double {
        if length >= 13 { return max(0, config.length13PlusMultiplier) }
        if length >= 9 { return max(0, config.length9To12Multiplier) }
        return 1.0
    }

    static func punctuationFactor(for punctuationClass: PunctuationClass, config: PacingConfig) -> Double {
        switch punctuationClass {
        case .none, .other:
            return 1.0
        case .comma:
            return max(0, config.commaMultiplier)
        case .semicolonColon:
            return max(0, config.semicolonColonMultiplier)
        case .sentenceEnd:
            return max(0, config.sentenceEndMultiplier)
        case .paragraphEnd:
            return max(0, config.paragraphEndMultiplier)
        }
    }

    private static func secondaryFactors(for token: Token, config: PacingConfig) -> Double {
        var factor = 1.0
        if token.isNumberToken { factor *= max(0, config.numberMultiplier) }
        if token.isAllCaps { factor *= max(0, config.allCapsMultiplier) }
        if token.isURLOrEmail { factor *= max(0, config.urlEmailMultiplier) }
        return factor
    }

    /// Display-only multiplier for one token: length × number × all-caps ×
    /// URL/email × paragraph-first, **without** any punctuation pause.
    /// This is how long the word must be *visible* to be read. 1.0 when
    /// smart pacing is off.
    public static func displayMultiplier(for token: Token, config: PacingConfig = PacingConfig()) -> Double {
        guard config.smartPacing else { return 1.0 }
        var factor = lengthFactor(forAlphanumericLength: token.alphanumericLength, config: config)
        factor *= secondaryFactors(for: token, config: config)
        if token.isParagraphStart {
            factor *= max(0, config.paragraphFirstMultiplier)
        }
        return factor
    }

    /// The full punctuation factor of the token's class (1.0 for `.none` /
    /// `.other`). Exposed for the pause math and the Advanced Pacing UI.
    public static func punctuationPauseMultiplier(for token: Token, config: PacingConfig = PacingConfig()) -> Double {
        guard config.smartPacing else { return 1.0 }
        return punctuationFactor(for: token.punctuationClass, config: config)
    }

    /// Combined total multiplier for one token — the token's whole frame
    /// time is `base × multiplier`. Punctuation pauses do not stack with
    /// display factors: `max(display, punctuation)` wins, so e.g. a
    /// 13-letter paragraph-final word is 2.5× (not 1.4 × 2.5 = 3.5×) and a
    /// paragraph-first sentence end is 2.0× (not 1.2 × 2.0 = 2.4×).
    /// 1.0 when smart pacing is off; ramp-in is applied separately in the
    /// duration functions.
    public static func multiplier(for token: Token, config: PacingConfig = PacingConfig()) -> Double {
        guard config.smartPacing else { return 1.0 }
        let display = displayMultiplier(for: token, config: config)
        let pause = punctuationPauseMultiplier(for: token, config: config)
        return max(display, pause)
    }

    /// Blank beat following this token (ms). Non-zero only for a
    /// paragraph-end token under smart pacing.
    public static func blankBeatMs(for token: Token, config: PacingConfig = PacingConfig()) -> Double {
        guard config.smartPacing, token.punctuationClass == .paragraphEnd else { return 0 }
        return max(0, config.paragraphBlankBeatMs)
    }

    // MARK: - Durations

    /// Word-display duration excluding the paragraph blank beat.
    public static func wordDurationMs(
        for token: Token,
        wpm: Int,
        config: PacingConfig = PacingConfig(),
        sessionIndex: Int = 0,
        rampLength: Int = rampInWordCount
    ) -> Double {
        baseDurationMs(wpm: wpm)
            * multiplier(for: token, config: config)
            * rampDurationMultiplier(sessionIndex: sessionIndex, rampLength: rampLength, enabled: config.rampInEnabled)
    }

    /// Full duration for one token: word duration + blank beat (if any).
    public static func durationMs(
        for token: Token,
        wpm: Int,
        config: PacingConfig = PacingConfig(),
        sessionIndex: Int = 0,
        rampLength: Int = rampInWordCount
    ) -> Double {
        wordDurationMs(for: token, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength)
            + blankBeatMs(for: token, config: config)
    }

    // MARK: - Dwell / blank-tail split (sentence & paragraph beats)

    /// How long the word is **visible** inside its frame. For most tokens
    /// this is the whole frame (`durationMs`). For a sentence-/paragraph-end
    /// token the frame is split: the word shows its display-factor time
    /// (``displayMultiplier``), and the remaining punctuation pause is a
    /// **blank tail** (``blankTailMs``) in which the strip hides the word —
    /// the boundary reads as a beat instead of a frozen word. `dwell +
    /// blankTail == durationMs` always.
    public static func dwellMs(
        for token: Token,
        wpm: Int,
        config: PacingConfig = PacingConfig(),
        sessionIndex: Int = 0,
        rampLength: Int = rampInWordCount
    ) -> Double {
        let ramp = rampDurationMultiplier(sessionIndex: sessionIndex, rampLength: rampLength, enabled: config.rampInEnabled)
        switch token.punctuationClass {
        case .sentenceEnd, .paragraphEnd:
            guard config.smartPacing else { fallthrough }
            return baseDurationMs(wpm: wpm)
                * displayMultiplier(for: token, config: config)
                * ramp
        case .none, .comma, .semicolonColon, .other:
            return wordDurationMs(for: token, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength)
        }
    }

    /// The blank (word-hidden) tail of a token's frame: `durationMs −
    /// dwellMs`. Non-zero only for sentence-/paragraph-end tokens under
    /// smart pacing; includes the paragraph blank beat.
    public static func blankTailMs(
        for token: Token,
        wpm: Int,
        config: PacingConfig = PacingConfig(),
        sessionIndex: Int = 0,
        rampLength: Int = rampInWordCount
    ) -> Double {
        let total = durationMs(for: token, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength)
        let dwell = dwellMs(for: token, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength)
        return max(0, total - dwell)
    }

    // MARK: - Chunk durations (§4.3 chunk mode)

    /// Effective multiplier for a chunk frame: the **sum** of the per-token
    /// multipliers (`multiplier(for:)` for each token in the chunk).
    ///
    /// Effective-wpm invariant: a frame showing N words must last as long
    /// as those N words at 1-word pacing, otherwise chunk 3 at a displayed
    /// 450 wpm delivers ~1350 wpm. Summing per-token multipliers (each
    /// token keeps its own §4.3 length/punctuation/number/all-caps/URL and
    /// paragraph-first factors) is what guarantees that. This supersedes
    /// the earlier "longest word + terminating punctuation, one word's
    /// worth of time" reading, which broke the invariant. A 1-word chunk's
    /// multiplier equals its token's multiplier, exactly as before. An
    /// empty chunk has multiplier 0. When smart pacing is off each token
    /// contributes 1.0, so the frame multiplier equals the word count.
    public static func chunkMultiplier(for chunk: Chunk, config: PacingConfig = PacingConfig()) -> Double {
        chunk.tokens.reduce(0.0) { $0 + multiplier(for: $1, config: config) }
    }

    /// Chunk word duration excluding blank beats: the sum of the per-token
    /// word durations, each ramp-scaled at its own successive session
    /// index (`sessionIndex`, `sessionIndex + 1`, …) so a chunk sequence
    /// costs exactly what the same words cost one at a time. For a 1-word
    /// chunk this is identical to `wordDurationMs(for:)`.
    public static func chunkWordDurationMs(
        for chunk: Chunk,
        wpm: Int,
        config: PacingConfig = PacingConfig(),
        sessionIndex: Int = 0,
        rampLength: Int = rampInWordCount
    ) -> Double {
        chunk.tokens.enumerated().reduce(0.0) { sum, pair in
            sum + wordDurationMs(
                for: pair.element,
                wpm: wpm,
                config: config,
                sessionIndex: sessionIndex + pair.offset,
                rampLength: rampLength
            )
        }
    }

    /// Full duration for one chunk frame: chunk word duration + blank
    /// beats (one per paragraph-end token in the chunk; normally only the
    /// terminating token can carry one). For a 1-word chunk this equals
    /// `durationMs(for:)` exactly.
    public static func chunkDurationMs(
        for chunk: Chunk,
        wpm: Int,
        config: PacingConfig = PacingConfig(),
        sessionIndex: Int = 0,
        rampLength: Int = rampInWordCount
    ) -> Double {
        let beats = chunk.tokens.reduce(0.0) { $0 + blankBeatMs(for: $1, config: config) }
        return chunkWordDurationMs(for: chunk, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength) + beats
    }

    /// Visible (dwell) portion of a chunk frame: the sum of per-token
    /// dwells. `chunkDwellMs + chunkBlankTailMs == chunkDurationMs`.
    public static func chunkDwellMs(
        for chunk: Chunk,
        wpm: Int,
        config: PacingConfig = PacingConfig(),
        sessionIndex: Int = 0,
        rampLength: Int = rampInWordCount
    ) -> Double {
        chunk.tokens.enumerated().reduce(0.0) { sum, pair in
            sum + dwellMs(
                for: pair.element,
                wpm: wpm,
                config: config,
                sessionIndex: sessionIndex + pair.offset,
                rampLength: rampLength
            )
        }
    }

    /// Blank-tail portion of a chunk frame: `chunkDurationMs −
    /// chunkDwellMs`.
    public static func chunkBlankTailMs(
        for chunk: Chunk,
        wpm: Int,
        config: PacingConfig = PacingConfig(),
        sessionIndex: Int = 0,
        rampLength: Int = rampInWordCount
    ) -> Double {
        let total = chunkDurationMs(for: chunk, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength)
        let dwell = chunkDwellMs(for: chunk, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength)
        return max(0, total - dwell)
    }
}

/// Stateful session counter for ramp-in. `sessionIndex` counts *words*
/// shown since play/resume; chunk durations advance it by the chunk's word
/// count so a 10-word ramp covers the same amount of text in any chunk mode.
/// Call `resume()` on resume-from-pause to re-ramp over 5 words (§4.3).
public struct SessionPacer: Sendable {
    public var config: PacingConfig
    public var wpm: Int
    public private(set) var sessionIndex: Int
    public private(set) var rampLength: Int

    public init(wpm: Int, config: PacingConfig = PacingConfig(), rampLength: Int = Pacing.rampInWordCount) {
        self.config = config
        self.wpm = wpm
        self.sessionIndex = 0
        self.rampLength = rampLength
    }

    public mutating func duration(for token: Token) -> Double {
        let result = Pacing.durationMs(for: token, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength)
        sessionIndex += 1
        return result
    }

    /// One frame's timing as a (total, dwell) pair: `total` is the whole
    /// frame (`duration(for:)`); `dwell` is the word-visible part
    /// (``Pacing/dwellMs(for:wpm:config:sessionIndex:rampLength:)``), the
    /// remainder being the blank tail. Advances the session counter once.
    public mutating func frame(for token: Token) -> (total: Double, dwell: Double) {
        let total = Pacing.durationMs(for: token, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength)
        let dwell = Pacing.dwellMs(for: token, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength)
        sessionIndex += 1
        return (total, dwell)
    }

    public mutating func chunkDuration(for chunk: Chunk) -> Double {
        let result = Pacing.chunkDurationMs(for: chunk, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength)
        sessionIndex += chunk.tokens.count
        return result
    }

    /// Chunk-frame (total, dwell) pair, like ``frame(for:)``.
    public mutating func chunkFrame(for chunk: Chunk) -> (total: Double, dwell: Double) {
        let total = Pacing.chunkDurationMs(for: chunk, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength)
        let dwell = Pacing.chunkDwellMs(for: chunk, wpm: wpm, config: config, sessionIndex: sessionIndex, rampLength: rampLength)
        sessionIndex += chunk.tokens.count
        return (total, dwell)
    }

    /// Resume-from-pause: counter restarts with the shorter 5-word ramp.
    public mutating func resume() {
        sessionIndex = 0
        rampLength = Pacing.resumeRampWordCount
    }

    /// Fresh session start: counter restarts with the 10-word ramp.
    public mutating func restart() {
        sessionIndex = 0
        rampLength = Pacing.rampInWordCount
    }
}
