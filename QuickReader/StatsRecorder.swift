import Foundation
import RsvpEngine
import SwiftData

// Reading stats (SPEC §8, §9; issue #32): session recording + pure
// aggregation. §8 requires exactly: total words read, time read, average
// wpm trend — "No streaks, no badges, no nagging." Recording is fed deltas
// of ReaderView's existing playback counters (playingSeconds /
// wordsThisSession) at the existing pause/background/disappear boundaries
// (§4.6) — no parallel timer. RSVP `advanceFrame` and Teleprompter
// playback both advance those counters (#114). Aggregation below is pure
// over value snapshots so it unit-tests with fixed dates (ReadingStatsTests).

/// Shared playback counters for RSVP and Teleprompter (#114). A reference
/// type so per-word mutation does not invalidate ReaderView's body.
final class ReaderSessionCounters {
    var words = 0
    var playingSeconds: Double = 0
    var playingSecondsAtLastPeriodicSave: Double = 0

    func recordPlayback(words: Int, seconds: Double) {
        if words > 0 { self.words += words }
        if seconds > 0 { playingSeconds += seconds }
    }
}

// MARK: - Value snapshot (decoupled from SwiftData for testability)

public struct SessionSummary: Equatable, Sendable {
    public var bookID: UUID?
    public var bookTitle: String
    public var startedAt: Date
    public var endedAt: Date
    public var wordsRead: Int
    public var activeSeconds: Double
    public var averageWPM: Double

    public init(bookID: UUID?, bookTitle: String, startedAt: Date, endedAt: Date,
                wordsRead: Int, activeSeconds: Double, averageWPM: Double) {
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.wordsRead = wordsRead
        self.activeSeconds = activeSeconds
        self.averageWPM = averageWPM
    }

    /// Bucketing date: when the session ended (sessions are stored complete).
    public var effectiveEnd: Date { endedAt }
}

// MARK: - Aggregation result types

public struct BookStats: Equatable, Hashable, Sendable {
    public var bookID: UUID?
    public var title: String
    public var words: Int
    public var seconds: Double
    public var sessionCount: Int
    public var averageWPM: Double {
        ReadingStatsAggregator.averageWPM(words: words, seconds: seconds)
    }

    public init(bookID: UUID?, title: String, words: Int, seconds: Double, sessionCount: Int) {
        self.bookID = bookID
        self.title = title
        self.words = words
        self.seconds = seconds
        self.sessionCount = sessionCount
    }
}

public struct WindowTotals: Equatable, Sendable {
    public var words: Int
    public var seconds: Double
    public var sessionCount: Int
    public var averageWPM: Double {
        ReadingStatsAggregator.averageWPM(words: words, seconds: seconds)
    }

    public init(words: Int, seconds: Double, sessionCount: Int) {
        self.words = words
        self.seconds = seconds
        self.sessionCount = sessionCount
    }

    public static let zero = WindowTotals(words: 0, seconds: 0, sessionCount: 0)
}

public struct DayBucket: Equatable, Sendable, Identifiable {
    /// Start of the bucketed day (midnight in the aggregation calendar).
    public var day: Date
    public var words: Int
    public var seconds: Double
    public var sessionCount: Int
    public var averageWPM: Double {
        ReadingStatsAggregator.averageWPM(words: words, seconds: seconds)
    }
    public var id: Date { day }

    public init(day: Date, words: Int, seconds: Double, sessionCount: Int) {
        self.day = day
        self.words = words
        self.seconds = seconds
        self.sessionCount = sessionCount
    }
}

public struct ReadingStats: Equatable, Sendable {
    public var totalWords: Int
    public var totalSeconds: Double
    public var sessionCount: Int
    /// Total words over total minutes — NOT the mean of per-session wpms.
    public var overallAverageWPM: Double {
        ReadingStatsAggregator.averageWPM(words: totalWords, seconds: totalSeconds)
    }
    /// Sorted by words read (desc), then title (asc).
    public var perBook: [BookStats]
    /// Last 7 days including today.
    public var last7Days: WindowTotals
    /// Last 30 days including today.
    public var last30Days: WindowTotals
    /// 30 daily buckets ending today, oldest → newest, zero-filled.
    public var days: [DayBucket]

    public init(totalWords: Int, totalSeconds: Double, sessionCount: Int,
                perBook: [BookStats], last7Days: WindowTotals, last30Days: WindowTotals,
                days: [DayBucket]) {
        self.totalWords = totalWords
        self.totalSeconds = totalSeconds
        self.sessionCount = sessionCount
        self.perBook = perBook
        self.last7Days = last7Days
        self.last30Days = last30Days
        self.days = days
    }
}

// MARK: - Pure aggregation (§8: totals, per-book, last-7/30-days, wpm)

public enum ReadingStatsAggregator {
    /// Window lengths in days, today inclusive (§8 recent-activity windows).
    public static let recentWindowDays = 7
    public static let trendWindowDays = 30

    public static func averageWPM(words: Int, seconds: Double) -> Double {
        guard seconds > 0 else { return 0 }
        return Double(words) / (seconds / 60.0)
    }

    public static func summarize(sessions: [SessionSummary], now: Date,
                                 calendar: Calendar = .current) -> ReadingStats {
        let todayStart = calendar.startOfDay(for: now)
        func windowStart(daysAgo: Int) -> Date {
            calendar.date(byAdding: .day, value: -(daysAgo - 1), to: todayStart) ?? todayStart
        }
        let start7 = windowStart(daysAgo: recentWindowDays)
        let start30 = windowStart(daysAgo: trendWindowDays)
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart

        // Half-open [windowStart, tomorrowStart): a session ending exactly at
        // tomorrow 00:00 belongs to tomorrow, not today.
        func totals(from start: Date) -> WindowTotals {
            var words = 0, seconds = 0.0, count = 0
            for s in sessions where s.effectiveEnd >= start && s.effectiveEnd < tomorrowStart {
                words += s.wordsRead; seconds += s.activeSeconds; count += 1
            }
            return WindowTotals(words: words, seconds: seconds, sessionCount: count)
        }
        // Per-book: merge by book identity; nil-id snapshots (deleted book)
        // group under their captured title.
        struct BookKey: Hashable { var id: UUID?; var title: String }
        var byBook: [BookKey: BookStats] = [:]
        for s in sessions {
            let key = BookKey(id: s.bookID, title: s.bookID == nil ? s.bookTitle : "")
            var entry = byBook[key] ?? BookStats(bookID: s.bookID, title: s.bookTitle,
                                                  words: 0, seconds: 0, sessionCount: 0)
            entry.words += s.wordsRead
            entry.seconds += s.activeSeconds
            entry.sessionCount += 1
            byBook[key] = entry
        }
        let perBook = byBook.values.sorted { a, b in
            a.words != b.words ? a.words > b.words : a.title < b.title
        }

        // Daily buckets over the trend window, zero-filled, oldest → newest.
        var byDay: [Date: (words: Int, seconds: Double, count: Int)] = [:]
        for s in sessions {
            let day = calendar.startOfDay(for: s.effectiveEnd)
            var bucket = byDay[day] ?? (0, 0, 0)
            bucket.words += s.wordsRead
            bucket.seconds += s.activeSeconds
            bucket.count += 1
            byDay[day] = bucket
        }
        var days: [DayBucket] = []
        days.reserveCapacity(trendWindowDays)
        for offset in (0..<trendWindowDays).reversed() {
            let day = calendar.date(byAdding: .day, value: -offset, to: todayStart) ?? todayStart
            let bucket = byDay[day]
            days.append(DayBucket(day: day, words: bucket?.words ?? 0,
                                  seconds: bucket?.seconds ?? 0, sessionCount: bucket?.count ?? 0))
        }

        return ReadingStats(
            totalWords: sessions.reduce(0) { $0 + $1.wordsRead },
            totalSeconds: sessions.reduce(0) { $0 + $1.activeSeconds },
            sessionCount: sessions.count,
            perBook: perBook,
            last7Days: totals(from: start7),
            last30Days: totals(from: start30),
            days: days
        )
    }
}

// MARK: - Recorder (fed by ReaderView's existing counters, §4.6/§9)

/// Converts ReaderView playback-counter deltas into `ReadingSession`
/// records at session boundaries. RSVP and Teleprompter share the same
/// counters (#114). State is just the last-recorded counter baselines
/// plus the current segment's start (position/date at play-press), so
/// repeat flushes (pause + background + disappear can co-fire) record
/// nothing extra, and the 5 s batched save never creates partial sessions.
public struct StatsRecorder {
    /// Bursts shorter than this are accidental taps, not reading sessions.
    public static let minimumSessionSeconds: Double = 1.0

    private var recordedWords = 0
    private var recordedSeconds: Double = 0
    private var segmentStartPosition: BookPosition?
    private var segmentStartDate: Date?

    public init() {}

    /// Capture the segment start when playback (re)starts. No-op if a
    /// segment is already open (e.g. resize auto-resume mid-segment).
    public mutating func beginSegmentIfNeeded(position: BookPosition, at date: Date = Date()) {
        guard segmentStartDate == nil else { return }
        segmentStartPosition = position
        segmentStartDate = date
    }

    /// Record the delta since the last flush as a `ReadingSession` (if it
    /// clears the minimum), advance the baselines, and close the segment.
    /// The caller saves the context (ReaderView's `savePosition()` does), so
    /// the session persists atomically with the position write. Returns the
    /// recorded session, or nil when there was nothing worth recording.
    @discardableResult
    public mutating func flush(book: Book, context: ModelContext,
                               currentWords: Int, currentSeconds: Double,
                               endPosition: BookPosition, now: Date = Date()) -> ReadingSession? {
        let wordsDelta = currentWords - recordedWords
        let secondsDelta = currentSeconds - recordedSeconds
        // Advance baselines and close the segment either way: below-minimum
        // bursts are dropped, not carried into a later session's start time.
        recordedWords = currentWords
        recordedSeconds = currentSeconds
        let startPosition = segmentStartPosition
        let startDate = segmentStartDate
        segmentStartPosition = nil
        segmentStartDate = nil

        guard wordsDelta > 0, secondsDelta >= Self.minimumSessionSeconds else { return nil }

        let averageWPM = ReadingStatsAggregator.averageWPM(words: wordsDelta, seconds: secondsDelta)
        let session = ReadingSession(
            startedAt: startDate ?? now.addingTimeInterval(-secondsDelta),
            endedAt: now,
            wordsRead: wordsDelta,
            activeSeconds: secondsDelta,
            averageWPM: averageWPM,
            startChapterIndex: startPosition?.chapterIndex ?? endPosition.chapterIndex,
            startTokenIndex: startPosition?.tokenIndex ?? endPosition.tokenIndex,
            endChapterIndex: endPosition.chapterIndex,
            endTokenIndex: endPosition.tokenIndex
        )
        session.book = book
        context.insert(session)
        return session
    }
}
