import RsvpEngine
import SwiftUI
import UIKit

// Full-Page reader (SPEC §5): UITextView (TextKit 2) over one chapter's
// tokens, two-way token-level sync with RSVP (§4.2/§5), TOC drawer,
// footnote popovers, search-in-book, "RSVP from here".
//
// Honest stubs (marked TODO): true pagination is approximated by
// page-height snapping + Prev/Next page buttons; images and tables do not
// render inline yet (tables appear as a marker line, §5 "Table — view");
// poetry/verse line-by-line stepping (§5) is not detected here yet.

public struct FullPageContent: Sendable {
    public var built: ChapterTextBuilder.Built
    public var tokens: [Token]
    /// (character range in built text, footnote text) for tap popovers.
    public var footnoteMarkers: [(range: Range<Int>, text: String)]

    public static func build(chapterTokens: [Token], footnotes: [FootnoteRef], tableMarkers: [TokenCacheFile.TableMarker], chapterIndex: Int) -> FullPageContent {
        // Insert table markers / footnote daggers into the token stream copy
        // as synthetic tokens is complex; instead we annotate the built text
        // afterwards. Table handling: a marker sentence is appended at the
        // anchor token boundary in the *display* builder below.
        let base = ChapterTextBuilder.build(tokens: chapterTokens)
        var text = base.text
        var ranges = base.ranges
        var markers: [(Range<Int>, String)] = []

        // Footnote daggers after anchored tokens (process back-to-front so
        // offsets stay valid).
        let notes = footnotes.filter { $0.chapterIndex == chapterIndex && chapterTokens.indices.contains($0.tokenIndex) }
            .sorted { $0.tokenIndex > $1.tokenIndex }
        for note in notes {
            let anchorEnd = ranges[note.tokenIndex].upperBound
            let dagger = "†"
            let nsText = text as NSString
            text = nsText.replacingCharacters(in: NSRange(location: anchorEnd, length: 0), with: dagger)
            // Ranges after insertion point shift by 1 (Character == UTF-16 here only for ASCII dagger; dagger is 1 scalar but UTF-16 length 1 too).
            // Recompute ranges for tokens after anchor: they were after anchorEnd.
            ranges = ranges.enumerated().map { idx, r in
                idx > note.tokenIndex ? (r.lowerBound + 1)..<(r.upperBound + 1) : r
            }
            markers.append(((anchorEnd..<(anchorEnd + 1)), note.text))
        }
        // TODO(§5): render EPUB images inline (tap to enlarge) and tables as
        // real tables. For now tables are a visible marker line appended at
        // their anchor chapter (not mid-text, offsets preserved).
        let tablesHere = tableMarkers.filter { $0.chapterIndex == chapterIndex }
        if !tablesHere.isEmpty {
            text += "\n\n[Table — view]  (table rendering lands with §5 image/table work)"
        }
        // TODO(§5): poetry/verse/code detection → line-by-line RSVP step mode.
        return FullPageContent(built: ChapterTextBuilder.Built(text: text, ranges: ranges),
                               tokens: chapterTokens, footnoteMarkers: markers)
    }

    public func tokenIndex(forCharacterOffset offset: Int) -> Int? {
        ChapterTextBuilder.tokenIndex(forCharacterOffset: offset, in: built)
    }
    public func characterRange(ofToken tokenIndex: Int) -> Range<Int>? {
        built.ranges.indices.contains(tokenIndex) ? built.ranges[tokenIndex] : nil
    }
}

// MARK: - UIKit host

struct FullPageTextView: UIViewRepresentable {
    var content: FullPageContent
    var highlightTokenIndex: Int?
    var targetTokenIndex: Int? // scroll to this token on appear/change
    var fontSize: CGFloat
    /// §10/§11 page font + theme colors (defaults = previous hardcoding).
    var fontName: String = "SF Pro"
    var backgroundHex: String = ""
    var textColorHex: String = ""
    var isPaginated: Bool
    var onFirstVisibleToken: (Int) -> Void
    var onFootnote: (String) -> Void
    var onUserScrolled: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UITextView {
        let textView: UITextView
        // TextKit 2 (SPEC §5/§15): UITextView's TextKit-2 initializer.
        textView = UITextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.textContainerInset = UIEdgeInsets(top: 24, left: 20, bottom: 24, right: 20)
        textView.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        textView.addGestureRecognizer(tap)
        context.coordinator.textView = textView
        apply(to: textView, coordinator: context.coordinator)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.parent = self
        apply(to: textView, coordinator: context.coordinator)
    }

    private func apply(to textView: UITextView, coordinator: Coordinator) {
        let signature = "\(content.built.text.hashValue)|\(highlightTokenIndex ?? -1)|\(Int(fontSize))|\(content.tokens.count)|\(fontName)|\(backgroundHex)|\(textColorHex)"
        if coordinator.appliedSignature != signature {
            coordinator.appliedSignature = signature
            coordinator.appliedContent = content
            let font = qrFont(name: fontName, size: fontSize)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = fontSize * 0.35
            paragraph.paragraphSpacing = fontSize * 0.7
            let attributed = NSMutableAttributedString(string: content.built.text)
            attributed.addAttribute(.font, value: font, range: NSRange(location: 0, length: (content.built.text as NSString).length))
            let textColor = textColorHex.isEmpty ? UIColor.label : uiColor(hex: textColorHex, fallback: .label)
            attributed.addAttribute(.foregroundColor, value: textColor, range: NSRange(location: 0, length: (content.built.text as NSString).length))
            attributed.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: (content.built.text as NSString).length))
            // Italic/bold runs from tokens (§4.2 emphasis preserved for Full Page)
            let nsText = content.built.text as NSString
            for token in content.tokens where token.isItalic || token.isBold {
                guard let range = content.characterRange(ofToken: token.tokenIndex) else { continue }
                let nsRange = NSRange(location: range.lowerBound, length: range.upperBound - range.lowerBound)
                guard nsRange.location + nsRange.length <= nsText.length else { continue }
                var traits: UIFontDescriptor.SymbolicTraits = []
                if token.isBold { traits.insert(.traitBold) }
                if token.isItalic { traits.insert(.traitItalic) }
                if let d = font.fontDescriptor.withSymbolicTraits(traits) {
                    attributed.addAttribute(.font, value: UIFont(descriptor: d, size: fontSize), range: nsRange)
                }
            }
            // Heading tokens larger (§4.2)
            let headingFont = font.fontDescriptor.withSymbolicTraits(.traitBold)
                .map { UIFont(descriptor: $0, size: fontSize * 1.4) }
                ?? UIFont.systemFont(ofSize: fontSize * 1.4, weight: .bold)
            for token in content.tokens where token.isHeading {
                guard let range = content.characterRange(ofToken: token.tokenIndex) else { continue }
                attributed.addAttribute(.font, value: headingFont,
                                        range: NSRange(location: range.lowerBound, length: range.upperBound - range.lowerBound))
            }
            textView.attributedText = attributed
            textView.backgroundColor = backgroundHex.isEmpty ? .systemBackground : uiColor(hex: backgroundHex, fallback: .systemBackground)
        }
        // Highlight current token briefly (§5 double-tap-in opens highlighted)
        if let highlightTokenIndex, coordinator.lastHighlightToken != highlightTokenIndex,
           let range = content.characterRange(ofToken: highlightTokenIndex) {
            coordinator.lastHighlightToken = highlightTokenIndex
            let nsRange = NSRange(location: range.lowerBound, length: range.upperBound - range.lowerBound)
            // Rebuild storage with highlight, then clear after 1.2s by reapplying base.
            if let attributed = textView.attributedText?.mutableCopy() as? NSMutableAttributedString,
               nsRange.location + nsRange.length <= (textView.text as NSString).length {
                attributed.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.45), range: nsRange)
                textView.attributedText = attributed
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak textView] in
                    guard let textView, let base = textView.attributedText?.mutableCopy() as? NSMutableAttributedString else { return }
                    base.removeAttribute(.backgroundColor, range: NSRange(location: 0, length: (textView.text as NSString).length))
                    textView.attributedText = base
                }
            }
        }
        // Scroll to target token (§5 sync; paginated = snap to page boundary)
        if let targetTokenIndex, coordinator.lastScrolledToken != targetTokenIndex,
           let range = content.characterRange(ofToken: targetTokenIndex) {
            coordinator.lastScrolledToken = targetTokenIndex
            DispatchQueue.main.async {
                let nsRange = NSRange(location: range.lowerBound, length: range.upperBound - range.lowerBound)
                let glyphRange = (textView.text as NSString)
                _ = glyphRange
                // Character offset -> point via layout: use bounding rect of range.
                if let first = textView.position(from: textView.beginningOfDocument, offset: nsRange.location),
                   let last = textView.position(from: first, offset: max(1, nsRange.length)),
                   let textRange = textView.selectionRange(from: first, to: last) {
                    var rect = textView.firstRect(for: textRange)
                    rect.origin.y -= 40
                    var y = max(0, rect.minY - textView.textContainerInset.top)
                    if isPaginated {
                        let pageH = max(1, textView.bounds.height)
                        y = (y / pageH).rounded(.down) * pageH
                    }
                    textView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                }
            }
        }
        coordinator.currentContent = content
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: FullPageTextView
        var textView: UITextView?
        var appliedSignature: String?
        var appliedContent: FullPageContent?
        var currentContent: FullPageContent?
        var lastHighlightToken: Int?
        var lastScrolledToken: Int?

        init(parent: FullPageTextView) { self.parent = parent }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let textView, let content = currentContent else { return }
            let point = gesture.location(in: textView)
            guard let position = textView.closestPosition(to: point) else { return }
            let offset = textView.offset(from: textView.beginningOfDocument, to: position)
            for marker in content.footnoteMarkers where marker.range.contains(offset) {
                parent.onFootnote(marker.text)
                return
            }
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { parent.onUserScrolled(); reportFirstVisible() }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            parent.onUserScrolled(); reportFirstVisible()
        }

        /// First visible token via character offset of the top visible point (§5).
        func reportFirstVisible() {
            guard let textView, let content = currentContent else { return }
            let point = CGPoint(x: textView.bounds.minX + 24,
                                y: textView.contentOffset.y + textView.textContainerInset.top + 4)
            guard let position = textView.closestPosition(to: point) else { return }
            let characterOffset = textView.offset(from: textView.beginningOfDocument, to: position)
            guard let token = content.tokenIndex(forCharacterOffset: characterOffset) else { return }
            parent.onFirstVisibleToken(token)
        }
    }
}

// selectionRange(from:to:) convenience on UITextView (iOS 16+ has selectionRange(in:)... use textRange)
private extension UITextView {
    func selectionRange(from first: UITextPosition, to last: UITextPosition) -> UITextRange? {
        textRange(from: first, to: last)
    }
}

// MARK: - SwiftUI wrapper with TOC + search (§5)

struct FullPageReaderView: View {
    var content: FullPageContent
    var chapterTitles: [String]
    var chapterIndex: Int
    var fontSize: CGFloat
    /// §10/§11 page font + theme (defaults = previous system look).
    var fontName: String = "SF Pro"
    var backgroundHex: String = ""
    var textColorHex: String = ""
    var isPaginated: Bool
    var highlightToken: Int?
    var onPositionChange: (Int) -> Void // tokenIndex within chapter
    var onJumpToRSVP: (Int) -> Void
    var onSelectChapter: (Int) -> Void
    var searchResults: [BookPosition]
    var onSearch: (String) -> Void
    var onJumpToPosition: (BookPosition) -> Void

    @State private var showsTOC = false
    @State private var showsSearch = false
    @State private var searchText = ""
    @State private var footnoteText: String?
    @State private var firstVisibleToken: Int = 0
    @State private var targetToken: Int?

    var body: some View {
        VStack(spacing: 0) {
            FullPageTextView(
                content: content,
                highlightTokenIndex: highlightToken,
                targetTokenIndex: targetToken ?? (highlightToken != nil ? highlightToken : nil),
                fontSize: fontSize,
                fontName: fontName,
                backgroundHex: backgroundHex,
                textColorHex: textColorHex,
                isPaginated: isPaginated,
                onFirstVisibleToken: { firstVisibleToken = $0; onPositionChange($0) },
                onFootnote: { footnoteText = $0 },
                onUserScrolled: {}
            )
            .ignoresSafeArea(edges: .bottom)

            if showsSearch {
                searchPanel
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button { showsTOC = true } label: { Label("Contents", systemImage: "list.bullet") }
                Button { showsSearch.toggle() } label: { Label("Search", systemImage: "magnifyingglass") }
                Spacer()
                Button("RSVP from here") {
                    onJumpToRSVP(firstVisibleToken)
                }
                .disabled(content.tokens.isEmpty)
            }
        }
        .sheet(isPresented: $showsTOC) {
            NavigationStack {
                List {
                    ForEach(chapterTitles.indices, id: \.self) { idx in
                        Button {
                            showsTOC = false
                            onSelectChapter(idx)
                        } label: {
                            HStack {
                                Text(chapterTitles[idx])
                                Spacer()
                                if idx == chapterIndex { Image(systemName: "checkmark") }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
                .navigationTitle("Contents")
            }
            .presentationDetents([.medium, .large])
        }
        .alert("Footnote", isPresented: Binding(get: { footnoteText != nil }, set: { if !$0 { footnoteText = nil } })) {
            Button("Done", role: .cancel) { footnoteText = nil }
        } message: {
            Text(footnoteText ?? "")
        }
        .onChange(of: highlightToken) { _, new in targetToken = new }
    }

    private var searchPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Search in book", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { onSearch(searchText) }
                    .onChange(of: searchText) { _, v in
                        if v.count >= 2 { onSearch(v) }
                    }
                if !searchText.isEmpty {
                    Text("\(searchResults.count) result\(searchResults.count == 1 ? "" : "s")")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !searchResults.isEmpty {
                List(searchResults.prefix(50), id: \.self) { pos in
                    Button {
                        onJumpToPosition(pos)
                    } label: {
                        Text("Chapter \(pos.chapterIndex + 1), word \(pos.tokenIndex + 1)")
                    }
                }
                .frame(maxHeight: 180)
            }
        }
        .padding()
        .background(Color(uiColor: .secondarySystemBackground))
    }
}
