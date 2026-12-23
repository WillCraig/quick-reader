import Charts
import SwiftData
import SwiftUI

/// Reading stats page (SPEC §8, issue #32): "total words read, time read,
/// average wpm trend. No streaks, no badges, no nagging." Quiet by design —
/// totals, last-7/30-day windows, a 30-day activity chart, and the per-book
/// breakdown. Reached from Settings → Data. Data comes from `ReadingSession`
/// records written by `StatsRecorder` at ReaderView session boundaries.
struct ReadingStatsView: View {
    @Query(sort: \ReadingSession.startedAt, order: .reverse) private var sessions: [ReadingSession]

    private var summaries: [SessionSummary] {
        sessions.map { session in
            SessionSummary(
                bookID: session.book?.id,
                bookTitle: session.book?.title ?? "Unknown book",
                startedAt: session.startedAt,
                endedAt: session.endedAt ?? session.startedAt,
                wordsRead: session.wordsRead,
                activeSeconds: session.activeSeconds,
                averageWPM: session.averageWPM
            )
        }
    }

    private var stats: ReadingStats {
        ReadingStatsAggregator.summarize(sessions: summaries, now: Date())
    }

    var body: some View {
        Group {
            if sessions.isEmpty {
                ContentUnavailableView {
                    Label("No reading sessions yet", systemImage: "chart.bar")
                } description: {
                    Text("Play a book in the RSVP strip and your words, time, and average speed will be recorded here (SPEC §8).")
                }
            } else {
                List {
                    overviewSection
                    recentSection
                    trendSection
                    perBookSection
                }
            }
        }
        .navigationTitle("Reading Stats")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: Sections (§8 totals)

    private var overviewSection: some View {
        Section("All time") {
            LabeledContent("Words read", value: stats.totalWords.formatted())
            LabeledContent("Time read", value: Self.duration(stats.totalSeconds))
            LabeledContent("Average speed", value: Self.wpm(stats.overallAverageWPM))
            LabeledContent("Sessions", value: stats.sessionCount.formatted())
        }
    }

    private var recentSection: some View {
        Section("Recent") {
            recentRow("Last 7 days", stats.last7Days)
            recentRow("Last 30 days", stats.last30Days)
        }
    }

    private func recentRow(_ label: String, _ totals: WindowTotals) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                Spacer()
                Text(Self.wpm(totals.averageWPM))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Text("\(totals.words.formatted()) words · \(Self.duration(totals.seconds))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label): \(totals.words) words, \(Self.duration(totals.seconds)), average \(Self.wpm(totals.averageWPM))")
    }

    private var trendSection: some View {
        Section("Last 30 days") {
            Chart(stats.days) { day in
                BarMark(
                    x: .value("Day", day.day, unit: .day),
                    y: .value("Words", day.words)
                )
                .foregroundStyle(.tint.opacity(day.words == 0 ? 0.15 : 0.8))
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .day, count: 7)) { value in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading)
            }
            .frame(height: 150)
            .accessibilityLabel("Words read per day over the last 30 days. Total \(stats.last30Days.words) words, average speed \(Self.wpm(stats.last30Days.averageWPM)).")
            Text("Average speed (last 30 days): \(Self.wpm(stats.last30Days.averageWPM))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var perBookSection: some View {
        Section("By book") {
            ForEach(stats.perBook, id: \.self) { book in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(book.title).lineLimit(1)
                        Spacer()
                        Text(Self.wpm(book.averageWPM))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Text("\(book.words.formatted()) words · \(Self.duration(book.seconds)) · \(book.sessionCount.formatted()) \(book.sessionCount == 1 ? "session" : "sessions")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(book.title): \(book.words) words, \(Self.duration(book.seconds)), average \(Self.wpm(book.averageWPM))")
            }
        }
    }

    // MARK: Formatting

    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        guard total > 0 else { return "0s" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        if minutes > 0 {
            return secs > 0 ? "\(minutes)m \(secs)s" : "\(minutes)m"
        }
        return "\(secs)s"
    }

    static func wpm(_ value: Double) -> String {
        guard value > 0 else { return "—" }
        return "\(Int(value.rounded())) wpm"
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        ReadingStatsView()
    }
    .modelContainer(PreviewSample.makeContainer())
}
#endif
