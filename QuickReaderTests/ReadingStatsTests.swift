import Foundation
import RsvpEngine
import SwiftData
import Testing
@testable import QuickReader

// Reading stats (SPEC §8/§9, issue #32): pure aggregation with fixed dates
// plus recorder delta behavior against a file-backed store. No streaks —
// §8 forbids them; totals/per-book/windows/trend are what get verified.

private var utcCalendar: Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    return cal
}

/// Fixed "now": 2026-12-22 15:00 UTC.
private let fixedNow = { () -> Date in
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    return cal.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 15))!
}()

private func dayStart(daysAgo: Int, hour: Int = 12) -> Date {
    utcCalendar.date(byAdding: .day, value: -daysAgo, to: utcCalendar.startOfDay(for: fixedNow))!
        .addingTimeInterval(TimeInterval(hour * 3600))
}

private func summary(bookID: UUID? = nil, title: String = "Book",
                     daysAgo: Int, words: Int, seconds: Double) -> SessionSummary {
    let end = dayStart(daysAgo: daysAgo)
    return SessionSummary(bookID: bookID, bookTitle: title,
                          startedAt: end.addingTimeInterval(-seconds), endedAt: end,
                          wordsRead: words, activeSeconds: seconds,
                          averageWPM: ReadingStatsAggregator.averageWPM(words: words, seconds: seconds))
}

@Suite("Reading stats aggregation (§8)")
struct ReadingStatsAggregationTests {
    @Test("Totals sum words/seconds; overall wpm is total-over-total, not mean of session wpms")
    func totalsAndOverallWPM() {
        let sessions = [
            summary(daysAgo: 0, words: 100, seconds: 60),   // 100 wpm
            summary(daysAgo: 1, words: 300, seconds: 300),  // 60 wpm
        ]
        let stats = ReadingStatsAggregator.summarize(sessions: sessions, now: fixedNow, calendar: utcCalendar)
        #expect(stats.totalWords == 400)
        #expect(stats.totalSeconds == 360)
        #expect(stats.sessionCount == 2)
        // 400 words / 6 min = 66.67 wpm (mean-of-wpms would be 80).
        #expect(abs(stats.overallAverageWPM - (400.0 / 6.0)) < 0.001)
    }

    @Test("Empty input yields zeros and a zero-filled 30-day trend")
    func emptyInput() {
        let stats = ReadingStatsAggregator.summarize(sessions: [], now: fixedNow, calendar: utcCalendar)
        #expect(stats.totalWords == 0)
        #expect(stats.totalSeconds == 0)
        #expect(stats.sessionCount == 0)
        #expect(stats.overallAverageWPM == 0)
        #expect(stats.perBook.isEmpty)
        #expect(stats.last7Days == .zero)
        #expect(stats.last30Days == .zero)
        #expect(stats.days.count == 30)
        #expect(stats.days.allSatisfy { $0.words == 0 && $0.seconds == 0 && $0.sessionCount == 0 })
        #expect(stats.days.first?.day == utcCalendar.date(byAdding: .day, value: -29, to: utcCalendar.startOfDay(for: fixedNow)))
        #expect(stats.days.last?.day == utcCalendar.startOfDay(for: fixedNow))
    }

    @Test("Per-book breakdown merges sessions per book and sorts by words desc")
    func perBookBreakdown() {
        let a = UUID(), b = UUID()
        let sessions = [
            summary(bookID: a, title: "Alpha", daysAgo: 0, words: 100, seconds: 120),
            summary(bookID: a, title: "Alpha", daysAgo: 2, words: 50, seconds: 60),
            summary(bookID: b, title: "Beta", daysAgo: 1, words: 500, seconds: 600),
            summary(bookID: nil, title: "Deleted book", daysAgo: 3, words: 10, seconds: 12),
        ]
        let stats = ReadingStatsAggregator.summarize(sessions: sessions, now: fixedNow, calendar: utcCalendar)
        #expect(stats.perBook.count == 3)
        #expect(stats.perBook[0].title == "Beta")
        #expect(stats.perBook[0].words == 500)
        #expect(stats.perBook[1].title == "Alpha")
        #expect(stats.perBook[1].words == 150)
        #expect(stats.perBook[1].seconds == 180)
        #expect(stats.perBook[1].sessionCount == 2)
        #expect(abs(stats.perBook[1].averageWPM - 50) < 0.001)
        #expect(stats.perBook[2].title == "Deleted book")
    }

    @Test("Last-7 window includes today-6, excludes today-7; last-30 includes today-29, excludes today-30")
    func windowBoundaries() {
        let sessions = [
            summary(daysAgo: 0, words: 10, seconds: 60),
            summary(daysAgo: 6, words: 20, seconds: 60),
            summary(daysAgo: 7, words: 40, seconds: 60),
            summary(daysAgo: 29, words: 80, seconds: 60),
            summary(daysAgo: 30, words: 160, seconds: 60),
        ]
        let stats = ReadingStatsAggregator.summarize(sessions: sessions, now: fixedNow, calendar: utcCalendar)
        #expect(stats.last7Days.words == 30)          // 10 + 20
        #expect(stats.last7Days.sessionCount == 2)
        #expect(stats.last30Days.words == 150)        // 10 + 20 + 40 + 80
        #expect(stats.last30Days.sessionCount == 4)
        #expect(stats.totalWords == 310)              // totals are all-time
    }

    @Test("Day buckets land on the session's end day, zero-filled elsewhere, oldest first")
    func dayBucketing() throws {
        let sessions = [
            summary(daysAgo: 0, words: 100, seconds: 60),
            summary(daysAgo: 0, words: 50, seconds: 30),
            summary(daysAgo: 29, words: 70, seconds: 60),
            summary(daysAgo: 45, words: 999, seconds: 60), // outside trend window: totals only
        ]
        let stats = ReadingStatsAggregator.summarize(sessions: sessions, now: fixedNow, calendar: utcCalendar)
        #expect(stats.days.count == 30)
        #expect(stats.days.first?.words == 70)
        #expect(stats.days.first?.sessionCount == 1)
        #expect(stats.days.last?.words == 150)
        #expect(stats.days.last?.sessionCount == 2)
        let lastDay = try #require(stats.days.last)
        #expect(abs(lastDay.averageWPM - 100) < 0.001)
        #expect(stats.days[15].words == 0)
        #expect(stats.totalWords == 1219)
    }

    @Test("Zero-second sessions never divide by zero")
    func zeroSecondsGuard() {
        #expect(ReadingStatsAggregator.averageWPM(words: 100, seconds: 0) == 0)
        let stats = ReadingStatsAggregator.summarize(
            sessions: [summary(daysAgo: 0, words: 100, seconds: 0)],
            now: fixedNow, calendar: utcCalendar)
        #expect(stats.overallAverageWPM == 0)
        #expect(stats.perBook.first?.averageWPM == 0)
    }

    @Test("Window average wpm is words-over-minutes within the window")
    func windowAverageWPM() {
        let sessions = [
            summary(daysAgo: 0, words: 300, seconds: 300),  // 60 wpm, in window
            summary(daysAgo: 40, words: 600, seconds: 60),  // 600 wpm, out of window
        ]
        let stats = ReadingStatsAggregator.summarize(sessions: sessions, now: fixedNow, calendar: utcCalendar)
        #expect(abs(stats.last30Days.averageWPM - 60) < 0.001)
        #expect(abs(stats.overallAverageWPM - ((900.0) / 6.0)) < 0.001)
    }
}

@Suite("StatsRecorder session recording (§4.6/§9)", .serialized)
struct StatsRecorderTests {
    @Test("Flush records delta words/seconds/wpm with segment start/end positions")
    @MainActor
    func flushRecordsDelta() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let book = Book(title: "Utilitarianism", author: "Mill")
        context.insert(book)

        var recorder = StatsRecorder()
        let t0 = fixedNow
        recorder.beginSegmentIfNeeded(position: BookPosition(chapterIndex: 1, tokenIndex: 100), at: t0)
        // Play 450 words in 60 s (450 wpm), pause at token 550.
        let session = recorder.flush(book: book, context: context,
                                     currentWords: 450, currentSeconds: 60,
                                     endPosition: BookPosition(chapterIndex: 1, tokenIndex: 550),
                                     now: t0.addingTimeInterval(75))
        #expect(session != nil)
        #expect(session?.book?.id == book.id)
        #expect(session?.wordsRead == 450)
        #expect(session?.activeSeconds == 60)
        #expect(session?.averageWPM == 450)
        #expect(session?.startedAt == t0)
        #expect(session?.startChapterIndex == 1 && session?.startTokenIndex == 100)
        #expect(session?.endChapterIndex == 1 && session?.endTokenIndex == 550)
    }

    @Test("Repeat flush at the same counters records nothing (pause+background co-fire)")
    @MainActor
    func repeatFlushIsNoOp() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let book = Book(title: "Book", author: "Author")
        context.insert(book)

        var recorder = StatsRecorder()
        recorder.beginSegmentIfNeeded(position: BookPosition(chapterIndex: 0, tokenIndex: 0), at: fixedNow)
        _ = recorder.flush(book: book, context: context, currentWords: 200, currentSeconds: 30,
                           endPosition: BookPosition(chapterIndex: 0, tokenIndex: 200), now: fixedNow)
        let again = recorder.flush(book: book, context: context, currentWords: 200, currentSeconds: 30,
                                   endPosition: BookPosition(chapterIndex: 0, tokenIndex: 200), now: fixedNow)
        #expect(again == nil)
        try context.save()
        #expect(try context.fetch(FetchDescriptor<ReadingSession>()).count == 1)
    }

    @Test("Second segment records only the new delta, starting where playback resumed")
    @MainActor
    func secondSegmentDelta() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let book = Book(title: "Book", author: "Author")
        context.insert(book)

        var recorder = StatsRecorder()
        recorder.beginSegmentIfNeeded(position: BookPosition(chapterIndex: 0, tokenIndex: 0), at: fixedNow)
        _ = recorder.flush(book: book, context: context, currentWords: 100, currentSeconds: 20,
                           endPosition: BookPosition(chapterIndex: 0, tokenIndex: 100), now: fixedNow)
        // Resume later at a seeked position; play 50 more words in 10 s.
        recorder.beginSegmentIfNeeded(position: BookPosition(chapterIndex: 2, tokenIndex: 5),
                                      at: fixedNow.addingTimeInterval(3600))
        let second = recorder.flush(book: book, context: context, currentWords: 150, currentSeconds: 30,
                                    endPosition: BookPosition(chapterIndex: 2, tokenIndex: 55),
                                    now: fixedNow.addingTimeInterval(3700))
        #expect(second?.wordsRead == 50)
        #expect(second?.activeSeconds == 10)
        #expect(second?.averageWPM == 300)
        #expect(second?.startChapterIndex == 2 && second?.startTokenIndex == 5)
    }

    @Test("Sub-second bursts are dropped and do not pollute the next session")
    @MainActor
    func tinyBurstDropped() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let book = Book(title: "Book", author: "Author")
        context.insert(book)

        var recorder = StatsRecorder()
        recorder.beginSegmentIfNeeded(position: BookPosition(chapterIndex: 0, tokenIndex: 0), at: fixedNow)
        let tiny = recorder.flush(book: book, context: context, currentWords: 3, currentSeconds: 0.4,
                                  endPosition: BookPosition(chapterIndex: 0, tokenIndex: 3), now: fixedNow)
        #expect(tiny == nil)
        // Next real segment counts from the dropped burst's counters.
        recorder.beginSegmentIfNeeded(position: BookPosition(chapterIndex: 0, tokenIndex: 3),
                                      at: fixedNow.addingTimeInterval(60))
        let real = recorder.flush(book: book, context: context, currentWords: 3 + 300, currentSeconds: 0.4 + 40,
                                  endPosition: BookPosition(chapterIndex: 0, tokenIndex: 303),
                                  now: fixedNow.addingTimeInterval(120))
        #expect(real?.wordsRead == 300)
        #expect(real?.activeSeconds == 40)
    }
}

@Suite("Teleprompter session stats (#114)", .serialized)
struct TeleprompterSessionStatsTests {
    private var metronome: PacingConfig { PacingConfig(smartPacing: false, rampInEnabled: false) }

    private func token(_ text: String, _ index: Int) -> Token {
        Token(text: text, chapterIndex: 0, tokenIndex: index, characterOffset: index * 7,
              isParagraphStart: index == 0, punctuationClass: .none)
    }

    /// Drive TeleprompterPlayback the way the display-link tick does, then
    /// feed the same shared counters RSVP uses into StatsRecorder.
    @Test("Teleprompter playback records a ReadingSession and lastSessionSeconds")
    @MainActor
    func teleprompterPlaybackRecordsSessionAndPositionSeconds() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let book = Book(title: "Teleprompter Book", author: "Author")
        context.insert(book)
        let record = PositionRecord(chapterIndex: 0, tokenIndex: 0)
        book.position = record
        context.insert(record)

        var playback = TeleprompterPlayback(
            tokens: (0..<40).map { token("word\($0)", $0) },
            startTokenIndex: 0,
            pacer: TeleprompterPacer(wpm: 600, config: metronome)
        )
        let counters = ReaderSessionCounters()
        var recorder = StatsRecorder()
        recorder.beginSegmentIfNeeded(position: BookPosition(chapterIndex: 0, tokenIndex: 0), at: fixedNow)

        // 1.5 s at 600 wpm metronome: 15 tokens × 0.1 s.
        var reportedWords = 0
        var reportedSeconds = 0.0
        for _ in 0..<30 {
            _ = playback.advance(bySeconds: 0.05)
            let wordsDelta = playback.consumedWords - reportedWords
            let secondsDelta = playback.consumedSeconds - reportedSeconds
            counters.recordPlayback(words: wordsDelta, seconds: secondsDelta)
            reportedWords = playback.consumedWords
            reportedSeconds = playback.consumedSeconds
        }

        #expect(counters.words == 15)
        #expect(abs(counters.playingSeconds - 1.5) < 1e-9)

        record.chapterIndex = 0
        record.tokenIndex = playback.currentTokenIndex
        record.lastSessionSeconds = counters.playingSeconds

        let session = recorder.flush(
            book: book, context: context,
            currentWords: counters.words, currentSeconds: counters.playingSeconds,
            endPosition: BookPosition(chapterIndex: 0, tokenIndex: playback.currentTokenIndex),
            now: fixedNow.addingTimeInterval(2)
        )
        try context.save()

        #expect(session != nil)
        #expect(session?.wordsRead == 15)
        #expect(abs((session?.activeSeconds ?? 0) - 1.5) < 1e-9)
        #expect(abs(record.lastSessionSeconds - 1.5) < 1e-9)
        #expect(try context.fetch(FetchDescriptor<ReadingSession>()).count == 1)
        #expect(abs((book.position?.lastSessionSeconds ?? 0) - 1.5) < 1e-9)
    }

    @Test("Paused Teleprompter flush is a no-op on a repeat call")
    @MainActor
    func teleprompterRepeatFlushIsNoOp() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let book = Book(title: "Book", author: "Author")
        context.insert(book)

        let counters = ReaderSessionCounters()
        counters.recordPlayback(words: 20, seconds: 2)
        var recorder = StatsRecorder()
        recorder.beginSegmentIfNeeded(position: BookPosition(chapterIndex: 0, tokenIndex: 0), at: fixedNow)
        let first = recorder.flush(book: book, context: context,
                                   currentWords: counters.words, currentSeconds: counters.playingSeconds,
                                   endPosition: BookPosition(chapterIndex: 0, tokenIndex: 20), now: fixedNow)
        let again = recorder.flush(book: book, context: context,
                                   currentWords: counters.words, currentSeconds: counters.playingSeconds,
                                   endPosition: BookPosition(chapterIndex: 0, tokenIndex: 20), now: fixedNow)
        #expect(first != nil)
        #expect(again == nil)
        try context.save()
        #expect(try context.fetch(FetchDescriptor<ReadingSession>()).count == 1)
    }
}
