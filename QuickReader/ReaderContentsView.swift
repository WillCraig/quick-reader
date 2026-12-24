import SwiftUI

/// "8 min" / "2 h 14 min" / "< 1 min" for time-left estimates at the
/// current reading speed (Library hero + reader Contents share this).
enum ReadingTimeFormat {
    static func text(minutes: Double) -> String {
        if minutes < 1 { return "< 1 min" }

        let hours = Int(minutes) / 60
        let remainder = minutes - Double(hours * 60)
        let roundedRemainder = remainder.rounded()

        if Int(roundedRemainder) >= 60 {
            // Rounded remainder carried over into an hour
            return "\(hours + 1) h"
        } else if hours > 0 {
            let mins = Int(roundedRemainder)
            return mins == 0 ? "\(hours) h" : "\(hours) h \(mins) min"
        } else {
            // minutes between 1 and 59.xx, no whole hours
            let mins = Int(roundedRemainder)
            return mins == 0 ? "< 1 min" : "\(mins) min"
        }
    }
}

/// Reader Contents sheet: the spine of the book (SPEC §5 TOC drawer),
/// opened from inside the reader. Tapping a chapter jumps the shared
/// (chapter, token) position to its first word in whatever mode is
/// showing; the footer carries book progress + time left at the
/// current speed, and a shortcut to this book's reading settings.
struct ReaderContentsView: View {
    let chapterTitles: [String]
    let chapterWordCounts: [Int]
    let currentChapter: Int
    let currentToken: Int
    let wpm: Int
    var onSelectChapter: (Int) -> Void
    var onShowBookSettings: () -> Void = {}

    @Environment(\.dismiss) private var dismiss

    private var totalWords: Int { chapterWordCounts.reduce(0, +) }

    private var wordsRead: Int {
        guard chapterWordCounts.indices.contains(currentChapter) else { return 0 }
        return chapterWordCounts[..<currentChapter].reduce(0, +) + min(currentToken, chapterWordCounts[currentChapter])
    }

    private func minutesLeft(words: Int) -> Double {
        Double(max(0, words)) / Double(max(1, wpm))
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Chapters") {
                    ForEach(chapterTitles.indices, id: \.self) { index in
                        Button {
                            onSelectChapter(index)
                        } label: {
                            HStack(spacing: 10) {
                                if index == currentChapter {
                                    Image(systemName: "play.fill")
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                        .accessibilityHidden(true)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(chapterTitles[index])
                                        .font(.body.weight(index == currentChapter ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(chapterSubtitle(index))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if index == currentChapter {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(chapterTitles[index]), \(chapterSubtitle(index))")
                        .accessibilityHint(index == currentChapter ? "Current chapter" : "Jump to this chapter")
                        .accessibilityAddTraits(index == currentChapter ? [.isSelected] : [])
                    }
                }

                Section {
                    LabeledContent("Progress", value: totalWords > 0
                        ? "\(Int(Double(wordsRead) / Double(totalWords) * 100))% · \(wordsRead.formatted()) of \(totalWords.formatted()) words"
                        : "—")
                    LabeledContent("Left in this chapter", value: chapterWordCounts.indices.contains(currentChapter)
                        ? "≈ \(ReadingTimeFormat.text(minutes: minutesLeft(words: chapterWordCounts[currentChapter] - currentToken)))"
                        : "—")
                    LabeledContent("Left in book", value: "≈ \(ReadingTimeFormat.text(minutes: minutesLeft(words: totalWords - wordsRead))) at \(wpm) wpm")
                    Button {
                        onShowBookSettings()
                    } label: {
                        Label("Settings for this book", systemImage: "slider.horizontal.3")
                    }
                    .accessibilityHint("Speed, fonts and themes for this book only")
                } header: {
                    Text("This book")
                }
            }
            .navigationTitle("Contents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func chapterSubtitle(_ index: Int) -> String {
        guard chapterWordCounts.indices.contains(index) else { return "" }
        var parts = ["\(chapterWordCounts[index].formatted()) words"]
        if index == currentChapter {
            parts.append("≈ \(ReadingTimeFormat.text(minutes: minutesLeft(words: chapterWordCounts[index] - currentToken))) left")
        } else {
            parts.append("≈ \(ReadingTimeFormat.text(minutes: minutesLeft(words: chapterWordCounts[index])))")
        }
        return parts.joined(separator: " · ")
    }
}
