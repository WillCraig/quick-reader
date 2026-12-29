import Foundation
import RsvpEngine

/// A footnote definition found during a chapter walk, before anchoring.
struct FootnoteDefinitionCollected: Sendable {
    /// Element `id`, if the definition carried one.
    var elementId: String?
    /// Spine position (by spine item order) where the definition sits.
    var spineIndex: Int
    var tokenIndex: Int
    var text: String
    /// Fragments this definition's backlinks point at (usually the
    /// reference marker's id in the body).
    var backlinkFragments: [String]
}

struct NoterefCollected: Sendable {
    var fragment: String
    var spineIndex: Int
    var tokenIndex: Int
}

struct TableCollected: Sendable {
    var spineIndex: Int
    var tokenIndex: Int
    var rows: [[String]]
    var caption: String?
}

struct ImageCollected: Sendable {
    var spineIndex: Int
    var tokenIndex: Int
    var href: String
    var altText: String?
}

struct VerseCollected: Sendable {
    var spineIndex: Int
    var startTokenIndex: Int
    var kind: VerseKind
    /// (startToken, endToken) per preserved line.
    var lines: [(start: Int, end: Int)]
}

/// Project Gutenberg Ebookmaker boilerplate blocks (the license header
/// and footer): elements carrying `id="pg-header"` / `id="pg-footer"` or
/// a `pg-boilerplate` class. Their text (license terms, "START/END OF THE
/// PROJECT GUTENBERG EBOOK" banners, release metadata) is not book
/// content, so the walk and the heading fallback both skip them.
enum GutenbergBoilerplate {
    static func isElement(_ element: XMLElement) -> Bool {
        let id = element.attribute("id")
        if id == "pg-header" || id == "pg-footer" { return true }
        return element.tokens(attribute: "class").contains {
            $0.lowercased().contains("pg-boilerplate")
        }
    }
}

struct ChapterWalkResult: Sendable {
    var tokens: [Token]
    var footnotes: [FootnoteDefinitionCollected]
    var noterefs: [NoterefCollected]
    var tables: [TableCollected]
    /// Element ids in the body → (spineIndex, insertion tokenIndex),
    /// used to resolve footnote backlinks to their reference anchor.
    var bodyIDPositions: [String: (spineIndex: Int, tokenIndex: Int)]
    var images: [ImageCollected]
    var verseBlocks: [VerseCollected]
}

/// Heuristics deciding what counts as a footnote definition, a notes
/// container, a reference marker and a backlink. The recognised patterns
/// are documented in the EpubKit README — they are deliberately layered
/// from strongest (EPUB 3 `epub:type`) to weakest (id shape).
enum FootnoteHeuristics {
    /// Parsed `epub:type` / `role` / `class` tokens for one element.
    /// Built once per visit so footnote heuristics do not re-split the
    /// same attribute lists several times (#126).
    struct AttributeLists {
        let types: [String]
        let roles: [String]
        let classes: [String]

        init(_ element: XMLElement) {
            types = element.tokens(attribute: "type", localName: true).map { $0.lowercased() }
            roles = element.tokens(attribute: "role").map { $0.lowercased() }
            classes = element.tokens(attribute: "class").map { $0.lowercased() }
        }
    }

    private static let contentTags: Set<String> = ["aside", "div", "section", "p", "li", "span", "td"]
    private static let definitionBlockTags: Set<String> = ["aside", "div", "section", "p", "li"]

    static func epubTypes(of element: XMLElement) -> [String] {
        AttributeLists(element).types
    }

    static func roles(of element: XMLElement) -> [String] {
        AttributeLists(element).roles
    }

    static func classes(of element: XMLElement) -> [String] {
        AttributeLists(element).classes
    }

    /// Plural notes containers (`<section epub:type="endnotes">`,
    /// `<div class="footnotes">`, `<ol class="endnotes">`): their
    /// children are definitions, they are not themselves one footnote.
    static func isNotesContainer(_ element: XMLElement) -> Bool {
        isNotesContainer(AttributeLists(element))
    }

    static func isNotesContainer(_ attributes: AttributeLists) -> Bool {
        if attributes.types.contains("footnotes") || attributes.types.contains("endnotes") { return true }
        if attributes.roles.contains("doc-footnotes") || attributes.roles.contains("doc-endnotes") { return true }
        if attributes.classes.contains("footnotes") || attributes.classes.contains("endnotes") { return true }
        return false
    }

    static func isBacklink(_ element: XMLElement) -> Bool {
        isBacklink(element, attributes: AttributeLists(element))
    }

    static func isBacklink(_ element: XMLElement, attributes: AttributeLists) -> Bool {
        if attributes.types.contains("backlink") { return true }
        if attributes.roles.contains("doc-backlink") || attributes.roles.contains("backlink") { return true }
        if attributes.classes.contains(where: { $0.contains("backlink") || $0.contains("backref") }) { return true }
        if element.name == "a" {
            let text = element.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
            if ["↩", "←", "↑", "↥", "⬆"].contains(text) { return true }
        }
        return false
    }

    /// Shape test for footnote ids: `fn1`, `fn-2`, `en3`, `footnote-1`,
    /// `endnote7`. Plain words that merely start with those letters
    /// (`english`, `fnord`) do not match because the remainder after the
    /// prefix must be empty, a separator+digit, or start with a digit.
    static func looksLikeFootnoteID(_ id: String) -> Bool {
        let lowered = id.lowercased()
        for prefix in ["footnote", "endnote", "fnote"] where lowered.hasPrefix(prefix) {
            let rest = lowered.dropFirst(prefix.count)
            if rest.isEmpty { return true }
            if let first = rest.first, first.isNumber { return true }
            if rest.first == "-" || rest.first == "_" {
                if rest.dropFirst().first?.isNumber == true { return true }
            }
            return false
        }
        for prefix in ["fn", "en"] where lowered.hasPrefix(prefix) {
            let rest = lowered.dropFirst(prefix.count)
            guard let first = rest.first else { return false }
            if first.isNumber { return true }
            if first == "-" || first == "_" {
                return rest.dropFirst().first?.isNumber == true
            }
            return false
        }
        return false
    }

    private static func hasSingleFootnoteHint(_ attributes: AttributeLists) -> Bool {
        if attributes.types.contains("footnote") || attributes.types.contains("endnote") { return true }
        if attributes.roles.contains("doc-footnote") || attributes.roles.contains("doc-endnote")
            || attributes.roles.contains("footnote") || attributes.roles.contains("endnote") { return true }
        for token in attributes.classes where token != "footnotes" && token != "endnotes" {
            if token.contains("footnote") || token.contains("endnote") { return true }
        }
        return false
    }

    /// Iterative (issue #86): explicit stack instead of recursion.
    static func subtreeContainsBacklink(_ element: XMLElement) -> Bool {
        var stack: [XMLElement] = []
        for child in element.children.reversed() {
            if case .element(let childElement) = child { stack.append(childElement) }
        }
        while let childElement = stack.popLast() {
            if isBacklink(childElement) { return true }
            for child in childElement.children.reversed() {
                if case .element(let nested) = child { stack.append(nested) }
            }
        }
        return false
    }

    /// Whether `element` begins a footnote definition (text excluded
    /// from the token stream). Layered, strongest first:
    /// 1. singular `epub:type=footnote|endnote`, `role=doc-footnote|…`,
    ///    or a footnote-ish class — on a content element;
    /// 2. inside a notes container: `<li>` items, footnote-shaped ids,
    ///    or blocks containing a backlink;
    /// 3. a footnote-shaped id on a block element (`<p id="fn1">`);
    /// 4. an `<aside>` with a footnote-shaped id / note class that
    ///    contains a backlink.
    static func isFootnoteDefinition(_ element: XMLElement, inNotesSection: Bool) -> Bool {
        isFootnoteDefinition(element, attributes: AttributeLists(element), inNotesSection: inNotesSection)
    }

    static func isFootnoteDefinition(
        _ element: XMLElement, attributes: AttributeLists, inNotesSection: Bool
    ) -> Bool {
        if isNotesContainer(attributes) { return false }
        let tag = element.name
        let id = element.attribute("id")
        let idMatches = id.map(looksLikeFootnoteID) ?? false

        if contentTags.contains(tag), hasSingleFootnoteHint(attributes) {
            return true
        }
        if inNotesSection, contentTags.contains(tag) {
            if tag == "li" { return true }
            if idMatches { return true }
            if definitionBlockTags.contains(tag), subtreeContainsBacklink(element) { return true }
        }
        if definitionBlockTags.contains(tag), idMatches {
            return true
        }
        if tag == "aside", idMatches || attributes.classes.contains(where: { $0.contains("note") }) {
            if subtreeContainsBacklink(element) { return true }
        }
        return false
    }

    /// Fallback anchor for `<sup>` markers: superscript content that is
    /// only a reference marker (digits and bracketing punctuation).
    static func isMarkerSuperscript(_ element: XMLElement) -> Bool {
        let text = element.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.contains(where: { $0.isNumber }) else { return false }
        return text.allSatisfy { character in
            character.isNumber || character.isWhitespace
                || "[](){}.,;:*†‡".contains(character)
        }
    }
}

/// Per-chapter DOM walk producing the token stream plus footnote/table/
/// image side data (SPEC §7.1 steps 3–5, §5).
///
/// The DOM is flattened to styled characters first, so a word split
/// across inline elements (`Hel<em>lo</em>`) still tokenises as one word,
/// taking the style of its first character.
final class ChapterWalker {
    private struct Environment {
        var isItalic = false
        var isBold = false
        var isHeading = false
        var inNotesSection = false
    }

    private let spineIndex: Int
    private let baseDirectory: String
    private let knownFootnoteIDs: Set<String>

    private var characters: [StyledCharacter] = []
    private var pendingSpace = false
    private var pendingParagraphStart = true // chapter start starts a block

    // Incremental token counting for O(1) insertion-point indices (see
    // `appendStyled`). A rescan per id/footnote/table would be quadratic
    // on real books (thousands of ids × chapter length).
    private var tokenCountSoFar = 0
    private var inGroup = false
    private var groupCounted = false
    private var pendingHyphenJoin = false

    private(set) var footnotes: [FootnoteDefinitionCollected] = []
    private(set) var noterefs: [NoterefCollected] = []
    private(set) var tables: [TableCollected] = []
    private(set) var bodyIDPositions: [String: (spineIndex: Int, tokenIndex: Int)] = [:]
    private(set) var images: [ImageCollected] = []
    private(set) var verseBlocks: [VerseCollected] = []

    // Verse/code line tracking (SPEC §5, issue #21). Explicit contexts
    // (`<pre>`, verse-classed containers) and a `<br>`-density heuristic
    // for unmarked line-broken blocks both record line-start token
    // indices while walking; `emitVerse` turns a finished context into
    // token line ranges.
    private struct VerseContext {
        var kind: VerseKind
        var startToken: Int
        var lineStarts: [Int]
    }
    private var verseStack: [VerseContext] = []
    private struct BlockFrame {
        var startToken: Int
        var lineStarts: [Int] = []
    }
    private var blockFrames: [BlockFrame] = []

    private func recordLineBoundary(includeFrames: Bool = true) {
        let index = currentTokenIndex()
        for i in verseStack.indices where verseStack[i].lineStarts.last != index {
            verseStack[i].lineStarts.append(index)
        }
        if includeFrames {
            for i in blockFrames.indices where blockFrames[i].lineStarts.last != index {
                blockFrames[i].lineStarts.append(index)
            }
        }
    }

    @discardableResult
    private func emitVerse(kind: VerseKind, startToken: Int, lineStarts: [Int], endToken: Int) -> Bool {
        var starts = lineStarts.filter { $0 >= startToken && $0 < endToken }
        if starts.first != startToken { starts.insert(startToken, at: 0) }
        var lines: [(start: Int, end: Int)] = []
        for (i, start) in starts.enumerated() {
            let end = i + 1 < starts.count ? starts[i + 1] : endToken
            if end > start { lines.append((start, end)) }
        }
        guard !lines.isEmpty else { return false }
        verseBlocks.append(VerseCollected(
            spineIndex: spineIndex, startTokenIndex: startToken, kind: kind, lines: lines))
        return true
    }

    /// `<br>`-density heuristic: a plain block broken into ≥3 short
    /// lines by `<br>` reads as verse, not prose (SPEC §5).
    private func emitHeuristicVerse(frame: BlockFrame, endToken: Int) {
        guard verseStack.isEmpty else { return }
        let lines = frame.lineStarts.filter { $0 > frame.startToken }
        guard lines.count >= 2, endToken > frame.startToken else { return }
        let appended = emitVerse(kind: .verse, startToken: frame.startToken,
                                 lineStarts: [frame.startToken] + lines, endToken: endToken)
        guard appended, let last = verseBlocks.last else { return }
        let total = last.lines.reduce(0) { $0 + ($1.end - $1.start) }
        let avg = Double(total) / Double(last.lines.count)
        if last.lines.count < 3 || avg > 14 { verseBlocks.removeLast() }
    }

    /// Drops verse blocks contained in a larger one (a `<div>` frame and
    /// its child `<p>` can both qualify); largest range wins.
    private func deduplicatedVerseBlocks() -> [VerseCollected] {
        let sorted = verseBlocks.sorted {
            let lhsLen = ($0.lines.last?.end ?? $0.startTokenIndex) - $0.startTokenIndex
            let rhsLen = ($1.lines.last?.end ?? $1.startTokenIndex) - $1.startTokenIndex
            return lhsLen != rhsLen ? lhsLen > rhsLen : $0.startTokenIndex < $1.startTokenIndex
        }
        var kept: [VerseCollected] = []
        for block in sorted {
            let end = block.lines.last?.end ?? block.startTokenIndex
            let overlaps = kept.contains {
                let keptEnd = $0.lines.last?.end ?? $0.startTokenIndex
                return block.startTokenIndex < keptEnd && $0.startTokenIndex < end
            }
            if !overlaps { kept.append(block) }
        }
        return kept.sorted { $0.startTokenIndex < $1.startTokenIndex }
    }

    init(spineIndex: Int, baseDirectory: String, knownFootnoteIDs: Set<String>) {
        self.spineIndex = spineIndex
        self.baseDirectory = baseDirectory
        self.knownFootnoteIDs = knownFootnoteIDs
    }

    func walk(document: XMLElement) -> ChapterWalkResult {
        walkIteratively(document: document)
        let (tokens, _) = ChapterTokenizer.makeTokens(from: characters, chapterIndex: spineIndex)
        return ChapterWalkResult(
            tokens: tokens,
            footnotes: footnotes,
            noterefs: noterefs,
            tables: tables,
            bodyIDPositions: bodyIDPositions,
            images: images,
            verseBlocks: deduplicatedVerseBlocks())
    }

    // MARK: - Character accumulation

    private func appendText(_ text: String, environment: Environment) {
        for character in text {
            // Soft hyphen, zero-width space and BOM never reach tokens.
            if character == "\u{00AD}" || character == "\u{200B}" || character == "\u{FEFF}" {
                continue
            }
            if character.isWhitespace {
                if !characters.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace {
                appendStyled(StyledCharacter(
                    character: " ", isItalic: false, isBold: false,
                    isHeading: environment.isHeading, isParagraphStart: false))
                pendingSpace = false
            }
            appendStyled(StyledCharacter(
                character: character,
                isItalic: environment.isItalic,
                isBold: environment.isBold,
                isHeading: environment.isHeading,
                isParagraphStart: pendingParagraphStart))
            pendingParagraphStart = false
        }
    }

    private func appendBoundary(paragraphStart: Bool = false) {
        if !characters.isEmpty { pendingSpace = true }
        if paragraphStart { pendingParagraphStart = true }
    }

    private func enterBlock() -> (savedPending: Bool, characterCount: Int) {
        let saved = (pendingParagraphStart, characters.count)
        pendingParagraphStart = true
        if !characters.isEmpty { pendingSpace = true }
        return saved
    }

    private func exitBlock(_ saved: (savedPending: Bool, characterCount: Int)) {
        if characters.count == saved.characterCount {
            pendingParagraphStart = saved.savedPending
        }
    }

    /// Appends one styled character while maintaining the incremental
    /// token count. Mirrors the final numbering rules: a group counts
    /// once its first letter/number lands (pure-punctuation groups —
    /// leading orphans that prepend, later orphans that merge back —
    /// never count), and a group following `alnum + "-" + space` whose
    /// first letter is lowercase is a hyphen-rejoined continuation of
    /// the previous counted group, not a new token.
    private func appendStyled(_ styled: StyledCharacter) {
        let character = styled.character
        if character.isWhitespace {
            // Record whether the group that just ended could rejoin the
            // next one across a line-break hyphen (exam- ple).
            pendingHyphenJoin = characters.count >= 2
                && characters[characters.count - 1].character == "-"
                && (characters[characters.count - 2].character.isLetter
                    || characters[characters.count - 2].character.isNumber)
            inGroup = false
            groupCounted = false
        } else {
            if !inGroup {
                inGroup = true
                if pendingHyphenJoin, character.isLetter, character.isLowercase {
                    groupCounted = true // merged token already counted
                } else {
                    groupCounted = false
                }
                pendingHyphenJoin = false
            }
            if !groupCounted, character.isLetter || character.isNumber {
                tokenCountSoFar += 1
                groupCounted = true
            }
        }
        characters.append(styled)
    }

    /// Insertion-point token index at the current position: the number
    /// of tokens started so far (the index the next token will have),
    /// maintained incrementally by ``appendStyled``.
    private func currentTokenIndex() -> Int {
        tokenCountSoFar
    }

    // MARK: - Tree walk (iterative, issue #86)

    /// One explicit-stack work item. `.exit` runs after an element's
    /// children, reproducing the block/verse teardown order of the old
    /// recursive walk (heuristic-verse emit before verse-context pop).
    private enum WalkTask {
        case text(String, Environment)
        case element(XMLElement, Environment)
        case exit(blockSaved: (savedPending: Bool, characterCount: Int)?, verseMarked: Bool)
    }

    /// Iterative chapter walk: an explicit stack replaces recursion, so
    /// document depth no longer maps to call-stack depth (issue #86).
    /// The DOM depth limit in `XMLDOMParser` is the first line of
    /// defence; this walk stays safe even for hand-built deep trees.
    /// Per-element handling below is the former recursive `walk`
    /// body verbatim, with `return` becoming `continue` and the
    /// descend-into-children step becoming stack pushes.
    private func walkIteratively(document: XMLElement) {
        var stack: [WalkTask] = []
        let rootEnvironment = Environment()
        for child in document.children.reversed() {
            switch child {
            case .text(let string):
                stack.append(.text(string, rootEnvironment))
            case .element(let childElement):
                stack.append(.element(childElement, rootEnvironment))
            }
        }
        while let task = stack.popLast() {
            switch task {
            case .text(let string, let environment):
                appendText(string, environment: environment)

            case .exit(let blockSaved, let verseMarked):
                if let blockSaved {
                    exitBlock(blockSaved)
                    let frame = blockFrames.removeLast()
                    emitHeuristicVerse(frame: frame, endToken: currentTokenIndex())
                }
                if verseMarked {
                    let context = verseStack.removeLast()
                    emitVerse(kind: context.kind, startToken: context.startToken,
                              lineStarts: context.lineStarts, endToken: currentTokenIndex())
                }

            case .element(let element, let environment):
                if let id = element.attribute("id"), !id.isEmpty, bodyIDPositions[id] == nil {
                    bodyIDPositions[id] = (spineIndex: spineIndex, tokenIndex: currentTokenIndex())
                }

                let tag = element.name
                if Self.skippedTags.contains(tag) || tag == "nav" { continue }
                // Project Gutenberg boilerplate (license header/footer blocks
                // produced by Ebookmaker): not book text, never RSVP'd.
                if GutenbergBoilerplate.isElement(element) { continue }
                // In-body contents listings (Gutenberg's `class="toc"` link
                // paragraphs): a table of contents printed inside the text
                // must not be read aloud as prose.
                if element.tokens(attribute: "class").contains(where: { $0.lowercased() == "toc" }),
                   element.firstDescendant(where: { $0.name == "a" }) != nil { continue }
                if isHidden(element) { continue }

                let attributes = FootnoteHeuristics.AttributeLists(element)
                var childEnvironment = environment
                if FootnoteHeuristics.isNotesContainer(attributes) {
                    childEnvironment.inNotesSection = true
                }

                if !FootnoteHeuristics.isNotesContainer(attributes),
                   FootnoteHeuristics.isFootnoteDefinition(
                    element, attributes: attributes, inNotesSection: environment.inNotesSection
                   ) {
                    collectFootnote(element)
                    continue
                }

                if FootnoteHeuristics.isBacklink(element, attributes: attributes) { continue }

                if tag == "table" {
                    let collected = collectTable(element)
                    tables.append(TableCollected(
                        spineIndex: spineIndex, tokenIndex: currentTokenIndex(),
                        rows: collected.rows, caption: collected.caption))
                    continue
                }

                if tag == "sup" {
                    let isMarkerSuperscript = FootnoteHeuristics.isMarkerSuperscript(element)
                    // Check for noteref semantics (epub:type="noteref", role="doc-noteref", or class containing "noteref")
                    let hasNoterefSemantics = attributes.types.contains("noteref")
                        || attributes.roles.contains("doc-noteref")
                        || attributes.classes.contains(where: { $0.contains("noteref") })
                    // Check for a known footnote anchor link
                    var hasKnownFootnoteAnchor = false
                    if let anchor = element.firstDescendant(where: { $0.name == "a" }),
                       let href = anchor.attribute("href") {
                        let fragment = EpubBookPath.splitFragment(href).fragment
                        if let fragment, knownFootnoteIDs.contains(fragment) {
                            noterefs.append(NoterefCollected(
                                fragment: fragment, spineIndex: spineIndex, tokenIndex: currentTokenIndex()))
                            hasKnownFootnoteAnchor = true
                        }
                    }
                    // Only suppress digit/punctuation-only <sup> when it is actually a footnote marker:
                    // links to a known footnote definition/anchor, OR carries noteref semantics.
                    // Otherwise tokenize its text normally (e.g. E=mc<sup>2</sup> keeps "2").
                    if isMarkerSuperscript && (hasKnownFootnoteAnchor || hasNoterefSemantics) {
                        continue
                    }
                    // Fall through: the sup's children will be tokenized normally
                }

                if tag == "a", let href = element.attribute("href") {
                    let fragment = EpubBookPath.splitFragment(href).fragment
                    if let fragment, isNoteref(attributes: attributes, fragment: fragment) {
                        noterefs.append(NoterefCollected(
                            fragment: fragment, spineIndex: spineIndex, tokenIndex: currentTokenIndex()))
                        continue
                    }
                }

                if tag == "img" {
                    if let src = element.attribute("src"), !src.isEmpty {
                        let resolved = EpubBookPath.resolve(baseDir: baseDirectory, href: src)
                        let alt = element.attribute("alt")?
                            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                        images.append(ImageCollected(
                            spineIndex: spineIndex, tokenIndex: currentTokenIndex(),
                            href: resolved, altText: (alt?.isEmpty == false) ? alt : nil))
                    }
                    appendBoundary()
                    continue
                }
                if tag == "br" {
                    recordLineBoundary()
                    appendBoundary(paragraphStart: true)
                    continue
                }
                if tag == "hr" {
                    appendBoundary(paragraphStart: true)
                    continue
                }

                if tag == "pre" {
                    // Preserved lines (SPEC §5): newline = new line + paragraph
                    // start for the next token; explicit code/verse context.
                    // Handled synchronously (its subtree walk is itself
                    // iterative, see `walkPreChildren`), so no exit task.
                    let kind: VerseKind = isVerseMarked(element) ? .verse : .code
                    let saved = enterBlock()
                    verseStack.append(VerseContext(kind: kind, startToken: currentTokenIndex(), lineStarts: [currentTokenIndex()]))
                    walkPreChildren(of: element, environment: environment)
                    let context = verseStack.removeLast()
                    emitVerse(kind: context.kind, startToken: context.startToken,
                              lineStarts: context.lineStarts, endToken: currentTokenIndex())
                    exitBlock(saved)
                    continue
                }

                var styled = childEnvironment
                if tag == "em" || tag == "i" { styled.isItalic = true }
                if tag == "strong" || tag == "b" { styled.isBold = true }
                let style = element.attribute("style")?.lowercased() ?? ""
                if styleIndicatesItalic(style) { styled.isItalic = true }
                if styleIndicatesBold(style) { styled.isBold = true }
                if isHeadingTag(tag) { styled.isHeading = true }

                let verseMarked = isVerseMarked(attributes)
                if verseMarked {
                    verseStack.append(VerseContext(kind: .verse, startToken: currentTokenIndex(), lineStarts: [currentTokenIndex()]))
                }
                var blockSaved: (savedPending: Bool, characterCount: Int)?
                if Self.blockTags.contains(tag) {
                    // A fresh block inside a verse context starts a new line;
                    // every block also opens a `<br>`-heuristic frame.
                    if !verseStack.isEmpty { recordLineBoundary(includeFrames: false) }
                    blockFrames.append(BlockFrame(startToken: currentTokenIndex()))
                    blockSaved = enterBlock()
                }
                // Exit runs after all children (pushed first, popped last).
                stack.append(.exit(blockSaved: blockSaved, verseMarked: verseMarked))
                for child in element.children.reversed() {
                    switch child {
                    case .text(let string):
                        stack.append(.text(string, styled))
                    case .element(let childElement):
                        stack.append(.element(childElement, styled))
                    }
                }
            }
        }
    }

    /// Explicit verse marking: verse/poetry classes or `epub:type`
    /// containing `poetry` (SPEC §5 detection, strongest signals only).
    internal func isVerseMarked(_ element: XMLElement) -> Bool {
        isVerseMarked(FootnoteHeuristics.AttributeLists(element))
    }

    private func isVerseMarked(_ attributes: FootnoteHeuristics.AttributeLists) -> Bool {
        if attributes.types.contains("poetry") { return true }
        return attributes.classes.contains {
            $0 == "verse" || $0.hasPrefix("verse-") || $0 == "poetry" || $0 == "poem"
        }
    }

    /// `<pre>` subtree walk: text newlines become line boundaries.
    /// Iterative (issue #86); document order is preserved by pushing
    /// children reversed onto the explicit stack.
    private func walkPreChildren(of element: XMLElement, environment: Environment) {
        var stack: [XMLNode] = []
        for child in element.children.reversed() { stack.append(child) }
        while let node = stack.popLast() {
            switch node {
            case .text(let string):
                let segments = string.components(separatedBy: "\n")
                for (i, segment) in segments.enumerated() {
                    if i > 0 {
                        recordLineBoundary()
                        appendBoundary(paragraphStart: true)
                    }
                    appendText(segment, environment: environment)
                }
            case .element(let childElement):
                if childElement.name == "br" {
                    recordLineBoundary()
                    appendBoundary(paragraphStart: true)
                } else {
                    for child in childElement.children.reversed() { stack.append(child) }
                }
            }
        }
    }

    /// Table grid extraction (issue #20): rows in document order,
    /// header/cell text whitespace-collapsed, `colspan` expanded so
    /// the grid stays rectangular. Nested tables flatten into the
    /// outer row text (rare; acceptable for a reader grid).
    private func collectTable(_ element: XMLElement) -> (rows: [[String]], caption: String?) {
        var rows: [[String]] = []
        var caption: String?
        // Iterative (issue #86): the explicit stack visits section
        // elements in the same document order the recursive `visit`
        // did (children pushed reversed, popped in order).
        var stack: [XMLElement] = []
        for child in element.elementChildren.reversed() { stack.append(child) }
        while let child = stack.popLast() {
            switch child.name {
            case "caption":
                if caption == nil {
                    let text = child.textContent
                    caption = text.isEmpty ? nil : text
                }
            case "tr":
                var row: [String] = []
                for cell in child.elementChildren where cell.name == "td" || cell.name == "th" {
                    // #255: clamp absurd colspan values so a tiny malformed
                    // chapter cannot hang or OOM the importer.
                    let span = min(
                        max(1, Int(cell.attribute("colspan") ?? "") ?? 1),
                        HTMLTextParser.maximumExpandedColumns
                    )
                    let text = cell.textContent
                    for _ in 0..<span { row.append(text) }
                }
                if !row.isEmpty { rows.append(row) }
            case "thead", "tbody", "tfoot":
                for nested in child.elementChildren.reversed() { stack.append(nested) }
            default:
                break
            }
        }
        return (rows, caption)
    }

    private func isNoteref(
        attributes: FootnoteHeuristics.AttributeLists, fragment: String
    ) -> Bool {
        if attributes.types.contains("noteref") { return true }
        if attributes.roles.contains("doc-noteref") { return true }
        if attributes.classes.contains(where: { $0.contains("noteref") }) { return true }
        return knownFootnoteIDs.contains(fragment)
    }

    private func isHidden(_ element: XMLElement) -> Bool {
        if element.attributes.keys.contains("hidden") { return true }
        guard let style = element.attribute("style")?.lowercased() else { return false }
        let compact = style.replacingOccurrences(of: " ", with: "")
        return compact.contains("display:none") || compact.contains("visibility:hidden")
    }

    private func styleIndicatesItalic(_ style: String) -> Bool {
        let compact = style.replacingOccurrences(of: " ", with: "")
        return compact.contains("font-style:italic") || compact.contains("font-style:oblique")
    }

    private func styleIndicatesBold(_ style: String) -> Bool {
        let compact = style.replacingOccurrences(of: " ", with: "")
        guard let range = compact.range(of: "font-weight:") else { return false }
        let remainder = compact[range.upperBound...]
        if remainder.hasPrefix("bold") || remainder.hasPrefix("bolder") { return true }
        var digits = ""
        for character in remainder {
            if character.isNumber { digits.append(character) } else { break }
        }
        if let weight = Int(digits), weight >= 600 { return true }
        return false
    }

    private func isHeadingTag(_ tag: String) -> Bool {
        ["h1", "h2", "h3", "h4", "h5", "h6"].contains(tag)
    }

    private static let skippedTags: Set<String> = [
        "script", "style", "head", "svg", "iframe", "object", "embed",
        "form", "input", "textarea", "select", "button", "noscript",
        "template", "title", "rt",
    ]

    private static let blockTags: Set<String> = [
        "p", "h1", "h2", "h3", "h4", "h5", "h6", "li", "blockquote",
        "div", "section", "article", "main", "pre", "figcaption",
        "dt", "dd", "address", "figure", "header", "footer", "aside",
    ]

    private static let footnoteTextSkippedTags: Set<String> = [
        "script", "style", "head", "svg", "iframe", "object", "embed", "table", "nav",
    ]

    private static let headingSearchSkippedTags: Set<String> = [
        "script", "style", "head", "svg", "table", "nav", "title",
        "iframe", "object", "form", "noscript", "template",
    ]

    // MARK: - Footnote extraction

    private func collectFootnote(_ element: XMLElement) {
        var pieces: [String] = []
        var backlinks: [String] = []
        collectFootnoteText(of: element, pieces: &pieces, backlinks: &backlinks)
        // Pieces already carry explicit spaces at block boundaries and
        // verbatim text elsewhere, so join with no separator: a word
        // split across inline markup must stay joined (issue #127).
        let text = pieces.joined()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        footnotes.append(FootnoteDefinitionCollected(
            elementId: element.attribute("id"),
            spineIndex: spineIndex,
            tokenIndex: currentTokenIndex(),
            text: text,
            backlinkFragments: backlinks))
    }

    /// Iterative (issue #86): `.exitBlock` work items reproduce the
    /// space-before-and-after a block element that the recursive walk
    /// emitted around its children.
    private func collectFootnoteText(of element: XMLElement, pieces: inout [String], backlinks: inout [String]) {
        enum Task {
            case node(XMLNode)
            case exitBlock
        }
        var stack: [Task] = []
        for child in element.children.reversed() { stack.append(.node(child)) }
        while let task = stack.popLast() {
            switch task {
            case .exitBlock:
                pieces.append(" ")
            case .node(let node):
                switch node {
                case .text(let string):
                    pieces.append(string)
                case .element(let childElement):
                    let tag = childElement.name
                    if Self.footnoteTextSkippedTags.contains(tag) { continue }
                    if FootnoteHeuristics.isBacklink(childElement) {
                        if tag == "a", let href = childElement.attribute("href"),
                           let fragment = EpubBookPath.splitFragment(href).fragment {
                            backlinks.append(fragment)
                        }
                        continue
                    }
                    if tag == "img" || tag == "br" || tag == "hr" {
                        pieces.append(" ")
                        continue
                    }
                    let isBlock = Self.blockTags.contains(tag)
                    if isBlock { pieces.append(" ") }
                    if isBlock { stack.append(.exitBlock) }
                    for child in childElement.children.reversed() { stack.append(.node(child)) }
                }
            }
        }
    }
}

extension ChapterWalker {
    /// Pre-scan: ids of every footnote definition in a chapter DOM, so
    /// reference markers can be recognised (and suppressed) even before
    /// the definition chapter has been walked.
    /// Iterative (issue #86): explicit stack carrying each element's
    /// in-notes-section flag, replacing the recursive pre-scan.
    static func footnoteDefinitionIDs(in document: XMLElement) -> Set<String> {
        var ids: Set<String> = []
        var stack: [(element: XMLElement, inNotesSection: Bool)] = [(element: document, inNotesSection: false)]
        while let task = stack.popLast() {
            let element = task.element
            let attributes = FootnoteHeuristics.AttributeLists(element)
            let isNotesContainer = FootnoteHeuristics.isNotesContainer(attributes)
            let notesForChildren = task.inNotesSection || isNotesContainer
            if !isNotesContainer,
               FootnoteHeuristics.isFootnoteDefinition(
                element, attributes: attributes, inNotesSection: task.inNotesSection
               ),
               let id = element.attribute("id"), !id.isEmpty {
                ids.insert(id)
            }
            for child in element.children.reversed() {
                if case .element(let childElement) = child {
                    stack.append((element: childElement, inNotesSection: notesForChildren))
                }
            }
        }
        return ids
    }

    /// First heading text outside skipped/footnote subtrees (the
    /// heading-fallback chapter title, SPEC §7.1 step 2).
    /// Iterative (issue #86): pre-order explicit-stack search with the
    /// same pruning as the old recursive `headingSearch`. An empty
    /// heading does not stop the search (matching the recursive
    /// version, where a nil from an empty heading let the parent move
    /// on to the next sibling); its own children are not searched.
    static func firstHeading(in document: XMLElement) -> String? {
        var stack: [(element: XMLElement, inNotesSection: Bool)] = [(element: document, inNotesSection: false)]
        while let task = stack.popLast() {
            let element = task.element
            if headingSearchSkippedTags.contains(element.name) { continue }
            if GutenbergBoilerplate.isElement(element) { continue }
            let attributes = FootnoteHeuristics.AttributeLists(element)
            let isNotesContainer = FootnoteHeuristics.isNotesContainer(attributes)
            if !isNotesContainer,
               FootnoteHeuristics.isFootnoteDefinition(
                element, attributes: attributes, inNotesSection: task.inNotesSection
               ) {
                continue
            }
            if ["h1", "h2", "h3", "h4", "h5", "h6"].contains(element.name) {
                let text = element.textContent
                if !text.isEmpty { return text }
                continue
            }
            let notesForChildren = task.inNotesSection || isNotesContainer
            for child in element.children.reversed() {
                if case .element(let childElement) = child {
                    stack.append((element: childElement, inNotesSection: notesForChildren))
                }
            }
        }
        return nil
    }
}
