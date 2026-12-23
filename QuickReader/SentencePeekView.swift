import RsvpEngine
import SwiftUI

// Sentence Peek (SPEC §4.5): prev/current/next sentences, current word bold,
// tap any word to move RSVP there, Resume returns to the exact word.
// Presentation (sheet on iPhone, grow-upward card on iPad Half) is decided
// by ReaderView; this view is presentation-agnostic.

private struct WrappingWordsLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let maxWidth = proposal.width ?? 400
        var width: CGFloat = 0, height: CGFloat = 0, lineWidth: CGFloat = 0, lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if lineWidth > 0, lineWidth + spacing + size.width > maxWidth {
                width = max(width, lineWidth)
                height += lineHeight + lineSpacing
                lineWidth = 0; lineHeight = 0
            }
            lineWidth += (lineWidth > 0 ? spacing : 0) + size.width
            lineHeight = max(lineHeight, size.height)
        }
        height += lineHeight
        width = max(width, lineWidth)
        return CGSize(width: min(maxWidth, width), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + spacing + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

struct SentencePeekView: View {
    let model: SentencePeekModel
    let chapterIndex: Int
    var onSelectWord: (BookPosition) -> Void
    var onResume: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let previous = model.previous {
                        sentenceBlock(previous, isCurrent: false, isContext: true)
                    }
                    sentenceBlock(model.current, isCurrent: true, isContext: false)
                    if let next = model.next {
                        sentenceBlock(next, isCurrent: false, isContext: true)
                    }
                }
                .padding()
            }
            HStack {
                Spacer()
                Button("Resume", action: onResume)
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }

    private func sentenceBlock(_ sentence: SentenceRange, isCurrent: Bool, isContext: Bool) -> some View {
        WordsFlow(spacing: 6, lineSpacing: 8) {
            ForEach(Array(sentence.tokens.enumerated()), id: \.offset) { index, token in
                let globalTokenIndex = sentence.tokenRange.lowerBound + index
                let isCurrentWord = isCurrent && globalTokenIndex == model.currentTokenIndex
                Button {
                    onSelectWord(BookPosition(chapterIndex: chapterIndex, tokenIndex: globalTokenIndex))
                } label: {
                    Text(token.text)
                        .font(.system(size: 18, weight: isCurrentWord ? .bold : (isCurrent ? .semibold : .regular)))
                        .foregroundStyle(isCurrentWord ? Color.red : (isContext ? .secondary : .primary))
                        .underline(isCurrentWord, color: .red)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // [a11y #36] §12: RSVP announces via Peek — the current word
                // is named as such; every word names its action.
                .accessibilityLabel(isCurrentWord ? "\(token.text), current word" : token.text)
                .accessibilityHint("Move the reading place to this word")
                .accessibilityAddTraits(isCurrentWord ? [.isSelected] : [])
            }
        }
        .opacity(isContext ? 0.65 : 1.0)
    }
}

/// Wrapping layout container (SwiftUI Layout protocol, §4.5 word tapping).
private struct WordsFlow<Content: View>: View {
    var spacing: CGFloat
    var lineSpacing: CGFloat
    @ViewBuilder var content: Content
    var body: some View {
        WrappingWordsLayout(spacing: spacing, lineSpacing: lineSpacing) { content }
    }
}

#if DEBUG
private let peekPreviewTokens: [Token] = [
    Token(text: "The", chapterIndex: 0, tokenIndex: 0, characterOffset: 0, isParagraphStart: true, punctuationClass: .none),
    Token(text: "quick", chapterIndex: 0, tokenIndex: 1, characterOffset: 4, isParagraphStart: false, punctuationClass: .none),
    Token(text: "reader", chapterIndex: 0, tokenIndex: 2, characterOffset: 10, isParagraphStart: false, punctuationClass: .none),
    Token(text: "works.", chapterIndex: 0, tokenIndex: 3, characterOffset: 17, isParagraphStart: false, punctuationClass: .sentenceEnd),
    Token(text: "Peek", chapterIndex: 0, tokenIndex: 4, characterOffset: 24, isParagraphStart: false, punctuationClass: .none),
    Token(text: "shows", chapterIndex: 0, tokenIndex: 5, characterOffset: 29, isParagraphStart: false, punctuationClass: .none),
    Token(text: "context.", chapterIndex: 0, tokenIndex: 6, characterOffset: 35, isParagraphStart: false, punctuationClass: .sentenceEnd),
]
#Preview {
    SentencePeekView(
        model: SentencePeekModel.peek(in: peekPreviewTokens, around: 5)!,
        chapterIndex: 0, onSelectWord: { _ in }, onResume: {}
    )
}
#endif
