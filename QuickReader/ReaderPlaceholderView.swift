import SwiftUI
import RsvpEngine

/// Empty-strip state (SPEC §2): shown only when no book is open in a strip-shaped window.
///
/// Shows the current position so navigation and position plumbing can be
/// exercised end-to-end in the scaffold. The real strip renderer — ORP
/// anchor, focal ticks, preview trail — lands here.
struct ReaderPlaceholderView: View {
    var bookTitle: String
    var position: BookPosition
    /// Steering fix (RUN 2 #6): set only by RootView's strip branch when the
    /// current book is a page-mode (scanned) PDF, so a strip-window user can
    /// run OCR ("Make readable", SPEC §7.2) without resizing first. Nil keeps
    /// the empty-strip state, previews, and tests exactly as before.
    var onMakeReadable: (() -> Void)?
    /// #115: RootView hosts this view inline in the strip window, so
    /// `dismiss()` is a no-op. RootView passes an explicit Library
    /// action; nil keeps `dismiss()` for a presented placeholder.
    var onBackToLibrary: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    init(
        bookTitle: String = "No book open",
        position: BookPosition = BookPosition(chapterIndex: 0, tokenIndex: 0),
        onMakeReadable: (() -> Void)? = nil,
        onBackToLibrary: (() -> Void)? = nil
    ) {
        self.bookTitle = bookTitle
        self.position = position
        self.onMakeReadable = onMakeReadable
        self.onBackToLibrary = onBackToLibrary
    }

    var body: some View {
        VStack(spacing: 16) {
            Spacer()

            Text(onMakeReadable != nil ? "Scanned PDF" : "No book open")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)

            Text("word")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(.secondary)

            Text("\(bookTitle) — Chapter \(position.chapterIndex + 1), word \(position.tokenIndex + 1)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Text(onMakeReadable != nil
                ? "This scanned PDF needs OCR before it can be read in the strip. OCR is manual only."
                : "Import a book in the Library (full-height window) and it will open here in the strip.")
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            Spacer()

            HStack(spacing: 12) {
                if let onMakeReadable {
                    Button {
                        onMakeReadable()
                    } label: {
                        Label("Make readable", systemImage: "text.viewfinder")
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("Back to Library") {
                    ReaderPlaceholderBack.perform(
                        onBackToLibrary: onBackToLibrary,
                        dismiss: { dismiss() }
                    )
                }
                    .buttonStyle(.bordered)
            }
            .padding(.bottom)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }
}

/// Back to Library (#115): prefer the host callback when the placeholder
/// is shown inline; otherwise dismiss a presented placeholder.
enum ReaderPlaceholderBack {
    static func perform(onBackToLibrary: (() -> Void)?, dismiss: () -> Void) {
        if let onBackToLibrary {
            onBackToLibrary()
        } else {
            dismiss()
        }
    }
}

#if DEBUG
#Preview {
    ReaderPlaceholderView(
        bookTitle: "The Design of Everyday Things",
        position: BookPosition(chapterIndex: 3, tokenIndex: 1_240)
    )
}

#Preview("Scanned PDF in strip") {
    ReaderPlaceholderView(
        bookTitle: "Scanned Book.pdf",
        position: BookPosition(chapterIndex: 0, tokenIndex: 0),
        onMakeReadable: {}
    )
}
#endif
