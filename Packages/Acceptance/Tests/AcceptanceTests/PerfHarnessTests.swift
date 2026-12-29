import Foundation
import RsvpEngine
import XCTest

/// SPEC §14 performance proxy harness. These are MAC, DEBUG-BUILD
/// measurements of the engine-level work behind "cold launch -> last
/// word on screen" — explicitly NOT iPad measurements (the device leg
/// is manual; see ACCEPTANCE.md). The §14 target is <300 ms on device;
/// the cold-decode hard assert is a documented 2000 ms debug-Mac guard.
/// The 10k pacing loop has no §14 target, so its timing is printed only
/// and the test asserts the functional pacing totals.
final class PerfHarnessTests: XCTestCase {

    /// Deterministic stream: chapters 0-7 hold 6,000 tokens each and
    /// chapter 8 holds 2,001, so global token 50,000 is (8, 2000).
    private func makeToken(chapterIndex: Int, tokenIndex: Int) -> Token {
        let global = chapterIndex * 6_000 + tokenIndex
        let isSentenceEnd = global % 15 == 14
        return Token(
            text: isSentenceEnd ? "w\(global % 997)." : "w\(global % 997)",
            chapterIndex: chapterIndex,
            tokenIndex: tokenIndex,
            characterOffset: global * 5,
            isParagraphStart: tokenIndex % 50 == 0,
            punctuationClass: isSentenceEnd ? .sentenceEnd : .none
        )
    }

    func testColdCacheDecodeAndCursorPositioningToToken50000() throws {
        var chapters: [[Token]] = (0..<8).map { chapter in
            (0..<6_000).map { makeToken(chapterIndex: chapter, tokenIndex: $0) }
        }
        chapters.append((0..<2_001).map { makeToken(chapterIndex: 8, tokenIndex: $0) })
        let totalTokens = chapters.reduce(0) { $0 + $1.count }
        XCTAssertEqual(totalTokens, 50_001)

        // Setup (untimed): the regenerable per-book token cache (§9).
        let cacheData = try JSONEncoder().encode(chapters)
        print("[Acceptance perf] token cache: \(totalTokens) tokens, "
            + "\(cacheData.count) bytes JSON (Mac proxy cache format)")

        // Timed proxy for launch -> resume: cold-decode the whole cache
        // (pessimistic vs §14's per-chapter paging) and position at 50,000.
        let target = BookPosition(chapterIndex: 8, tokenIndex: 2_000)
        let start = Date()
        let decoded = try JSONDecoder().decode([[Token]].self, from: cacheData)
        let cursor = RsvpCursor(chapters: decoded, position: target)
        let elapsedMs = Date().timeIntervalSince(start) * 1_000

        print("[Acceptance perf] cold decode + cursor to token 50000: "
            + String(format: "%.1f", elapsedMs)
            + " ms — §14 target <300 ms ON DEVICE; this is a debug Mac "
            + "proxy (full-stream JSON decode), hard assert 2000 ms")

        XCTAssertEqual(cursor.position, target)
        XCTAssertEqual(cursor.currentToken, makeToken(chapterIndex: 8, tokenIndex: 2_000))
        XCTAssertLessThan(elapsedMs, 2_000)
    }

    func testTenThousandWordPacingLoopTime() {
        // Uniform normal tokens at 300 wpm with ramp off: every word is
        // exactly 200 ms, so the loop total is independently known.
        var pacer = SessionPacer(
            wpm: 300, config: PacingConfig(smartPacing: true, rampInEnabled: false))
        let tokens = (0..<10_000).map {
            Token(text: "word\($0 % 251)", tokenIndex: $0)
        }

        let start = Date()
        var totalMs = 0.0
        for token in tokens {
            totalMs += pacer.duration(for: token)
        }
        let elapsedMs = Date().timeIntervalSince(start) * 1_000

        print("[Acceptance perf] 10000-word pacing loop: "
            + String(format: "%.2f", elapsedMs) + " ms, total \(totalMs) ms"
            + " — timing is informational; no §14 target")
        XCTAssertEqual(totalMs, 2_000_000, accuracy: 1e-6)
        XCTAssertEqual(pacer.sessionIndex, 10_000)
    }
}
