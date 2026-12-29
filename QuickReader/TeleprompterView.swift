import CoreGraphics
import RsvpEngine
import SwiftUI
import UIKit

// Teleprompter (SPEC §6): continuous smooth scroll, current token anchored at
// anchor height, tap = pause, same position model as RSVP/Full Page (§4.2).
//
// Sync model (issue #25): the playhead is a fractional *token* position in
// the shared BookPosition(chapterIndex, tokenIndex) stream — never a scroll
// fraction. Each token has a "flow Y": its layout line's top plus its
// intra-line progress (glyph X / line width × line height). Flow Y is
// strictly increasing across tokens (including within a line), so
// token -> anchored scroll offset -> token at anchor is an exact round trip
// for every token, and a manual scrub derives the exact token from the
// anchor point. Scroll positions are derived from the playhead, never the
// other way round during playback/pause/entry.
//
// Pacing (§4.3 via SessionPacer, §6 "minus per-word pauses"): playback
// timing comes from TeleprompterPacer, which wraps the shared SessionPacer
// (same wpm snapping, ramp-in/resume ramp, smart multipliers) but drops the
// paragraph blank beat and scrolls continuously between token anchors
// instead of dwelling word-by-word. There is no private timer formula.
//
// ReaderView contract:
//   - `startTokenIndex` is the shared position.tokenIndex captured when
//     entering teleprompter mode (teleStartToken); the view is `.id`-keyed
//     by chapter+start, so entry recreates it anchored on that exact token.
//   - `onPositionApprox` is the shared-position callback (ReaderView's
//     setPosition normalizes via RsvpCursor). It is now exact, not
//     approximate, despite the legacy name kept for call-site compatibility.
//     `onPositionChange` is an optional preferred alias for future wiring.
//   - `wpm` is ReaderView's pacer.wpm (already snapped, live via its
//     controls). ReaderView injects its cached effective `PacingConfig`
//     (advanced multipliers + per-book override). If `pacingConfig` is
//     omitted, Smart-pacing/ramp toggles are read from the same
//     @AppStorage keys ReaderView uses.

// MARK: - Pure sync logic (§4.2/§6)

/// Mapping between token indexes and vertical scroll offsets at the anchor.
/// All functions are pure over a `tokenFlowY` array parallel to the chapter
/// tokens (see flowY(lineY:glyphX:lineHeight:containerWidth:topPadding:)).
public enum TeleprompterSync {
    /// Anchor height as a fraction of viewport height (§6 "current line
    /// kept at anchor height"; upper-third prompt line).
    public static let anchorFraction: CGFloat = 0.35

    public static func anchorY(viewportHeight: CGFloat, anchorFraction: CGFloat = TeleprompterSync.anchorFraction) -> CGFloat {
        max(0, viewportHeight * anchorFraction)
    }

    /// Content padding above the first line so token 0 can sit at the anchor.
    public static func topPadding(viewportHeight: CGFloat, anchorFraction: CGFloat = TeleprompterSync.anchorFraction) -> CGFloat {
        anchorY(viewportHeight: viewportHeight, anchorFraction: anchorFraction)
    }

    /// Content padding below the last line so the last token can reach the
    /// anchor (plus one line of slack so the anchored offset is never
    /// clamped short of the last token's flow Y).
    public static func bottomPadding(viewportHeight: CGFloat, lineHeight: CGFloat, anchorFraction: CGFloat = TeleprompterSync.anchorFraction) -> CGFloat {
        max(0, viewportHeight - anchorY(viewportHeight: viewportHeight, anchorFraction: anchorFraction)) + max(0, lineHeight)
    }

    public static func maxOffsetY(contentHeight: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        max(0, contentHeight - viewportHeight)
    }

    /// Flow Y for one token from its layout line: line top + intra-line
    /// progress. Strictly increasing in token order for real laid-out text:
    /// within a line glyph X increases; across lines the next line top is a
    /// full line height below, past any intra-line fraction (< 1.0).
    public static func flowY(lineY: CGFloat, glyphX: CGFloat, lineHeight: CGFloat, containerWidth: CGFloat, topPadding: CGFloat) -> CGFloat {
        let fraction = containerWidth > 0 ? min(max(glyphX / containerWidth, 0), 1) : 0
        return topPadding + lineY + fraction * max(0, lineHeight)
    }

    /// Scroll offset that places `tokenIndex`'s flow Y exactly at the anchor,
    /// clamped to the scrollable range. With top/bottom padding as above,
    /// no token clamps short of its anchor position.
    public static func anchoredOffsetY(
        forToken tokenIndex: Int,
        tokenFlowY: [CGFloat],
        viewportHeight: CGFloat,
        contentHeight: CGFloat,
        anchorFraction: CGFloat = TeleprompterSync.anchorFraction
    ) -> CGFloat {
        guard !tokenFlowY.isEmpty else { return 0 }
        let clamped = min(max(tokenIndex, 0), tokenFlowY.count - 1)
        let desired = tokenFlowY[clamped] - anchorY(viewportHeight: viewportHeight, anchorFraction: anchorFraction)
        return min(max(desired, 0), maxOffsetY(contentHeight: contentHeight, viewportHeight: viewportHeight))
    }

    /// Scroll offset for a fractional token playhead (linear interpolation
    /// between neighbouring token flow Ys), clamped like anchoredOffsetY.
    public static func offsetY(
        forPlayhead playhead: Double,
        tokenFlowY: [CGFloat],
        viewportHeight: CGFloat,
        contentHeight: CGFloat,
        anchorFraction: CGFloat = TeleprompterSync.anchorFraction
    ) -> CGFloat {
        guard !tokenFlowY.isEmpty else { return 0 }
        let last = tokenFlowY.count - 1
        let clampedPlayhead = min(max(playhead, 0), Double(last))
        let floorIndex = min(Int(clampedPlayhead.rounded(.down)), last)
        let y: CGFloat
        if floorIndex >= last {
            y = tokenFlowY[last]
        } else {
            let fraction = CGFloat(clampedPlayhead - Double(floorIndex))
            y = tokenFlowY[floorIndex] + fraction * (tokenFlowY[floorIndex + 1] - tokenFlowY[floorIndex])
        }
        let desired = y - anchorY(viewportHeight: viewportHeight, anchorFraction: anchorFraction)
        return min(max(desired, 0), maxOffsetY(contentHeight: contentHeight, viewportHeight: viewportHeight))
    }

    /// Token at an absolute anchor-point Y in content coordinates: the last
    /// token whose flow Y is at or above the point. This is the exact
    /// inverse of anchoredOffsetY (for offsets produced by it) and the
    /// deterministic scrub rule for arbitrary offsets.
    public static func tokenIndex(atAnchorContentY anchorContentY: CGFloat, tokenFlowY: [CGFloat]) -> Int? {
        guard !tokenFlowY.isEmpty else { return nil }
        if anchorContentY <= tokenFlowY[0] { return 0 }
        var low = 0
        var high = tokenFlowY.count - 1
        var answer = 0
        while low <= high {
            let mid = (low + high) / 2
            if tokenFlowY[mid] <= anchorContentY {
                answer = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return answer
    }

    /// Token index for a fractional playhead (floor, clamped).
    public static func tokenIndex(forPlayhead playhead: Double, tokenCount: Int) -> Int? {
        guard tokenCount > 0 else { return nil }
        return min(max(Int(playhead.rounded(.down)), 0), tokenCount - 1)
    }
}

// MARK: - Glyph layout mapping (#108)

/// Maps UTF-16 token ranges onto `NSLayoutManager` glyph geometry.
/// Character offsets are not glyph indexes: shaping, ligatures, and
/// combining marks can make glyph count differ from UTF-16 length.
enum TeleprompterGlyphLayout {
    /// First glyph index for a UTF-16 character range, or nil when the
    /// range is empty, out of bounds, or maps to no glyphs.
    static func glyphIndex(
        forCharacterRange characterRange: NSRange,
        layoutManager: NSLayoutManager
    ) -> Int? {
        let glyphCount = layoutManager.numberOfGlyphs
        guard glyphCount > 0,
              characterRange.length > 0,
              characterRange.location != NSNotFound,
              characterRange.location >= 0
        else { return nil }

        let textLength = layoutManager.textStorage?.length ?? 0
        guard textLength > 0, characterRange.location < textLength else { return nil }

        let clampedLength = min(characterRange.length, textLength - characterRange.location)
        guard clampedLength > 0 else { return nil }
        let clamped = NSRange(location: characterRange.location, length: clampedLength)

        let glyphRange = layoutManager.glyphRange(
            forCharacterRange: clamped,
            actualCharacterRange: nil
        )
        guard glyphRange.location != NSNotFound,
              glyphRange.length > 0,
              glyphRange.location < glyphCount
        else { return nil }
        return glyphRange.location
    }

    /// Per-token flow Y from laid-out line fragments. Empty or unmapped
    /// ranges reuse the previous token's flow Y (or `topPadding`).
    static func tokenFlowY(
        tokenNSRanges: [NSRange],
        layoutManager: NSLayoutManager,
        containerWidth: CGFloat,
        topPadding: CGFloat
    ) -> [CGFloat] {
        let glyphCount = layoutManager.numberOfGlyphs
        guard glyphCount > 0, !tokenNSRanges.isEmpty else { return [] }
        var flowY: [CGFloat] = []
        flowY.reserveCapacity(tokenNSRanges.count)
        for nsRange in tokenNSRanges {
            guard let glyphIndex = glyphIndex(
                forCharacterRange: nsRange,
                layoutManager: layoutManager
            ) else {
                flowY.append(flowY.last ?? topPadding)
                continue
            }
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            let glyphPoint = layoutManager.location(forGlyphAt: glyphIndex)
            flowY.append(TeleprompterSync.flowY(
                lineY: lineRect.minY,
                glyphX: glyphPoint.x,
                lineHeight: lineRect.height,
                containerWidth: containerWidth,
                topPadding: topPadding
            ))
        }
        return flowY
    }
}

// MARK: - Pacing (§4.3 SessionPacer, minus blank beat per §6)

/// Resolves the config Teleprompter actually runs with. ReaderView injects
/// the same effective config RSVP uses (global multipliers, or the book's
/// pacing JSON when set). Nil keeps the toggle-only fallback for call sites
/// that do not inject.
public enum TeleprompterPacing {
    public static func resolvedConfig(
        injected: PacingConfig?,
        smartPacing: Bool,
        rampInEnabled: Bool
    ) -> PacingConfig {
        injected ?? PacingConfig(smartPacing: smartPacing, rampInEnabled: rampInEnabled)
    }
}

/// Teleprompter timing on top of the shared SessionPacer: identical wpm
/// snapping, ramp-in/resume ramp, and smart-pacing multipliers (§4.3), but
/// each token's duration excludes the paragraph blank beat (§6: same pacing
/// model minus per-word pauses — scroll flows continuously). Consuming a
/// duration advances the SessionPacer counter exactly once per token, same
/// as RSVP.
public struct TeleprompterPacer: Sendable {
    public private(set) var pacer: SessionPacer
    private var lastConsumedSessionIndex: Int?
    private var lastConsumedRampLength: Int?

    public init(wpm: Int, config: PacingConfig = PacingConfig()) {
        pacer = SessionPacer(wpm: Pacing.snappedWpm(wpm), config: config)
    }

    public var wpm: Int { pacer.wpm }
    public var config: PacingConfig { pacer.config }

    /// Seconds to traverse `token` at the anchor (word duration only).
    public mutating func consumeWordDurationSeconds(for token: Token) -> Double {
        lastConsumedSessionIndex = pacer.sessionIndex
        lastConsumedRampLength = pacer.rampLength
        let durationMs = pacer.duration(for: token) - Pacing.blankBeatMs(for: token, config: pacer.config)
        return max(0.0001, durationMs / 1000.0)
    }

    /// Word duration without consuming: the upcoming token by default, or
    /// the last consumed token (for rescaling mid-token on a live rate
    /// change) when `useLastConsumed` is true.
    public func peekWordDurationSeconds(
        for token: Token,
        useLastConsumed: Bool = false,
        wpm overrideWpm: Int? = nil,
        config overrideConfig: PacingConfig? = nil
    ) -> Double {
        let sessionIndex = (useLastConsumed ? lastConsumedSessionIndex : nil) ?? pacer.sessionIndex
        let rampLength = (useLastConsumed ? lastConsumedRampLength : nil) ?? pacer.rampLength
        let ms = Pacing.wordDurationMs(
            for: token,
            wpm: overrideWpm ?? pacer.wpm,
            config: overrideConfig ?? pacer.config,
            sessionIndex: sessionIndex,
            rampLength: rampLength
        )
        return max(0.0001, ms / 1000.0)
    }

    public mutating func setRate(wpm: Int, config: PacingConfig) {
        pacer.wpm = Pacing.snappedWpm(wpm)
        pacer.config = config
    }

    /// Resume-from-pause: 5-word re-ramp (§4.3).
    public mutating func resume() { pacer.resume() }

    /// Fresh session start: 10-word ramp-in (§4.3).
    public mutating func restart() { pacer.restart() }
}

// MARK: - Playback playhead (fractional token position)

/// Drives the fractional token playhead from real elapsed time using
/// TeleprompterPacer durations, one consumed duration per token entered.
/// `currentTokenIndex` is the exact shared position token at any moment;
/// the fractional part interpolates the scroll offset between token anchors.
/// `consumedWords` / `consumedSeconds` are the session-stats deltas (#114):
/// playback advances them; seek/scrub does not.
public struct TeleprompterPlayback: Sendable {
    public private(set) var tokens: [Token]
    public private(set) var currentTokenIndex: Int
    public private(set) var isAtEnd: Bool
    /// Tokens left behind by playback (the current token is credited when
    /// the playhead crosses onto the next one, matching RSVP `advanceFrame`).
    public private(set) var consumedWords = 0
    /// Seconds of `advance(bySeconds:)` playback, including mid-token time.
    public private(set) var consumedSeconds: Double = 0
    private var pacer: TeleprompterPacer
    private var elapsedInCurrentToken: Double = 0
    private var currentDuration: Double?

    public init(tokens: [Token], startTokenIndex: Int, pacer: TeleprompterPacer) {
        self.tokens = tokens
        self.pacer = pacer
        currentTokenIndex = tokens.isEmpty ? 0 : min(max(startTokenIndex, 0), tokens.count - 1)
        isAtEnd = tokens.isEmpty
    }

    public var wpm: Int { pacer.wpm }
    public var config: PacingConfig { pacer.config }

    /// Fractional token position, clamped for offset interpolation.
    public var playhead: Double {
        guard !tokens.isEmpty else { return 0 }
        return min(Double(currentTokenIndex) + progressInCurrentToken, Double(tokens.count - 1))
    }

    public var progressInCurrentToken: Double {
        guard let currentDuration, currentDuration > 0 else { return 0 }
        return min(max(elapsedInCurrentToken / currentDuration, 0), 1)
    }

    private mutating func durationForCurrentToken() -> Double {
        if let currentDuration { return currentDuration }
        guard tokens.indices.contains(currentTokenIndex) else { return 0.0001 }
        let duration = pacer.consumeWordDurationSeconds(for: tokens[currentTokenIndex])
        currentDuration = duration
        return duration
    }

    /// Advances by `dt` seconds. Returns the token landed on if a token
    /// boundary was crossed during this advance (last one crossed), else nil.
    @discardableResult
    public mutating func advance(bySeconds dt: Double) -> Int? {
        guard !tokens.isEmpty, !isAtEnd, dt > 0 else { return nil }
        consumedSeconds += dt
        let startIndex = currentTokenIndex
        elapsedInCurrentToken += dt
        var landed: Int?
        while elapsedInCurrentToken >= durationForCurrentToken() {
            if currentTokenIndex >= tokens.count - 1 {
                isAtEnd = true
                elapsedInCurrentToken = currentDuration ?? elapsedInCurrentToken
                landed = currentTokenIndex
                break
            }
            elapsedInCurrentToken -= currentDuration ?? 0
            currentTokenIndex += 1
            currentDuration = nil
            landed = currentTokenIndex
        }
        consumedWords += max(0, currentTokenIndex - startIndex)
        return landed
    }

    /// Jumps the playhead to an exact token (entry anchor, external jump, or
    /// manual-scrub derivation). Does not reset the pacer counter; a
    /// following play transition applies the §4.3 resume ramp.
    public mutating func seek(to tokenIndex: Int) {
        guard !tokens.isEmpty else { return }
        currentTokenIndex = min(max(tokenIndex, 0), tokens.count - 1)
        elapsedInCurrentToken = 0
        currentDuration = nil
        isAtEnd = false
    }

    /// Pause -> play: restart the current token under the resume ramp (§4.3).
    public mutating func resume() {
        pacer.resume()
        elapsedInCurrentToken = 0
        currentDuration = nil
        if !tokens.isEmpty { isAtEnd = false }
    }

    /// Fresh-session restart of the pacer counter (current token kept).
    public mutating func restart() {
        pacer.restart()
        elapsedInCurrentToken = 0
        currentDuration = nil
        if !tokens.isEmpty { isAtEnd = false }
    }

    /// Live speed/config change (§4.3 "playback never stutters on change"):
    /// preserves the fraction of the current token already traversed and
    /// rescales its remaining time at the new rate.
    public mutating func updateRate(wpm: Int, config: PacingConfig) {
        let newWpm = Pacing.snappedWpm(wpm)
        guard newWpm != pacer.wpm || config != pacer.config else { return }
        if let duration = currentDuration, duration > 0,
           tokens.indices.contains(currentTokenIndex) {
            let fraction = elapsedInCurrentToken / duration
            let newDuration = pacer.peekWordDurationSeconds(
                for: tokens[currentTokenIndex], useLastConsumed: true, wpm: newWpm, config: config
            )
            pacer.setRate(wpm: newWpm, config: config)
            currentDuration = newDuration
            elapsedInCurrentToken = fraction * newDuration
        } else {
            pacer.setRate(wpm: newWpm, config: config)
        }
    }
}

// MARK: - SwiftUI view

struct TeleprompterView: View {
    var tokens: [Token]
    var chapterIndex: Int
    var startTokenIndex: Int
    var wpm: Int
    var fontSize: CGFloat
    /// Shared-position callback (now exact; legacy name kept for the
    /// ReaderView call site). ReaderView normalizes via RsvpCursor.
    var onPositionApprox: (BookPosition) -> Void
    /// Effective §4.3 config from ReaderView (advanced multipliers and
    /// per-book override). Nil reads the same @AppStorage smartPacing/rampIn
    /// keys ReaderView uses. Additive, defaulted so omitted call sites
    /// still compile.
    var pacingConfig: PacingConfig? = nil
    /// Optional preferred exact-position callback; when set it supersedes
    /// `onPositionApprox`. Additive/defaulted for call-site compatibility.
    var onPositionChange: ((BookPosition) -> Void)? = nil
    /// Stable book/cache identity for the cheap rebuild signature (#107):
    /// ReaderView passes "<bookID>|<tokenCacheFileName>", which changes
    /// exactly when a rebuild/OCR replaces the chapter's token stream.
    /// Additive/defaulted so existing call sites compile unchanged.
    var signatureHint: String = ""
    /// Playback consumption deltas for ReaderView's shared session counters
    /// (#114). Words are tokens left behind; seconds are tick `dt`.
    var onPlaybackConsumed: (Int, Double) -> Void = { _, _ in }
    /// Play/pause so ReaderView can open a stats segment and flush on pause
    /// the same way RSVP does (#114).
    var onPlayingChange: (Bool) -> Void = { _ in }

    @AppStorage(SettingsKeys.smartPacing) private var smartPacing = SettingsDefaults.smartPacing
    @AppStorage(SettingsKeys.rampIn) private var rampIn = SettingsDefaults.rampIn
    @Environment(\.scenePhase) private var scenePhase

    @State private var isPlaying = false
    @State private var currentTokenIndex = 0

    private var effectiveConfig: PacingConfig {
        TeleprompterPacing.resolvedConfig(
            injected: pacingConfig,
            smartPacing: smartPacing,
            rampInEnabled: rampIn
        )
    }

    private func reportPosition(token: Int) {
        let position = BookPosition(chapterIndex: chapterIndex, tokenIndex: token)
        if let onPositionChange {
            onPositionChange(position)
        } else {
            onPositionApprox(position)
        }
    }

    var body: some View {
        TeleprompterScrollView(
            tokens: tokens,
            chapterIndex: chapterIndex,
            startTokenIndex: startTokenIndex,
            wpm: wpm,
            fontSize: fontSize,
            signatureHint: signatureHint,
            pacingConfig: effectiveConfig,
            isPlaying: isPlaying,
            onTokenChange: { token in
                currentTokenIndex = token
                reportPosition(token: token)
            },
            onTogglePause: { isPlaying.toggle() },
            onPause: { isPlaying = false },
            onPlaybackConsumed: onPlaybackConsumed
        )
        .overlay(alignment: .top) {
            HStack {
                Text(isPlaying ? "▶ Teleprompter" : "❚❚ Paused — tap to play")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                Spacer()
                if !tokens.isEmpty {
                    Text("word \(currentTokenIndex + 1)").font(.caption).foregroundStyle(.secondary)
                }
                Text("\(wpm) wpm").font(.caption).foregroundStyle(.secondary)
            }
            .padding()
        }
        .onAppear {
            currentTokenIndex = tokens.isEmpty ? 0 : min(max(startTokenIndex, 0), tokens.count - 1)
            isPlaying = true
        }
        .onDisappear {
            // Do not report position here (#247): an external chapter/token
            // jump replaces this view via `.id`, and reporting this view's
            // old chapter/token would overwrite the new target. Per-token
            // and scrub reports already keep the shared position current.
            // Still flush even if already paused: mode switch / leave reader (#114).
            isPlaying = false
            onPlayingChange(false)
        }
        .onChange(of: isPlaying) { _, playing in
            onPlayingChange(playing)
        }
        .onChange(of: scenePhase) { _, phase in
            // §4.6: backgrounding pauses and the exact position is already
            // reported per-token; report once more for the fractional token.
            if phase != .active { isPlaying = false }
        }
        .onChange(of: startTokenIndex) { _, newValue in
            // External jump while on screen (ReaderView normally recreates
            // via .id, so this is belt-and-braces): adopt the exact token.
            currentTokenIndex = tokens.isEmpty ? 0 : min(max(newValue, 0), tokens.count - 1)
        }
    }
}

// MARK: - UIKit host (TextKit 1 layout for exact per-token line geometry)

/// Scroll view that reports bounds-size changes so the coordinator can
/// re-layout text and re-anchor the playhead (rotation/resize, §2).
private final class TeleprompterScrollViewUIKit: UIScrollView {
    var onLayout: ((CGSize) -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?(bounds.size)
    }
}

/// Draws laid-out glyphs directly from the coordinator's text storage so
/// token line geometry (`NSLayoutManager` line fragments) is the rendered
/// geometry — no second, possibly divergent, text system.
private final class TeleprompterTextView: UIView {
    let textStorage = NSTextStorage()
    let layoutManager = NSLayoutManager()
    let textContainer = NSTextContainer(size: .zero)
    /// Drawing origin of the text container inside this view's bounds.
    var textOrigin: CGPoint = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        let visible = CGRect(
            x: rect.minX - textOrigin.x,
            y: rect.minY - textOrigin.y,
            width: rect.width,
            height: rect.height
        )
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visible, in: textContainer)
        layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: textOrigin)
    }
}

/// Cheap rebuild signature for the teleprompter's attributed text (#107).
///
/// The previous signature hashed `ChapterTextBuilder.build(tokens:)`
/// output, so every `updateUIView` (i.e. every shared-position update,
/// per played word) rebuilt and hashed the whole chapter — O(chapter)
/// per word, O(n²) per chapter, on the main thread during playback.
/// These inputs are O(1): the chapter index, token count, font size, a
/// stable book/cache id (changes exactly when a rebuild/OCR replaces
/// the stream, since cache names are per-rebuild UUIDs), plus the first
/// and last token texts as a cheap same-count sanity check. The
/// attributed text is only rebuilt when this signature actually changes.
public enum TeleprompterSignature {
    public static func make(
        tokens: [Token],
        chapterIndex: Int,
        fontSize: CGFloat,
        stableID: String
    ) -> String {
        "\(stableID)|\(chapterIndex)|\(tokens.count)|\(fontSize)|\(tokens.first?.text ?? "")|\(tokens.last?.text ?? "")"
    }
}

private struct TeleprompterScrollView: UIViewRepresentable {
    var tokens: [Token]
    var chapterIndex: Int
    var startTokenIndex: Int
    var wpm: Int
    var fontSize: CGFloat
    var signatureHint: String = ""
    var pacingConfig: PacingConfig
    var isPlaying: Bool
    var onTokenChange: (Int) -> Void
    var onTogglePause: () -> Void
    var onPause: () -> Void
    var onPlaybackConsumed: (Int, Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> TeleprompterScrollViewUIKit {
        let scroll = TeleprompterScrollViewUIKit()
        scroll.showsVerticalScrollIndicator = false
        scroll.backgroundColor = .systemBackground
        let textView = TeleprompterTextView()
        scroll.addSubview(textView)
        scroll.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        tap.cancelsTouchesInView = false
        scroll.addGestureRecognizer(tap)
        context.coordinator.scrollView = scroll
        context.coordinator.textView = textView
        scroll.onLayout = { [weak scroll] size in
            guard let scroll else { return }
            (scroll.delegate as? Coordinator)?.layout(viewportSize: size)
        }
        apply(to: scroll, coordinator: context.coordinator)
        return scroll
    }

    static func dismantleUIView(_ scroll: TeleprompterScrollViewUIKit, coordinator: Coordinator) {
        // Stop the driver only: TeleprompterView.onDisappear reports the
        // exact playhead token (kept current per-token in @State), and
        // reporting state changes from dismantle would race SwiftUI teardown.
        coordinator.stopDriver()
    }

    func updateUIView(_ scroll: TeleprompterScrollViewUIKit, context: Context) {
        context.coordinator.parent = self
        apply(to: scroll, coordinator: context.coordinator)
    }

    private func apply(to scroll: TeleprompterScrollViewUIKit, coordinator: Coordinator) {
        // #107: cheap O(1) signature from chapter index / token count /
        // stable book-cache id / font size — the chapter text is only
        // built (and its attributed form only rebuilt) when the
        // signature actually changes, not on every word update.
        let signature = TeleprompterSignature.make(
            tokens: tokens,
            chapterIndex: chapterIndex,
            fontSize: fontSize,
            stableID: signatureHint
        )
        if coordinator.signature != signature {
            coordinator.signature = signature
            let built = ChapterTextBuilder.build(tokens: tokens)
            coordinator.built = built
            coordinator.tokenNSRanges = Self.utf16TokenRanges(for: built)
            coordinator.playback = TeleprompterPlayback(
                tokens: tokens,
                startTokenIndex: startTokenIndex,
                pacer: TeleprompterPacer(wpm: wpm, config: pacingConfig)
            )
            coordinator.lastExternalStartToken = startTokenIndex
            coordinator.lastReportedToken = nil
            coordinator.lastConsumedWords = 0
            coordinator.lastConsumedSeconds = 0
            coordinator.hasStartedPlayback = false
            rebuildAttributedText(coordinator: coordinator)
            coordinator.invalidateLayout()
            if scroll.bounds.width > 0 {
                coordinator.layout(viewportSize: scroll.bounds.size)
            }
        } else {
            // Same chapter text: adopt an external start-token jump, and
            // live rate changes, without disturbing the playhead otherwise.
            if startTokenIndex != coordinator.lastExternalStartToken {
                coordinator.lastExternalStartToken = startTokenIndex
                coordinator.playback?.seek(to: startTokenIndex)
                coordinator.anchorPlayhead(animated: false)
                coordinator.reportCurrentToken()
            }
            coordinator.playback?.updateRate(wpm: wpm, config: pacingConfig)
        }
        coordinator.isPlaying = isPlaying
        if isPlaying {
            if coordinator.wasPlaying != true, coordinator.hasStartedPlayback {
                coordinator.playback?.resume()
            }
            coordinator.hasStartedPlayback = true
            coordinator.wasPlaying = true
            coordinator.startDriver()
        } else {
            coordinator.wasPlaying = false
            coordinator.stopDriver()
            coordinator.reportCurrentToken()
        }
    }

    private func rebuildAttributedText(coordinator: Coordinator) {
        guard let textView = coordinator.textView else { return }
        let font = UIFont.systemFont(ofSize: fontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = fontSize * 0.3
        paragraph.paragraphSpacing = fontSize * 0.6
        let text = coordinator.built?.text ?? ""
        let attributed = NSMutableAttributedString(string: text)
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        if fullRange.length > 0 {
            attributed.addAttribute(.font, value: font, range: fullRange)
            attributed.addAttribute(.foregroundColor, value: UIColor.label, range: fullRange)
            attributed.addAttribute(.paragraphStyle, value: paragraph, range: fullRange)
        }
        // Italic/bold/heading runs preserved for Full Page parity (§4.2).
        if let built = coordinator.built {
            let nsText = attributed.string as NSString
            for (index, token) in tokens.enumerated() where index < built.ranges.count {
                guard coordinator.tokenNSRanges.indices.contains(index) else { continue }
                let range = coordinator.tokenNSRanges[index]
                guard range.length > 0, range.location + range.length <= nsText.length else { continue }
                if token.isItalic || token.isBold {
                    var traits: UIFontDescriptor.SymbolicTraits = []
                    if token.isBold { traits.insert(.traitBold) }
                    if token.isItalic { traits.insert(.traitItalic) }
                    if let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
                        attributed.addAttribute(.font, value: UIFont(descriptor: descriptor, size: fontSize), range: range)
                    }
                }
                if token.isHeading {
                    attributed.addAttribute(.font, value: UIFont.systemFont(ofSize: fontSize * 1.4, weight: .bold), range: range)
                }
            }
        }
        let storage = textView.textStorage
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: attributed)
        storage.endEditing()
    }

    /// Character-range -> UTF-16 range conversion per token (built ranges
    /// are Character offsets; NSLayoutManager character indexes are UTF-16).
    static func utf16TokenRanges(for built: ChapterTextBuilder.Built) -> [NSRange] {
        var charToUTF16: [Int] = []
        charToUTF16.reserveCapacity(built.text.count + 1)
        var utf16Offset = 0
        charToUTF16.append(0)
        for character in built.text {
            utf16Offset += String(character).utf16.count
            charToUTF16.append(utf16Offset)
        }
        return built.ranges.map { range in
            let location = range.lowerBound <= charToUTF16.count - 1 ? charToUTF16[range.lowerBound] : utf16Offset
            let endBound = min(range.upperBound, charToUTF16.count - 1)
            let end = charToUTF16[endBound]
            return NSRange(location: location, length: max(0, end - location))
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var parent: TeleprompterScrollView
        weak var scrollView: TeleprompterScrollViewUIKit?
        weak var textView: TeleprompterTextView?
        var built: ChapterTextBuilder.Built?
        var tokenNSRanges: [NSRange] = []
        var signature: String?
        var playback: TeleprompterPlayback?
        var tokenFlowY: [CGFloat] = []
        var isPlaying = false
        var wasPlaying: Bool?
        var hasStartedPlayback = false
        var lastExternalStartToken = 0
        var lastReportedToken: Int?
        var lastConsumedWords = 0
        var lastConsumedSeconds: Double = 0
        var viewportSize: CGSize = .zero
        var contentHeight: CGFloat = 0
        private var link: CADisplayLink?
        private var lastTime: CFTimeInterval = 0

        private let horizontalPadding: CGFloat = 20

        init(parent: TeleprompterScrollView) { self.parent = parent }

        // MARK: Layout

        func invalidateLayout() {
            lastViewportSizeForLayout = .zero
        }

        private var lastViewportSizeForLayout: CGSize = .zero

        func layout(viewportSize: CGSize) {
            guard viewportSize.width > 0, viewportSize.height > 0,
                  let scrollView, let textView, playback != nil, built != nil
            else { return }
            guard viewportSize != lastViewportSizeForLayout else { return }
            lastViewportSizeForLayout = viewportSize
            self.viewportSize = viewportSize

            let fontSize = parent.fontSize
            let font = UIFont.systemFont(ofSize: fontSize)
            let anchorY = TeleprompterSync.anchorY(viewportHeight: viewportSize.height)
            let topPadding = TeleprompterSync.topPadding(viewportHeight: viewportSize.height)
            let bottomPadding = TeleprompterSync.bottomPadding(
                viewportHeight: viewportSize.height, lineHeight: font.lineHeight
            )

            let containerWidth = max(1, viewportSize.width - 2 * horizontalPadding)
            textView.textContainer.size = CGSize(width: containerWidth, height: .greatestFiniteMagnitude)
            textView.textOrigin = CGPoint(x: horizontalPadding, y: topPadding)
            let storage = textView.textStorage
            if storage.length > 0 {
                textView.layoutManager.invalidateLayout(
                    forCharacterRange: NSRange(location: 0, length: storage.length),
                    actualCharacterRange: nil
                )
            }
            let usedRect = textView.layoutManager.usedRect(for: textView.textContainer)
            let newContentHeight = topPadding + usedRect.height + bottomPadding
            contentHeight = newContentHeight
            textView.frame = CGRect(x: 0, y: 0, width: viewportSize.width, height: newContentHeight)
            scrollView.contentSize = CGSize(width: viewportSize.width, height: newContentHeight)

            computeTokenFlowY(topPadding: topPadding, containerWidth: containerWidth)
            textView.setNeedsDisplay()
            anchorPlayhead(animated: false)
        }

        private func computeTokenFlowY(topPadding: CGFloat, containerWidth: CGFloat) {
            guard let textView, built != nil else { tokenFlowY = []; return }
            tokenFlowY = TeleprompterGlyphLayout.tokenFlowY(
                tokenNSRanges: tokenNSRanges,
                layoutManager: textView.layoutManager,
                containerWidth: containerWidth,
                topPadding: topPadding
            )
        }

        /// Places the current playhead token exactly at the anchor. Used on
        /// entry, external jumps, resize, and font changes — preserving the
        /// exact token across all of them (§2/§6).
        func anchorPlayhead(animated: Bool) {
            guard let scrollView, let playback, viewportSize.height > 0, !tokenFlowY.isEmpty else { return }
            let offsetY = TeleprompterSync.offsetY(
                forPlayhead: playback.playhead,
                tokenFlowY: tokenFlowY,
                viewportHeight: viewportSize.height,
                contentHeight: contentHeight
            )
            scrollView.setContentOffset(CGPoint(x: 0, y: offsetY), animated: animated)
        }

        // MARK: Driver

        func startDriver() {
            guard link == nil else { return }
            lastTime = CACurrentMediaTime()
            let displayLink = CADisplayLink(target: self, selector: #selector(tick))
            displayLink.add(to: .main, forMode: .common)
            link = displayLink
        }

        func stopDriver() {
            link?.invalidate()
            link = nil
        }

        @objc func tick() {
            guard isPlaying, let scrollView, var playback = self.playback,
                  !tokenFlowY.isEmpty, viewportSize.height > 0
            else { return }
            let now = CACurrentMediaTime()
            let dt = lastTime == 0 ? 0 : min(0.05, max(0, now - lastTime))
            lastTime = now
            if dt == 0 { return }
            let landed = playback.advance(bySeconds: dt)
            self.playback = playback
            let offsetY = TeleprompterSync.offsetY(
                forPlayhead: playback.playhead,
                tokenFlowY: tokenFlowY,
                viewportHeight: viewportSize.height,
                contentHeight: contentHeight
            )
            scrollView.contentOffset = CGPoint(x: 0, y: offsetY)
            if let landed { report(token: landed) }
            reportPlaybackConsumption(playback)
            if playback.isAtEnd {
                stopDriver()
                report(token: playback.currentTokenIndex)
                parent.onPause()
            }
        }

        @objc func handleTap() {
            guard let scrollView, !scrollView.isDragging else { return }
            reportCurrentToken()
            parent.onTogglePause()
        }

        // MARK: Position reporting / scrubbing

        func report(token: Int) {
            guard lastReportedToken != token else { return }
            lastReportedToken = token
            parent.onTokenChange(token)
        }

        func reportCurrentToken() {
            guard let playback else { return }
            report(token: playback.currentTokenIndex)
        }

        /// Forwards playback-only consumption deltas to ReaderView (#114).
        /// Seek/scrub never advances `consumedWords`/`consumedSeconds`.
        private func reportPlaybackConsumption(_ playback: TeleprompterPlayback) {
            let words = playback.consumedWords - lastConsumedWords
            let seconds = playback.consumedSeconds - lastConsumedSeconds
            guard words > 0 || seconds > 0 else { return }
            lastConsumedWords = playback.consumedWords
            lastConsumedSeconds = playback.consumedSeconds
            parent.onPlaybackConsumed(words, seconds)
        }

        private func finishScrub() {
            guard let scrollView, playback != nil, !tokenFlowY.isEmpty, viewportSize.height > 0 else { return }
            let anchorContentY = scrollView.contentOffset.y
                + TeleprompterSync.anchorY(viewportHeight: viewportSize.height)
            guard let token = TeleprompterSync.tokenIndex(atAnchorContentY: anchorContentY, tokenFlowY: tokenFlowY) else { return }
            playback?.seek(to: token)
            report(token: token)
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            // Manual scrub takes over: pause auto-scroll (§6 scrub updates
            // the shared position when the drag settles).
            if isPlaying { parent.onPause() }
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { finishScrub() }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            finishScrub()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            // Playback/programmatic offsets are derived from the playhead;
            // only end-of-drag/end-of-deceleration derive a token (above),
            // so user scrolling never fights the reported position.
        }
    }
}
