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
}

struct ChapterWalkResult: Sendable {
    var tokens: [Token]
    var text: String
    var footnotes: [FootnoteDefinitionCollected]
    var noterefs: [NoterefCollected]
    var tables: [TableCollected]
    /// Element ids in the body → (spineIndex, insertion tokenIndex),
    /// used to resolve footnote backlinks to their reference anchor.
    var bodyIDPositions: [String: (spineIndex: Int, tokenIndex: Int)]
    var imageHrefs: [String]
}

/// Heuristics deciding what counts as a footnote definition, a notes
/// container, a reference marker and a backlink. The recognised patterns
/// are documented in the EpubKit README — they are deliberately layered
/// from strongest (EPUB 3 `epub:type`) to weakest (id shape).
enum FootnoteHeuristics {
    static func epubTypes(of element: XMLElement) -> [String] {
        element.tokens(attribute: "type", localName: true).map { $0.lowercased() }
    }

    static func roles(of element: XMLElement) -> [String] {
        element.tokens(attribute: "role").map { $0.lowercased() }
    }

    static func classes(of element: XMLElement) -> [String] {
        element.tokens(attribute: "class").map { $0.lowercased() }
    }

    /// Plural notes containers (`<section epub:type="endnotes">`,
    /// `<div class="footnotes">`, `<ol class="endnotes">`): their
    /// children are definitions, they are not themselves one footnote.
    static func isNotesContainer(_ element: XMLElement) -> Bool {
        let types = epubTypes(of: element)
        if types.contains("footnotes") || types.contains("endnotes") { return true }
        let roles = roles(of: element)
        if roles.contains("doc-footnotes") || roles.contains("doc-endnotes") { return true }
        let classes = classes(of: element)
        if classes.contains("footnotes") || classes.contains("endnotes") { return true }
        return false
    }

    static func isBacklink(_ element: XMLElement) -> Bool {
        if epubTypes(of: element).contains("backlink") { return true }
        let roles = roles(of: element)
        if roles.contains("doc-backlink") || roles.contains("backlink") { return true }
        let classes = classes(of: element)
        if classes.contains(where: { $0.contains("backlink") || $0.contains("backref") }) { return true }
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

    private static func hasSingleFootnoteHint(_ element: XMLElement) -> Bool {
        let types = epubTypes(of: element)
        if types.contains("footnote") || types.contains("endnote") { return true }
        let roles = roles(of: element)
        if roles.contains("doc-footnote") || roles.contains("doc-endnote")
            || roles.contains("footnote") || roles.contains("endnote") { return true }
        for token in classes(of: element) where token != "footnotes" && token != "endnotes" {
            if token.contains("footnote") || token.contains("endnote") { return true }
        }
        return false
    }

    static func subtreeContainsBacklink(_ element: XMLElement) -> Bool {
        for child in element.children {
            if case .element(let childElement) = child {
                if isBacklink(childElement) { return true }
                if subtreeContainsBacklink(childElement) { return true }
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
        if isNotesContainer(element) { return false }
        let tag = element.name
        let contentTags: Set<String> = ["aside", "div", "section", "p", "li", "span", "td"]
        let blockTags: Set<String> = ["aside", "div", "section", "p", "li"]
        let id = element.attribute("id")
        let idMatches = id.map(looksLikeFootnoteID) ?? false

        if contentTags.contains(tag), hasSingleFootnoteHint(element) {
            return true
        }
        if inNotesSection, contentTags.contains(tag) {
            if tag == "li" { return true }
            if idMatches { return true }
            if blockTags.contains(tag), subtreeContainsBacklink(element) { return true }
        }
        if blockTags.contains(tag), idMatches {
            return true
        }
        if tag == "aside", idMatches || classes(of: element).contains(where: { $0.contains("note") }) {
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
    private(set) var imageHrefs: [String] = []

    init(spineIndex: Int, baseDirectory: String, knownFootnoteIDs: Set<String>) {
        self.spineIndex = spineIndex
        self.baseDirectory = baseDirectory
        self.knownFootnoteIDs = knownFootnoteIDs
    }

    func walk(document: XMLElement) -> ChapterWalkResult {
        walkChildren(of: document, environment: Environment())
        let (tokens, text) = ChapterTokenizer.makeTokens(from: characters, chapterIndex: spineIndex)
        return ChapterWalkResult(
            tokens: tokens,
            text: text,
            footnotes: footnotes,
            noterefs: noterefs,
            tables: tables,
            bodyIDPositions: bodyIDPositions,
            imageHrefs: imageHrefs)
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

    // MARK: - Tree walk

    private func walkChildren(of element: XMLElement, environment: Environment) {
        for child in element.children {
            switch child {
            case .text(let string):
                appendText(string, environment: environment)
            case .element(let childElement):
                walk(childElement, environment: environment)
            }
        }
    }

    private func walk(_ element: XMLElement, environment: Environment) {
        if let id = element.attribute("id"), !id.isEmpty, bodyIDPositions[id] == nil {
            bodyIDPositions[id] = (spineIndex: spineIndex, tokenIndex: currentTokenIndex())
        }

        let tag = element.name
        let skippedTags: Set<String> = [
            "script", "style", "head", "svg", "iframe", "object", "embed",
            "form", "input", "textarea", "select", "button", "noscript",
            "template", "title", "rt",
        ]
        if skippedTags.contains(tag) || tag == "nav" { return }
        if isHidden(element) { return }

        var childEnvironment = environment
        if FootnoteHeuristics.isNotesContainer(element) {
            childEnvironment.inNotesSection = true
        }

        if !FootnoteHeuristics.isNotesContainer(element),
           FootnoteHeuristics.isFootnoteDefinition(element, inNotesSection: environment.inNotesSection) {
            collectFootnote(element)
            return
        }

        if FootnoteHeuristics.isBacklink(element) { return }

        if tag == "table" {
            tables.append(TableCollected(spineIndex: spineIndex, tokenIndex: currentTokenIndex()))
            return
        }

        if tag == "sup", FootnoteHeuristics.isMarkerSuperscript(element) {
            if let anchor = element.firstDescendant(where: { $0.name == "a" }),
               let href = anchor.attribute("href") {
                let fragment = EpubBookPath.splitFragment(href).fragment
                if let fragment, knownFootnoteIDs.contains(fragment) {
                    noterefs.append(NoterefCollected(
                        fragment: fragment, spineIndex: spineIndex, tokenIndex: currentTokenIndex()))
                }
            }
            return
        }

        if tag == "a", let href = element.attribute("href") {
            let fragment = EpubBookPath.splitFragment(href).fragment
            if let fragment, isNoteref(element, fragment: fragment) {
                noterefs.append(NoterefCollected(
                    fragment: fragment, spineIndex: spineIndex, tokenIndex: currentTokenIndex()))
                return
            }
        }

        if tag == "img" {
            if let src = element.attribute("src"), !src.isEmpty {
                imageHrefs.append(EpubBookPath.resolve(baseDir: baseDirectory, href: src))
            }
            appendBoundary()
            return
        }
        if tag == "br" || tag == "hr" {
            appendBoundary(paragraphStart: true)
            return
        }

        var styled = childEnvironment
        if tag == "em" || tag == "i" { styled.isItalic = true }
        if tag == "strong" || tag == "b" { styled.isBold = true }
        let style = element.attribute("style")?.lowercased() ?? ""
        if styleIndicatesItalic(style) { styled.isItalic = true }
        if styleIndicatesBold(style) { styled.isBold = true }
        if isHeadingTag(tag) { styled.isHeading = true }

        if blockTags.contains(tag) {
            let saved = enterBlock()
            walkChildren(of: element, environment: styled)
            exitBlock(saved)
        } else {
            walkChildren(of: element, environment: styled)
        }
    }

    private func isNoteref(_ element: XMLElement, fragment: String) -> Bool {
        if FootnoteHeuristics.epubTypes(of: element).contains("noteref") { return true }
        if FootnoteHeuristics.roles(of: element).contains("doc-noteref") { return true }
        if FootnoteHeuristics.classes(of: element).contains(where: { $0.contains("noteref") }) { return true }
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

    private var blockTags: Set<String> {
        [
            "p", "h1", "h2", "h3", "h4", "h5", "h6", "li", "blockquote",
            "div", "section", "article", "main", "pre", "figcaption",
            "dt", "dd", "address", "figure", "header", "footer", "aside",
        ]
    }

    // MARK: - Footnote extraction

    private func collectFootnote(_ element: XMLElement) {
        var pieces: [String] = []
        var backlinks: [String] = []
        collectFootnoteText(of: element, pieces: &pieces, backlinks: &backlinks)
        let text = pieces.joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        footnotes.append(FootnoteDefinitionCollected(
            elementId: element.attribute("id"),
            spineIndex: spineIndex,
            tokenIndex: currentTokenIndex(),
            text: text,
            backlinkFragments: backlinks))
    }

    private func collectFootnoteText(of element: XMLElement, pieces: inout [String], backlinks: inout [String]) {
        for child in element.children {
            switch child {
            case .text(let string):
                pieces.append(string)
            case .element(let childElement):
                let tag = childElement.name
                let skipped: Set<String> = ["script", "style", "head", "svg", "iframe", "object", "embed", "table", "nav"]
                if skipped.contains(tag) { continue }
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
                if blockTags.contains(tag) { pieces.append(" ") }
                collectFootnoteText(of: childElement, pieces: &pieces, backlinks: &backlinks)
                if blockTags.contains(tag) { pieces.append(" ") }
            }
        }
    }
}

extension ChapterWalker {
    /// Pre-scan: ids of every footnote definition in a chapter DOM, so
    /// reference markers can be recognised (and suppressed) even before
    /// the definition chapter has been walked.
    static func footnoteDefinitionIDs(in document: XMLElement) -> Set<String> {
        var ids: Set<String> = []
        collectDefinitionIDs(in: document, inNotesSection: false, into: &ids)
        return ids
    }

    private static func collectDefinitionIDs(in element: XMLElement, inNotesSection: Bool, into ids: inout Set<String>) {
        let notesForChildren = inNotesSection || FootnoteHeuristics.isNotesContainer(element)
        if !FootnoteHeuristics.isNotesContainer(element),
           FootnoteHeuristics.isFootnoteDefinition(element, inNotesSection: inNotesSection),
           let id = element.attribute("id"), !id.isEmpty {
            ids.insert(id)
        }
        for child in element.children {
            if case .element(let childElement) = child {
                collectDefinitionIDs(in: childElement, inNotesSection: notesForChildren, into: &ids)
            }
        }
    }

    /// First heading text outside skipped/footnote subtrees (the
    /// heading-fallback chapter title, SPEC §7.1 step 2).
    static func firstHeading(in document: XMLElement) -> String? {
        headingSearch(in: document, inNotesSection: false)
    }

    private static func headingSearch(in element: XMLElement, inNotesSection: Bool) -> String? {
        let skipped: Set<String> = [
            "script", "style", "head", "svg", "table", "nav", "title",
            "iframe", "object", "form", "noscript", "template",
        ]
        if skipped.contains(element.name) { return nil }
        if !FootnoteHeuristics.isNotesContainer(element),
           FootnoteHeuristics.isFootnoteDefinition(element, inNotesSection: inNotesSection) {
            return nil
        }
        let notesForChildren = inNotesSection || FootnoteHeuristics.isNotesContainer(element)
        if ["h1", "h2", "h3", "h4", "h5", "h6"].contains(element.name) {
            let text = element.textContent
            return text.isEmpty ? nil : text
        }
        for child in element.children {
            if case .element(let childElement) = child,
               let found = headingSearch(in: childElement, inNotesSection: notesForChildren) {
                return found
            }
        }
        return nil
    }
}
