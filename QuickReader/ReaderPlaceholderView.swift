import SwiftUI
import RsvpEngine

/// Stub for workstream E (SPEC §4 RSVP engine, §5 full page).
///
/// Shows the current position so navigation and position plumbing can be
/// exercised end-to-end in the scaffold. The real strip renderer — ORP
/// anchor, focal ticks, preview trail — lands here.
struct ReaderPlaceholderView: View {
    var bookTitle: String
    var position: BookPosition

    @Environment(\.dismiss) private var dismiss

    init(bookTitle: String = "No book open", position: BookPosition = BookPosition(chapterIndex: 0, tokenIndex: 0)) {
        self.bookTitle = bookTitle
        self.position = position
    }

    var body: some View {
        VStack(spacing: 16) {
            Spacer()

            Text("RSVP strip lands here (§4)")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)

            Text("word")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(.secondary)

            Text("\(bookTitle) — Chapter \(position.chapterIndex + 1), word \(position.tokenIndex + 1)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Text("Workstream E replaces this placeholder with the RSVP engine, Sentence Peek (§4.5), and the full-page reader (§5).")
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            Spacer()

            Button("Back to Library") { dismiss() }
                .buttonStyle(.bordered)
                .padding(.bottom)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }
}

#if DEBUG
#Preview {
    ReaderPlaceholderView(
        bookTitle: "The Design of Everyday Things",
        position: BookPosition(chapterIndex: 3, tokenIndex: 1_240)
    )
}
#endif
