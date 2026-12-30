import CoreText
import Foundation
import os
import QuartzCore
import RsvpEngine
import SwiftUI
import UIKit

// RSVP strip (SPEC §4.1, §4.4, §15): UIViewRepresentable -> UIView +
// CADisplayLink driver + CALayer tree. Words are pre-shaped CTLines cached
// per (text, size, style); the playback loop only re-parents cached layers
// and buffers the next N frames ahead (§14: no text shaping during playback).
// Decision record in PROFILING.md: CA unless profiling demands Metal (§15).

#if DEBUG
private let rsvpSignposter = OSSignposter(subsystem: "com.willcraig.QuickReader", category: "RsvpStrip")
#endif

public struct RsvpStripStyle: Equatable, Sendable {
    public var fontSize: CGFloat
    /// Strip font choice (§10/§11 "strip font"); "SF Pro" = system semibold.
    public var fontName: String
    public var orpColorHex: String // "" = no color (theme text color)
    public var orpBold: Bool
    public var orpUnderline: Bool
    public var trailLength: Int
    public var textColorHex: String
    /// Strip theme background (§10); default OLED Black.
    public var backgroundHex: String

    public init(fontSize: CGFloat = 40, fontName: String = "SF Pro", orpColorHex: String = "#FF6B60", orpBold: Bool = false,
                orpUnderline: Bool = false, trailLength: Int = 4, textColorHex: String = "#E8E8E8", backgroundHex: String = "#000000") {
        self.fontSize = fontSize; self.fontName = fontName; self.orpColorHex = orpColorHex
        self.orpBold = orpBold; self.orpUnderline = orpUnderline
        self.trailLength = trailLength; self.textColorHex = textColorHex
        self.backgroundHex = backgroundHex
    }
}

/// Named face lookup with a bold variant when a heavy weight is asked
/// for (heading measurement at §10 must use the same bold face the
/// renderer draws); falls back to a symbolic-trait bold, then nil.
private func qrNamedFont(_ candidates: [String], bold: Bool, size: CGFloat) -> UIFont? {
    for candidate in candidates where candidate.lowercased().contains("bold") == bold {
        if let font = UIFont(name: candidate, size: size) { return font }
    }
    for candidate in candidates {
        guard let font = UIFont(name: candidate, size: size) else { continue }
        guard bold, let descriptor = font.fontDescriptor.withSymbolicTraits(.traitBold) else { return font }
        return UIFont(descriptor: descriptor, size: size)
    }
    return nil
}

/// Resolves a Settings font name (§10) to a UIFont, falling back to the
/// system font when the named face is unavailable (e.g. OpenDyslexic
/// when the user hasn't imported a copy — #30; nothing is bundled or
/// downloaded). Imported fonts arrive by their PostScript name (the
/// default case), registered process-wide by `ImportedFontStore`.
/// Shared by the strip and Full Page measurement/rendering (#35/#30).
func qrFont(name: String, size: CGFloat, weight: UIFont.Weight = .regular) -> UIFont {
    let bold = weight >= .semibold
    switch name {
    case "SF Pro", "":
        return UIFont.systemFont(ofSize: size, weight: weight)
    case "New York":
        return qrNamedFont(["NewYork-Regular", "NewYork-Bold"], bold: bold, size: size)
            ?? UIFont.systemFont(ofSize: size, weight: weight)
    case "Charter":
        // §10 "Charter-like system serif": Charter where the OS ships it,
        // New York as the serif fallback so the choice still differs
        // visibly from SF Pro.
        return qrNamedFont(["Charter", "Charter-Bold", "NewYork-Regular", "NewYork-Bold"], bold: bold, size: size)
            ?? UIFont.systemFont(ofSize: size, weight: weight)
    case "Georgia":
        return qrNamedFont(["Georgia", "Georgia-Bold"], bold: bold, size: size)
            ?? UIFont.systemFont(ofSize: size, weight: weight)
    case "Monospaced":
        return UIFont.monospacedSystemFont(ofSize: size, weight: weight)
    case "OpenDyslexic":
        return qrNamedFont(["OpenDyslexic", "OpenDyslexic-Regular", "OpenDyslexic-Bold"], bold: bold, size: size)
            ?? UIFont.systemFont(ofSize: size, weight: weight)
    default: // imported font PostScript name, or anything unknown
        return qrNamedFont([name], bold: bold, size: size)
            ?? UIFont.systemFont(ofSize: size, weight: weight)
    }
}

func uiColor(hex: String, fallback: UIColor) -> UIColor {
    let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
    guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else { return fallback }
    return UIColor(
        red: CGFloat((value >> 16) & 0xFF) / 255,
        green: CGFloat((value >> 8) & 0xFF) / 255,
        blue: CGFloat(value & 0xFF) / 255, alpha: 1
    )
}

// === BEGIN table-card decision (#20 remainder, SPEC §5) — delimited hunk ===
/// Pure decision logic for the RSVP "Table — view" card (§5: tables are
/// skipped in RSVP with a tappable card; cell text never enters the token
/// stream — #58). A marker's `tokenIndex` is the insertion point: playback
/// at that token dwells on the card *before* showing the word, so no real
/// word is consumed by the card and advance never double-skips.
public enum RsvpTableCardPolicy {
    /// Marker whose insertion point is exactly `position`, if any.
    /// Chapter-end markers (`tokenIndex == chapterTokenCount`) never match
    /// here — cursor normalization clamps positions to the last token;
    /// see ``endOfChapterMarker(at:chapterTokenCount:in:)``.
    public static func marker(at position: BookPosition, in markers: [TokenCacheFile.TableMarker]) -> TokenCacheFile.TableMarker? {
        markers.first { $0.chapterIndex == position.chapterIndex && $0.tokenIndex == position.tokenIndex }
    }

    /// Marker inserted at the very end of `position`'s chapter: playback
    /// reaches it when the last token's frame elapses (position is the
    /// chapter's last token, marker sits at `chapterTokenCount`).
    public static func endOfChapterMarker(at position: BookPosition, chapterTokenCount: Int, in markers: [TokenCacheFile.TableMarker]) -> TokenCacheFile.TableMarker? {
        guard chapterTokenCount > 0, position.tokenIndex == chapterTokenCount - 1 else { return nil }
        return markers.first { $0.chapterIndex == position.chapterIndex && $0.tokenIndex >= chapterTokenCount }
    }

    /// Stable per-arrival identity so the strip dwells once per arrival at
    /// an insertion, and re-dwells after the reader leaves and returns.
    public static func cardID(for marker: TokenCacheFile.TableMarker) -> String {
        "\(marker.chapterIndex):\(marker.tokenIndex):\(marker.caption ?? "")"
    }
}
// === END table-card decision (#20 remainder) ===

// MARK: - Prepared (pre-shaped) word

/// One pre-shaped word: an attributed string measured once via CTLine
/// (total width + ORP offset/width), rendered by a cached CATextLayer.
/// Measuring/shaping happens in `WordShaper` (cache-warm time), never in
/// the playback tick (§14).
struct ShapedWord {
    var attributed: NSAttributedString
    /// Glyphs rasterized once at shaping time. The strip displays this
    /// bitmap (layer.contents) instead of a CATextLayer string: mutating
    /// a live CATextLayer's string+bounds per word composites stale
    /// rasters against new frames (visible ghost/torn words during
    /// playback), while swapping an immutable bitmap is atomic.
    var image: CGImage
    var preWidth: CGFloat
    var orpWidth: CGFloat
    var totalWidth: CGFloat
    var height: CGFloat
}

enum WordShaper {
    static func shape(text: String, font: UIFont, orpCharIndex: Int, orpColor: UIColor, textColor: UIColor, orpBold: Bool, orpUnderline: Bool, contentsScale: CGFloat = 1) -> ShapedWord {
        let attributed = NSMutableAttributedString(string: text)
        let full = NSRange(location: 0, length: (text as NSString).length)
        attributed.addAttribute(.font, value: font, range: full)
        attributed.addAttribute(.foregroundColor, value: textColor, range: full)
        let chars = Array(text)
        var pre: CGFloat = 0
        var orpW: CGFloat = 0
        var orpNSStart = 0
        var orpNSLength = 0
        if chars.indices.contains(orpCharIndex) {
            orpNSStart = (String(chars[0..<orpCharIndex]) as NSString).length
            orpNSLength = (String(chars[orpCharIndex]) as NSString).length
            let orpRange = NSRange(location: orpNSStart, length: orpNSLength)
            var orpFont = font
            if orpBold, let d = font.fontDescriptor.withSymbolicTraits(.traitBold) {
                orpFont = UIFont(descriptor: d, size: font.pointSize)
            }
            attributed.addAttribute(.font, value: orpFont, range: orpRange)
            attributed.addAttribute(.foregroundColor, value: orpColor, range: orpRange)
            if orpUnderline { attributed.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: orpRange) }
        }
        // One line serves both the ORP offsets and the typographic
        // bounds (shaping is the expensive part; never do it twice).
        let line = CTLineCreateWithAttributedString(attributed as CFAttributedString)
        if chars.indices.contains(orpCharIndex) {
            var startX: CGFloat = 0
            _ = CTLineGetOffsetForStringIndex(line, orpNSStart, &startX)
            var endX: CGFloat = 0
            _ = CTLineGetOffsetForStringIndex(line, orpNSStart + orpNSLength, &endX)
            pre = startX
            // Bold ORP can change advance; endX-startX covers it. If the line
            // merged runs the offsets still reflect real glyph positions.
            orpW = max(0, endX - startX)
        }
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let height = ascent + descent + leading
        return ShapedWord(
            attributed: attributed,
            image: Self.render(line: line, width: CGFloat(width), height: height,
                               descent: descent, leading: leading, contentsScale: contentsScale),
            preWidth: pre, orpWidth: orpW,
            totalWidth: CGFloat(width), height: height)
    }

    /// Rasterizes one shaped line into a bitmap at the display scale
    /// (top-left origin, baseline inset by descent+leading so the
    /// bitmap matches the metrics layout positions by).
    /// #90: never traps when rasterization fails (e.g. `makeImage()`
    /// returning nil under memory pressure) — falls back to a
    /// transparent image at the word's pixel size so layout stays
    /// sane and the word simply draws blank for that frame.
    static func render(line: CTLine, width: CGFloat, height: CGFloat, descent: CGFloat, leading: CGFloat, contentsScale: CGFloat) -> CGImage {
        let scale = max(contentsScale, 1)
        let pixelWidth = max(1, Int((width * scale).rounded(.up)))
        let pixelHeight = max(1, Int((height * scale).rounded(.up)))
        guard let context = CGContext(
            data: nil, width: pixelWidth, height: pixelHeight,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else {
            return transparentImage(width: 1, height: 1)
        }
        context.scaleBy(x: scale, y: scale)
        // Default y-up context: baseline sits descent+leading above
        // the bottom edge, ascent rises toward the top (leading last).
        context.translateBy(x: 0, y: descent + leading)
        CTLineDraw(line, context)
        return context.makeImage() ?? transparentImage(width: pixelWidth, height: pixelHeight)
    }

    /// Transparent bitmap fallback for a failed word raster (#90).
    /// Tries the requested size, then 1×1, then a UIKit renderer; a
    /// 1×1 allocation failing after all three means the process is
    /// being jetsammed regardless — CGImage has no non-failable
    /// constructor, so that unreachable bottom traps with a message
    /// instead of a bare force-unwrap.
    private static func transparentImage(width: Int, height: Int) -> CGImage {
        let w = max(1, width), h = max(1, height)
        if let context = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
           let image = context.makeImage() {
            return image
        }
        if w != 1 || h != 1,
           let context = CGContext(
               data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
               space: CGColorSpaceCreateDeviceRGB(),
               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
           let image = context.makeImage() {
            return image
        }
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
        if let image = rendered.cgImage {
            return image
        }
        preconditionFailure("RsvpStripView: could not allocate a transparent fallback image (#90)")
    }
}

// MARK: - Strip UIView

final class RsvpStripUIView: UIView {
    // Inputs (set from SwiftUI update)
    var style = RsvpStripStyle()
    var currentText: String = ""
    var currentORPIndex: Int = -1 // -1 = derive from text; chunk mode passes middle-word anchor
    var previousTexts: [String] = []
    var nextTexts: [String] = []
    /// Parallel to `nextTexts`: that trail word begins a new
    /// sentence/paragraph → wider gap before it in the trail.
    var nextSentenceGaps: [Bool] = []
    var chapterTitle: String?
    var isPlaying: Bool = false
    var frameDurationSeconds: Double = 60.0 / 450
    /// Blank (word-hidden) tail of the current frame (§4.3 2026-12
    /// revision): sentence/paragraph-end frames hide the word for this
    /// long before the advance, so the punctuation pause reads as a beat
    /// instead of a frozen word. 0 = no blank tail.
    var blankTailSeconds: Double = 0
    var titleCardDurationSeconds: Double = 1.2
    var showsTitleCard: Bool = false
    // [a11y #36] Reduce Motion (SPEC §12): static trail, shortened title
    // cards, no fade animations. Set from SwiftUI's
    // accessibilityReduceMotion environment; default off.
    var reduceMotionEnabled: Bool = false

    // Callbacks into SwiftUI (controls map §4.4)
    var onAdvance: (() -> Void)?
    var onTapPlayPause: (() -> Void)?
    var onDoubleTap: (() -> Void)?
    var onLongPressPeek: (() -> Void)?
    var onSpeedSwipe: ((Bool) -> Void)? // true = up/faster, false = down/slower
    var onEdgeTap: ((Bool) -> Void)?    // true = left/rewind, false = right/forward
    var onPinchFont: ((CGFloat) -> Void)?
    var onShowControls: (() -> Void)?
    var onPrepareAhead: (() -> [String])?
    // === BEGIN table-card (#20 remainder) — delimited hunk ===
    /// Non-nil while the current frame sits at a table insertion point:
    /// the table's caption ("" when it has none) for the card subtitle.
    var tableCardCaption: String?
    /// Identity of the current card (`RsvpTableCardPolicy.cardID`); the
    /// dwell fires once per arrival at an identity.
    var tableCardID: String = ""
    var onTableCardTap: (() -> Void)?
    // === END table-card (#20 remainder) ===

    // Layer tree. Word/trail text layers are pooled and reused every
    // frame (created once, re-stringed per word): allocating fresh
    // CATextLayers per word — the old behaviour — churned memory and
    // forced re-rasterization in the playback path.
    private let wordLayer = CALayer()
    private let titleLayer = CATextLayer()
    private var currentWordLayer: CALayer?
    private var nextTrailLayers: [CALayer] = []
    private var prevTrailLayers: [CALayer] = []
    private let tickTop = CAShapeLayer()
    private let tickBottom = CAShapeLayer()

    private var displayLink: CADisplayLink?
    private var deadline: CFTimeInterval = 0
    private var titleDeadline: CFTimeInterval = 0
    private var titleVisible = false
    private var playbackStartedAt: CFTimeInterval = 0
    private var ticksFaded = false
    private var lastFrameID = ""
    /// True while the current frame is in its blank tail (word hidden for
    /// the punctuation beat). Reset on advance and on pause.
    private var blankActive = false


    // === BEGIN table-card (#20 remainder) — delimited hunk ===
    private let tableCardBackground = CAShapeLayer()
    private let tableTitleLayer = CATextLayer()
    private let tableCaptionLayer = CATextLayer()
    private var tableVisible = false
    /// True while the last layout showed the card, so its accessibility
    /// override is handed back to the strip exactly once (#105).
    private var tableCardAccessibilityActive = false
    private var tableDeadline: CFTimeInterval = 0
    private var consumedTableCardID: String?
    // === END table-card (#20 remainder) ===

    private struct CacheKey: Hashable {
        // orpCharIndex is the effective ORP index (#104); -1 for non-ORP
        // trail shaping. ORP indices are >= 0, so the sentinel never collides.
        var text: String; var size: CGFloat; var fontName: String; var hex: String; var bold: Bool; var underline: Bool; var isORP: Bool; var orpCharIndex: Int; var contentsScale: CGFloat
    }
    private var cache: [CacheKey: ShapedWord] = [:]
    private var lastCacheSignature = ""
    private var driverDeadlineValid = false
    private var lastFrameDurationSeconds: Double = 0
    private var tickCacheKey = ""

    /// Cache identity: shaped words are only valid for one style, so a
    /// signature change (font/size/colors) is the only full clear.
    private var cacheSignature: String {
        "\(style.fontName)|\(style.fontSize)|\(style.orpColorHex)|\(style.textColorHex)|\(style.orpBold)|\(style.orpUnderline)"
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        layer.addSublayer(tickTop); layer.addSublayer(tickBottom)
        layer.addSublayer(wordLayer)
        titleLayer.alignmentMode = .center
        titleLayer.isHidden = true
        layer.addSublayer(titleLayer)
        // === BEGIN table-card (#20 remainder) — delimited hunk ===
        tableTitleLayer.alignmentMode = .center
        tableTitleLayer.isHidden = true
        tableCaptionLayer.alignmentMode = .center
        tableCaptionLayer.isHidden = true
        tableCardBackground.isHidden = true
        layer.addSublayer(tableCardBackground)
        layer.addSublayer(tableTitleLayer)
        layer.addSublayer(tableCaptionLayer)
        // === END table-card (#20 remainder) ===
        setupGestures()
        // [a11y #36] One VoiceOver element for the strip (§12: RSVP
        // announces via Peek — the word is the label; no fake TTS of the
        // stream). Activate = play/pause; custom actions mirror the
        // gestures (§4.4). Label/hint/actions refresh in applyFrame().
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityHint = "RSVP. Activate to play or pause. Use custom actions for Peek, 10-word jumps, speed, and opening in Full Page."
    }

    override func accessibilityActivate() -> Bool {
        onTapPlayPause?()
        return true
    }

    /// [a11y #36] Refreshes the strip's VoiceOver label + custom actions.
    private func refreshAccessibility() {
        accessibilityLabel = titleVisible
            ? (chapterTitle?.isEmpty == false ? chapterTitle : currentText)
            : currentText
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Peek sentence") { [weak self] _ in
                self?.onLongPressPeek?(); return true
            },
            UIAccessibilityCustomAction(name: "Back 10 words") { [weak self] _ in
                self?.onEdgeTap?(true); return true
            },
            UIAccessibilityCustomAction(name: "Forward 10 words") { [weak self] _ in
                self?.onEdgeTap?(false); return true
            },
            UIAccessibilityCustomAction(name: "Faster") { [weak self] _ in
                self?.onSpeedSwipe?(true); return true
            },
            UIAccessibilityCustomAction(name: "Slower") { [weak self] _ in
                self?.onSpeedSwipe?(false); return true
            },
            UIAccessibilityCustomAction(name: "Open in Full Page") { [weak self] _ in
                self?.onDoubleTap?(); return true
            },
        ]
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    // MARK: Lifecycle / layout

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutLayers()
    }

    func startDriver() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }
    func stopDriver() { displayLink?.invalidate(); displayLink = nil }

    @objc private func tick() {
        guard isPlaying else { return }
        let now = CACurrentMediaTime()
        if !ticksFaded, now - playbackStartedAt > 3.0 {
            ticksFaded = true
            CATransaction.begin(); CATransaction.setAnimationDuration(reduceMotionEnabled ? 0 : 0.6) // [a11y #36] no fade under Reduce Motion
            tickTop.opacity = 0.15; tickBottom.opacity = 0.15
            CATransaction.commit()
        }
        if titleVisible {
            if now >= titleDeadline {
                titleVisible = false
                titleLayer.isHidden = true
                // === BEGIN table-card (#20 remainder) — delimited hunk ===
                // A table card queued behind the title card (insertion at
                // token 0) gets its own full hold, not the title's residue.
                if tableVisible { tableDeadline = now + titleCardDurationSeconds }
                // === END table-card (#20 remainder) ===
                deadline = now + frameDurationSeconds
                layoutLayers()
            }
            return
        }
        // === BEGIN table-card (#20 remainder) — delimited hunk ===
        if tableVisible {
            if now >= tableDeadline {
                tableVisible = false
                consumedTableCardID = tableCardID
                tableTitleLayer.isHidden = true
                tableCaptionLayer.isHidden = true
                tableCardBackground.isHidden = true
                deadline = now + frameDurationSeconds
                layoutLayers()
            }
            return
        }
        // === END table-card (#20 remainder) ===
        // Blank tail (§4.3 2026-12 revision): in the last `blankTailSeconds`
        // of a sentence-/paragraph-end frame the word (and upcoming trail)
        // hides, so the punctuation pause reads as a beat. Skipped under
        // Reduce Motion (§12: no flashing — the extra time stays as dwell)
        // and never allowed to swallow the whole frame.
        if blankTailSeconds > 0, !blankActive, !reduceMotionEnabled,
           blankTailSeconds < frameDurationSeconds,
           now >= deadline - blankTailSeconds {
            blankActive = true
            hideForBlankTail()
        }
        if now >= deadline {
            blankActive = false
            #if DEBUG
            let signpostID = rsvpSignposter.makeSignpostID()
            let state = rsvpSignposter.beginInterval("RsvpFrame", id: signpostID)
            #endif
            onAdvance?()
            #if DEBUG
            rsvpSignposter.endInterval("RsvpFrame", state)
            #endif
            // Anchor the cadence to the deadline itself, not to when
            // SwiftUI happened to re-render: += keeps long-run tempo
            // exact, and a stall skips missed time instead of bursting
            // through words to catch up.
            deadline += frameDurationSeconds
            if deadline <= now { deadline = now + frameDurationSeconds }
        }
    }

    /// Hides the current word and the upcoming trail for a blank tail.
    /// The previous-words trail stays (faint, fading) so the eye keeps a
    /// sliver of just-read context through the beat.
    private func hideForBlankTail() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        currentWordLayer?.isHidden = true
        nextTrailLayers.forEach { $0.isHidden = true }
        CATransaction.commit()
    }

    /// Called from SwiftUI whenever the frame/config changes.
    func applyFrame() {
        // The shape cache survives word changes — trail words shaped
        // ahead become the current word next frame, which is the whole
        // point of pre-shaping. (This used to clear the cache on every
        // frame, forcing CTLine shaping of every word on the playback
        // path: the visible jank.) Clear only on style change, and
        // bound the cache so a long session can't grow it forever.
        let signature = cacheSignature
        if signature != lastCacheSignature {
            cache.removeAll(keepingCapacity: true)
            lastCacheSignature = signature
        }
        if cache.count > 2048 { cache.removeAll(keepingCapacity: true) }
        if showsTitleCard, let chapterTitle, !chapterTitle.isEmpty {
            titleVisible = true
            // [a11y #36] §12: title cards shorten under Reduce Motion.
            titleDeadline = CACurrentMediaTime()
                + ORPGeometry.effectiveTitleCardDuration(titleCardDurationSeconds, reduceMotion: reduceMotionEnabled)
            titleLayer.isHidden = false
        } else if !titleVisible {
            titleLayer.isHidden = true
        }
        // === BEGIN table-card (#20 remainder) — delimited hunk ===
        if tableCardCaption != nil {
            if consumedTableCardID != tableCardID {
                tableVisible = true
                // Hold mirrors the chapter title card (§4.1 / §11 setting,
                // `titleCardDurationSeconds`); no separate setting — flagged
                // in the #20 PR as the duration choice.
                tableDeadline = CACurrentMediaTime() + titleCardDurationSeconds
            }
        } else {
            // Reader left the insertion point: re-arm the dwell for a
            // later arrival at the same table.
            tableVisible = false
            consumedTableCardID = nil
        }
        // === END table-card (#20 remainder) ===
        if isPlaying, playbackStartedAt == 0 { playbackStartedAt = CACurrentMediaTime() }
        if !isPlaying {
            playbackStartedAt = 0; ticksFaded = false; tickTop.opacity = 0.7; tickBottom.opacity = 0.7
            driverDeadlineValid = false
            // A pause during a blank tail must not leave the word hidden.
            blankActive = false
        }
        // tick() advances the deadline (+= duration); resetting it here
        // on every word change made cadence depend on render timing.
        // Reset only on play-start or when the duration itself changed.
        if isPlaying, !driverDeadlineValid || frameDurationSeconds != lastFrameDurationSeconds {
            deadline = CACurrentMediaTime() + frameDurationSeconds
            driverDeadlineValid = true
        }
        lastFrameDurationSeconds = frameDurationSeconds
        // Buffer next N frames (§14): shape ahead outside the playback moment.
        if let ahead = onPrepareAhead {
            for text in ahead() { _ = shaped(text: text, isORP: false) }
        }
        refreshAccessibility() // [a11y #36]
        setNeedsLayout()
        layoutLayers()
    }

    private func font(scale: CGFloat = 1) -> UIFont {
        qrFont(name: style.fontName, size: style.fontSize * scale, weight: .semibold)
    }

    // Internal (not private) so QuickReaderTests can pin the cache behavior (#104).
    func shaped(text: String, isORP: Bool, scale: CGFloat = 1) -> ShapedWord {
        // Bucket to 0.5pt: fit-scaled long words would otherwise mint
        // one cache entry per exact fit factor.
        let requestedSize = font(scale: scale).pointSize
        let size = (requestedSize * 2).rounded() / 2
        let contentsScale = window?.screen.scale ?? UIScreen.main.scale
        let orpCharIndex = isORP ? (currentORPIndex >= 0 ? currentORPIndex : ORP.orpIndex(for: text)) : -1
        let key = CacheKey(text: text, size: size, fontName: style.fontName, hex: style.orpColorHex, bold: style.orpBold, underline: style.orpUnderline, isORP: isORP, orpCharIndex: orpCharIndex, contentsScale: contentsScale)
        if let cached = cache[key] { return cached }
        let orpColor = style.orpColorHex.isEmpty ? uiColor(hex: style.textColorHex, fallback: .white) : uiColor(hex: style.orpColorHex, fallback: .systemRed)
        let word = WordShaper.shape(
            text: text, font: qrFont(name: style.fontName, size: size, weight: .semibold),
            orpCharIndex: orpCharIndex,
            orpColor: orpColor,
            textColor: uiColor(hex: style.textColorHex, fallback: .white),
            orpBold: style.orpBold, orpUnderline: style.orpUnderline, contentsScale: contentsScale
        )
        cache[key] = word
        return word
    }

    private func pooledLayer(_ pool: inout [CALayer], index: Int) -> CALayer {
        while pool.count <= index {
            let layer = CALayer()
            wordLayer.addSublayer(layer)
            pool.append(layer)
        }
        return pool[index]
    }

    private func pooledCurrent() -> CALayer {
        if let currentWordLayer { return currentWordLayer }
        let layer = CALayer()
        wordLayer.addSublayer(layer)
        currentWordLayer = layer
        return layer
    }

    private func configure(_ layer: CALayer, with word: ShapedWord, screenScale: CGFloat) {
        // Immutable pre-rendered bitmap: swapping contents is atomic,
        // unlike CATextLayer string mutation (stale-raster tearing).
        layer.contents = word.image
        layer.contentsScale = screenScale
        layer.bounds = CGRect(x: 0, y: 0, width: word.totalWidth, height: word.height)
        layer.opacity = 1
        layer.transform = CATransform3DIdentity
    }

    private func layoutLayers() {
        // Pooled layers mutate position/bounds/contents every word.
        // Without this, Core Animation implicitly ANIMATES those
        // changes (~0.25s crossfade/slide), so at playback speed the
        // previous word is always still ghosting under the new one.
        // Word swaps must be atomic: disable implicit actions here.
        // (The tick-fade in tick() uses its own explicit transaction.)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let width = bounds.width, height = bounds.height
        guard width > 0, height > 0 else { return }
        wordLayer.frame = CGRect(origin: .zero, size: bounds.size)
        let screenScale = window?.screen.scale ?? UIScreen.main.scale
        let anchorX = ORPGeometry.pixelSnapped(ORPGeometry.anchorX(width: width), scale: screenScale)
        // Focal ticks (§4.1)
        let tickLen: CGFloat = 10
        func tickPath(centerY: CGFloat) -> CGPath {
            let path = CGMutablePath()
            path.move(to: CGPoint(x: anchorX, y: centerY - tickLen/2))
            path.addLine(to: CGPoint(x: anchorX, y: centerY + tickLen/2))
            return path
        }
        let tickKey = "\(width)x\(height)@\(anchorX)"
        if tickKey != tickCacheKey {
            tickCacheKey = tickKey
            tickTop.path = tickPath(centerY: height * 0.28)
            tickBottom.path = tickPath(centerY: height * 0.72)
        }
        let themeTextColor = uiColor(hex: style.textColorHex, fallback: .white)
        for tick in [tickTop, tickBottom] {
            tick.strokeColor = themeTextColor.withAlphaComponent(0.7).cgColor
            tick.lineWidth = 1.5
            if !isPlaying { tick.opacity = 0.7 }
        }
        // Title card
        titleLayer.frame = bounds.insetBy(dx: 16, dy: 0)
        titleLayer.string = chapterTitle
        titleLayer.font = qrFont(name: style.fontName, size: max(20, style.fontSize * 0.7), weight: .semibold)
        titleLayer.foregroundColor = themeTextColor.cgColor
        titleLayer.alignmentMode = .center
        // === BEGIN table-card (#20 remainder) — delimited hunk ===
        layoutTableCard(width: width, height: height, centerY: height / 2, textColor: themeTextColor)
        // === END table-card (#20 remainder) ===
        let centerY = ORPGeometry.pixelSnapped(height / 2, scale: screenScale)
        guard !titleVisible, !tableVisible, !currentText.isEmpty else {
            currentWordLayer?.isHidden = true
            nextTrailLayers.forEach { $0.isHidden = true }
            prevTrailLayers.forEach { $0.isHidden = true }
            return
        }

        // Fit long words by shaping at a smaller font size — the same
        // glyph raster at that size — never by scaling a rendered
        // bitmap (the old affine transform is what made long words
        // blurry). Positions are snapped to the pixel grid so the
        // compositor never resamples glyphs at a fractional offset.
        let available = max(60, width - 24)
        var word = shaped(text: currentText, isORP: true)
        let fit = ORPGeometry.fitScale(wordWidth: word.totalWidth, availableWidth: available)
        if fit < 1 {
            word = shaped(text: currentText, isORP: true, scale: fit)
        }
        let originX = ORPGeometry.pixelSnapped(
            ORPGeometry.wordOriginX(anchorX: anchorX, preORPWidth: word.preWidth, orpWidth: word.orpWidth),
            scale: screenScale)
        let current = pooledCurrent()
        configure(current, with: word, screenScale: screenScale)
        current.anchorPoint = CGPoint(x: 0, y: 0.5)
        current.position = CGPoint(x: originX, y: centerY)
        current.isHidden = false

        // Next-word trail to the right (§4.1). A trail word that begins a
        // new sentence/paragraph gets a wider gap before it — a quiet parse
        // cue that the flash pace would otherwise erase.
        let trailCount = min(ORPGeometry.effectiveTrailCount(setting: style.trailLength, width: width), nextTexts.count)
        func trailGap(before index: Int) -> CGFloat {
            nextSentenceGaps.indices.contains(index) && nextSentenceGaps[index] ? 32 : 14
        }
        var x = originX + word.totalWidth + max(18, trailGap(before: 0))
        var nextVisibleCount = 0
        for index in 0..<trailCount {
            // [a11y #36] §12: static trail (no fading/shrink) under Reduce Motion.
            let s = ORPGeometry.trailScale(index: index, reduceMotion: reduceMotionEnabled)
            let tw = shaped(text: nextTexts[index], isORP: false, scale: s)
            if x + tw.totalWidth > width - 8 { break }
            let layer = pooledLayer(&nextTrailLayers, index: index)
            configure(layer, with: tw, screenScale: screenScale)
            layer.opacity = Float(ORPGeometry.nextTrailOpacity(index: index, reduceMotion: reduceMotionEnabled))
            layer.anchorPoint = CGPoint(x: 0, y: 0.5)
            layer.position = CGPoint(x: ORPGeometry.pixelSnapped(x, scale: screenScale), y: centerY)
            layer.isHidden = false
            nextVisibleCount = index + 1
            x += tw.totalWidth + trailGap(before: index + 1)
        }
        for layer in nextTrailLayers.dropFirst(nextVisibleCount) { layer.isHidden = true }

        // A mid-blank relayout (settings change, chrome toggle) must not
        // resurrect the word early: the beat owns the rest of the frame.
        if blankActive, isPlaying {
            current.isHidden = true
            nextTrailLayers.forEach { $0.isHidden = true }
        }

        // Previous words fading left (§4.1: prev 2)
        var px = originX - 18
        var prevVisibleCount = 0
        for index in 0..<min(2, previousTexts.count) {
            let s = ORPGeometry.trailScale(index: index + 1, reduceMotion: reduceMotionEnabled) // [a11y #36]
            let tw = shaped(text: previousTexts[index], isORP: false, scale: s)
            if px - tw.totalWidth < 8 { break }
            let layer = pooledLayer(&prevTrailLayers, index: index)
            configure(layer, with: tw, screenScale: screenScale)
            layer.opacity = Float(ORPGeometry.prevTrailOpacity(index: index, reduceMotion: reduceMotionEnabled)) // [a11y #36]
            layer.anchorPoint = CGPoint(x: 1, y: 0.5)
            layer.position = CGPoint(x: ORPGeometry.pixelSnapped(px, scale: screenScale), y: centerY)
            layer.isHidden = false
            prevVisibleCount = index + 1
            px -= tw.totalWidth + 14
        }
        for layer in prevTrailLayers.dropFirst(prevVisibleCount) { layer.isHidden = true }
    }

    // === BEGIN table-card (#20 remainder) — layout helper (delimited) ===
    /// Positions the tappable "Table — view" card (§5) centered in the
    /// strip while `tableVisible`; hidden behind a chapter title card so
    /// the two never overlap (token-0 insertion + chapter change).
    private func layoutTableCard(width: CGFloat, height: CGFloat, centerY: CGFloat, textColor: UIColor) {
        let shown = tableVisible && !titleVisible
        let hasCaption = !(tableCardCaption ?? "").isEmpty
        tableCardBackground.isHidden = !shown
        tableTitleLayer.isHidden = !shown
        tableCaptionLayer.isHidden = !shown || !hasCaption
        guard shown else {
            if tableCardAccessibilityActive {
                // The card was shown on a previous layout: hand the strip's
                // accessibility state back exactly once (#105). When no card
                // was ever shown, leave refreshAccessibility() alone.
                tableCardAccessibilityActive = false
                refreshAccessibility()
                accessibilityTraits.insert(.button)
            }
            return
        }
        let cardWidth = min(max(220, width - 64), 420)
        let cardHeight = min(72, max(48, height * 0.55))
        let rect = CGRect(x: (width - cardWidth) / 2, y: centerY - cardHeight / 2, width: cardWidth, height: cardHeight)
        tableCardBackground.path = CGPath(roundedRect: rect, cornerWidth: 12, cornerHeight: 12, transform: nil)
        tableCardBackground.fillColor = textColor.withAlphaComponent(0.08).cgColor
        tableCardBackground.strokeColor = textColor.withAlphaComponent(0.55).cgColor
        tableCardBackground.lineWidth = 1
        tableTitleLayer.frame = CGRect(x: rect.minX + 12, y: rect.minY + (hasCaption ? 8 : (cardHeight - 26) / 2), width: rect.width - 24, height: 26)
        tableTitleLayer.string = "Table — view"
        tableTitleLayer.font = qrFont(name: style.fontName, size: max(17, style.fontSize * 0.55), weight: .semibold)
        tableTitleLayer.foregroundColor = textColor.cgColor
        tableCaptionLayer.frame = CGRect(x: rect.minX + 12, y: rect.maxY - 26, width: rect.width - 24, height: 20)
        tableCaptionLayer.string = tableCardCaption
        tableCaptionLayer.font = qrFont(name: style.fontName, size: max(12, style.fontSize * 0.38), weight: .regular)
        tableCaptionLayer.foregroundColor = textColor.withAlphaComponent(0.75).cgColor
        // Minimal VoiceOver affordance; strip-wide a11y is #36's slice.
        tableCardAccessibilityActive = true
        accessibilityLabel = "Table — view. Tap to open the table in Full Page."
        accessibilityTraits.insert(.button)
    }
    // === END table-card (#20 remainder) ===

    // MARK: Gestures (§4.4)

    private func setupGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        let double = UITapGestureRecognizer(target: self, action: #selector(handleDouble))
        double.numberOfTapsRequired = 2
        tap.require(toFail: double)
        addGestureRecognizer(tap); addGestureRecognizer(double)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
        longPress.minimumPressDuration = 0.45
        addGestureRecognizer(longPress)

        let swipeUp = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeUp)); swipeUp.direction = .up
        let swipeDown = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeDown)); swipeDown.direction = .down
        addGestureRecognizer(swipeUp); addGestureRecognizer(swipeDown)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch))
        addGestureRecognizer(pinch)
        isUserInteractionEnabled = true
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let x = gesture.location(in: self).x
        onShowControls?()
        if x < bounds.width * 0.06 { onEdgeTap?(true); return }
        if x > bounds.width * 0.94 { onEdgeTap?(false); return }
        // === BEGIN table-card (#20 remainder) — delimited hunk ===
        if tableVisible { onTableCardTap?(); return }
        // === END table-card (#20 remainder) ===
        onTapPlayPause?()
    }
    @objc private func handleDouble() { onDoubleTap?() }
    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        if g.state == .began { onLongPressPeek?() }
    }
    @objc private func handleSwipeUp() { onSpeedSwipe?(true) }
    @objc private func handleSwipeDown() { onSpeedSwipe?(false) }
    private var pinchBase: CGFloat = 1
    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        if g.state == .began { pinchBase = 1 }
        if g.state == .changed || g.state == .ended {
            let delta = g.scale / pinchBase
            pinchBase = g.scale
            if delta > 0 { onPinchFont?(delta) }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { startDriver() } else { stopDriver() }
    }
}

// MARK: - SwiftUI bridge

struct RsvpStripView: UIViewRepresentable {
    var style: RsvpStripStyle
    var currentText: String
    var currentORPIndex: Int = -1
    var previousTexts: [String]
    var nextTexts: [String]
    /// Parallel to `nextTexts`: true when that trail word begins a new
    /// sentence/paragraph. The trail renders a wider gap before it — a
    /// quiet parse cue that survives the flash pace (§4.1).
    var nextSentenceGaps: [Bool] = []
    var chapterTitle: String?
    var isPlaying: Bool
    var frameDurationSeconds: Double
    /// §4.3 2026-12 revision: word-hidden tail of the current frame
    /// (sentence/paragraph beats). 0 = none.
    var blankTailSeconds: Double = 0
    /// §11 title-card duration; was hardcoded to 1.2 s in `apply` (audit #35).
    var titleCardDurationSeconds: Double = 1.2
    // [a11y #36] Reduce Motion (§12), from accessibilityReduceMotion env.
    var reduceMotionEnabled: Bool = false
    var showsTitleCard: Bool
    // === BEGIN table-card (#20 remainder) — delimited hunk ===
    /// §5: non-nil while the current frame is at a table insertion point.
    var tableCardCaption: String? = nil
    var tableCardID: String = ""
    var onTableCardTap: () -> Void = {}
    // === END table-card (#20 remainder) ===
    var onAdvance: () -> Void
    var onTapPlayPause: () -> Void
    var onDoubleTap: () -> Void
    var onLongPressPeek: () -> Void
    var onSpeedSwipe: (Bool) -> Void
    var onEdgeTap: (Bool) -> Void
    var onPinchFont: (CGFloat) -> Void
    var onShowControls: () -> Void
    var onPrepareAhead: () -> [String]

    func makeUIView(context: Context) -> RsvpStripUIView {
        let view = RsvpStripUIView()
        view.onAdvance = onAdvance
        view.onTapPlayPause = onTapPlayPause
        view.onDoubleTap = onDoubleTap
        view.onLongPressPeek = onLongPressPeek
        view.onSpeedSwipe = onSpeedSwipe
        view.onEdgeTap = onEdgeTap
        view.onPinchFont = onPinchFont
        view.onShowControls = onShowControls
        view.onPrepareAhead = onPrepareAhead
        // === BEGIN table-card (#20 remainder) — delimited hunk ===
        view.onTableCardTap = onTableCardTap
        // === END table-card (#20 remainder) ===
        apply(to: view)
        return view
    }

    func updateUIView(_ view: RsvpStripUIView, context: Context) {
        view.onAdvance = onAdvance
        view.onTapPlayPause = onTapPlayPause
        view.onDoubleTap = onDoubleTap
        view.onLongPressPeek = onLongPressPeek
        view.onSpeedSwipe = onSpeedSwipe
        view.onEdgeTap = onEdgeTap
        view.onPinchFont = onPinchFont
        view.onShowControls = onShowControls
        view.onPrepareAhead = onPrepareAhead
        // === BEGIN table-card (#20 remainder) — delimited hunk ===
        view.onTableCardTap = onTableCardTap
        // === END table-card (#20 remainder) ===
        apply(to: view)
    }

    // Internal (not private) so QuickReaderTests can pin change detection (#104).
    func apply(to view: RsvpStripUIView) {
        view.backgroundColor = uiColor(hex: style.backgroundHex, fallback: .black)
        // Frame/title-card duration changes also reset the deadline, so a
        // pacing or title-card edit lands on the current word, not the next
        // one (§11 live effect; audit #35).
        let changed = view.currentText != currentText || view.currentORPIndex != currentORPIndex || view.style != style || view.isPlaying != isPlaying
            || view.showsTitleCard != showsTitleCard
            || view.frameDurationSeconds != frameDurationSeconds
            || view.blankTailSeconds != blankTailSeconds
            || view.titleCardDurationSeconds != titleCardDurationSeconds
            // === BEGIN table-card (#20 remainder) — delimited hunk ===
            || view.tableCardCaption != tableCardCaption || view.tableCardID != tableCardID
            // === END table-card (#20 remainder) ===
            || view.reduceMotionEnabled != reduceMotionEnabled // [a11y #36]
        view.style = style
        view.currentText = currentText
        view.currentORPIndex = currentORPIndex
        view.previousTexts = previousTexts
        view.nextTexts = nextTexts
        view.nextSentenceGaps = nextSentenceGaps
        view.chapterTitle = chapterTitle
        view.isPlaying = isPlaying
        view.frameDurationSeconds = frameDurationSeconds
        view.blankTailSeconds = blankTailSeconds
        view.titleCardDurationSeconds = titleCardDurationSeconds
        view.reduceMotionEnabled = reduceMotionEnabled // [a11y #36]
        view.showsTitleCard = showsTitleCard
        // === BEGIN table-card (#20 remainder) — delimited hunk ===
        view.tableCardCaption = tableCardCaption
        view.tableCardID = tableCardID
        // === END table-card (#20 remainder) ===
        if changed || !isPlaying { view.applyFrame() }
    }
}
