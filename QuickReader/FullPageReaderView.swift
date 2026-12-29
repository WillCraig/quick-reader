import RsvpEngine
import SwiftUI
import UIKit

// Full-Page reader (SPEC §5): block-based rendering — headings,
// paragraphs, verse/code lines, inline images and real table grids —
// with true pagination (§5/issue #18: measured greedy pages, swipe or
// buttons, no mid-word breaks), tap-to-enlarge images (#19), tables as
// tables (#20), preserved verse lines (#21) and long-press dictionary
// lookup (#22).
//
// Position stays token-based (§4.2): the built text/ranges below are
// unchanged for RSVP sync; pages are derived from the token stream and
// never stored. Non-text blocks (image/table) carry an empty token
// range at their insertion point so highlighting/scroll sync is never
// disturbed.

public struct FullPageContent: Sendable {
    public var built: ChapterTextBuilder.Built
    public var tokens: [Token]
    /// Footnotes anchored in this chapter (for the † token segments).
    public var footnotes: [FootnoteRef]
    /// tokenIndex -> footnote text, built once with the chapter (#118).
    public var footnoteByToken: [Int: String]
    /// Ordered render blocks: text runs split at paragraph/heading/
    /// verse boundaries, with image/table insertions at their tokens.
    public var blocks: [ContentBlock]
    /// Cheap layout identity computed once at build (#118). Callers
    /// must not hash `built.text` on every body evaluation.
    public var signature: String

    public static func build(chapterTokens: [Token], footnotes: [FootnoteRef], tableMarkers: [TokenCacheFile.TableMarker], chapterIndex: Int, imagePlacements: [TokenCacheFile.ImagePlacementData] = [], verseBlocks: [TokenCacheFile.VerseBlockData] = []) -> FullPageContent {
        let base = ChapterTextBuilder.build(tokens: chapterTokens)
        var text = base.text
        var ranges = base.ranges

        // Footnote daggers after anchored tokens (process back-to-front so
        // offsets stay valid).
        let notes = footnotes.filter { $0.chapterIndex == chapterIndex && chapterTokens.indices.contains($0.tokenIndex) }
            .sorted { $0.tokenIndex > $1.tokenIndex }
        for note in notes {
            let anchorEnd = ranges[note.tokenIndex].upperBound
            let dagger = "†"
            let nsText = text as NSString
            text = nsText.replacingCharacters(in: NSRange(location: anchorEnd, length: 0), with: dagger)
            ranges = ranges.enumerated().map { idx, r in
                idx > note.tokenIndex ? (r.lowerBound + 1)..<(r.upperBound + 1) : r
            }
        }

        let chapterImages = imagePlacements.filter { $0.chapterIndex == chapterIndex }
        let chapterTables = tableMarkers.filter { $0.chapterIndex == chapterIndex }
        let chapterVerses = verseBlocks.filter { $0.chapterIndex == chapterIndex }
        let blocks = ContentBlockBuilder.build(
            tokens: chapterTokens,
            tables: chapterTables,
            images: chapterImages,
            verses: chapterVerses)
        let sortedNotes = notes.sorted { $0.tokenIndex < $1.tokenIndex }
        let footnoteByToken = Dictionary(sortedNotes.map { ($0.tokenIndex, $0.text) }, uniquingKeysWith: { first, _ in first })
        // Hash the chapter once at build. Body reads this stored string
        // instead of hashing `built.text` on every layout pass (#118).
        let signature = "\(chapterIndex)|\(text.hashValue)|\(chapterTokens.count)|\(blocks.count)|\(sortedNotes.count)"

        return FullPageContent(
            built: ChapterTextBuilder.Built(text: text, ranges: ranges),
            tokens: chapterTokens,
            footnotes: sortedNotes,
            footnoteByToken: footnoteByToken,
            blocks: blocks,
            signature: signature)
    }

    public func tokenIndex(forCharacterOffset offset: Int) -> Int? {
        ChapterTextBuilder.tokenIndex(forCharacterOffset: offset, in: built)
    }
    public func characterRange(ofToken tokenIndex: Int) -> Range<Int>? {
        built.ranges.indices.contains(tokenIndex) ? built.ranges[tokenIndex] : nil
    }
}

// MARK: - Content blocks (§5 block model)

/// One render unit. Text blocks own their token span; image/table
/// blocks sit at an empty insertion span so token sync is untouched.
/// `tableRowRange` is set only on pagination fragments of a table.
public struct ContentBlock: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case heading([Token])
        case paragraph([Token])
        case verse(kind: String, lines: [[Token]])
        case image(TokenCacheFile.ImagePlacementData)
        case table(TokenCacheFile.TableMarker)
    }

    public var kind: Kind
    public var tokenRange: Range<Int>
    public var tableRowRange: Range<Int>?

    public init(kind: Kind, tokenRange: Range<Int>, tableRowRange: Range<Int>? = nil) {
        self.kind = kind
        self.tokenRange = tokenRange
        self.tableRowRange = tableRowRange
    }

    public var firstTokenIndex: Int { tokenRange.lowerBound }
    public var isTable: Bool { if case .table = kind { return true }; return false }
}

public enum ContentBlockBuilder {
    /// Splits a chapter's tokens into blocks in reading order,
    /// inserting images/tables at their token insertion points and
    /// keeping detected verse/code runs as single line blocks.
    public static func build(tokens: [Token],
                             tables: [TokenCacheFile.TableMarker],
                             images: [TokenCacheFile.ImagePlacementData],
                             verses: [TokenCacheFile.VerseBlockData]) -> [ContentBlock] {
        let count = tokens.count
        // Non-text insertions keyed by clamped token index; images
        // before tables at the same point (reading-order producers put
        // figures before tables at a shared boundary in practice).
        var insertions: [Int: [ContentBlock.Kind]] = [:]
        for image in images.sorted(by: { $0.tokenIndex < $1.tokenIndex }) {
            insertions[min(max(image.tokenIndex, 0), count), default: []].append(.image(image))
        }
        for table in tables.sorted(by: { $0.tokenIndex < $1.tokenIndex }) {
            insertions[min(max(table.tokenIndex, 0), count), default: []].append(.table(table))
        }
        let insertionIndices = Set(insertions.keys)
        // Sorted once; flush walks a cursor so each key is visited in
        // order without re-sorting on every block boundary (#119).
        let sortedInsertionKeys = insertionIndices.sorted()
        var nextInsertion = 0

        // Validated verse blocks by start token (lines clamped/dropped).
        var verseByStart: [Int: TokenCacheFile.VerseBlockData] = [:]
        var verseEndByStart: [Int: Int] = [:]
        for verse in verses.sorted(by: { $0.startTokenIndex < $1.startTokenIndex }) {
            let lines = verse.lines.compactMap { line -> TokenCacheFile.VerseBlockData.LineSpan? in
                let start = min(max(line.start, 0), count), end = min(max(line.end, 0), count)
                return end > start ? .init(start: start, end: end) : nil
            }
            guard let first = lines.first, let last = lines.last else { continue }
            let cleaned = TokenCacheFile.VerseBlockData(
                chapterIndex: verse.chapterIndex, startTokenIndex: first.start,
                kind: verse.kind, lines: lines)
            verseByStart[first.start] = cleaned
            verseEndByStart[first.start] = last.end
        }

        var blocks: [ContentBlock] = []
        func flushInsertions(upTo index: Int) {
            while nextInsertion < sortedInsertionKeys.count,
                  sortedInsertionKeys[nextInsertion] <= index {
                let key = sortedInsertionKeys[nextInsertion]
                for kind in insertions[key, default: []] {
                    blocks.append(ContentBlock(kind: kind, tokenRange: key..<key))
                }
                nextInsertion += 1
            }
        }

        var i = 0
        while i < count {
            flushInsertions(upTo: i)
            if let verse = verseByStart[i], let end = verseEndByStart[i] {
                let lines = verse.lines.map { Array(tokens[$0.start..<$0.end]) }
                blocks.append(ContentBlock(kind: .verse(kind: verse.kind, lines: lines), tokenRange: i..<end))
                // Verse consumes [i, end) in one jump, so interior keys
                // are never visited as `i`. Attach those insertions to
                // the verse by emitting them immediately after it (#119).
                flushInsertions(upTo: end - 1)
                i = end
                continue
            }
            if tokens[i].isHeading {
                var j = i + 1
                while j < count, tokens[j].isHeading, verseByStart[j] == nil, !insertionIndices.contains(j) {
                    j += 1
                }
                blocks.append(ContentBlock(kind: .heading(Array(tokens[i..<j])), tokenRange: i..<j))
                i = j
                continue
            }
            var j = i + 1
            while j < count, !tokens[j].isParagraphStart, !tokens[j].isHeading,
                  verseByStart[j] == nil, !insertionIndices.contains(j) {
                j += 1
            }
            blocks.append(ContentBlock(kind: .paragraph(Array(tokens[i..<j])), tokenRange: i..<j))
            i = j
        }
        flushInsertions(upTo: count)
        return blocks
    }
}

// MARK: - Pagination (§5, issue #18)

/// Pure greedy paginator over pre-measured block heights: a block that
/// cannot fit joins the next page whole (never split mid-word); an
/// oversize block sits alone on its page (callers pre-fragment text
/// blocks with ``BlockPaginator/fragment(_:width:fontSize:pageHeight:)``).
public enum BlockPaginator {
    public static func pages(blockHeights: [Double], pageHeight: Double, spacing: Double) -> [Range<Int>] {
        guard !blockHeights.isEmpty, pageHeight > 0 else { return [] }
        var pages: [Range<Int>] = []
        var start = 0
        var used = 0.0
        for index in blockHeights.indices {
            let height = blockHeights[index]
            if index > start, used + spacing + height > pageHeight + 0.5 {
                pages.append(start..<index)
                start = index
                used = 0
            }
            used += (index == start ? height : spacing + height)
        }
        pages.append(start..<blockHeights.count)
        return pages
    }

    /// Index of the page containing `tokenIndex` (clamped to ends;
    /// image/table insertion points resolve to their page by range).
    public static func pageIndex(containing tokenIndex: Int, in blocks: [ContentBlock], pages: [Range<Int>]) -> Int {
        guard !pages.isEmpty, !blocks.isEmpty else { return 0 }
        if let block = blockIndex(containing: tokenIndex, in: blocks) {
            if let page = pages.firstIndex(where: { $0.contains(block) }) { return page }
        }
        // Token past the last text block: last page.
        return pages.count - 1
    }

    public static func blockIndex(containing tokenIndex: Int, in blocks: [ContentBlock]) -> Int? {
        if let exact = blocks.firstIndex(where: { $0.tokenRange.contains(tokenIndex) }) { return exact }
        // Empty-range insertions / end-of-chapter: nearest block at or
        // before the token.
        return blocks.lastIndex(where: { $0.firstTokenIndex <= tokenIndex }) ?? blocks.indices.first
    }

    /// Splits blocks taller than one page into page-sized fragments
    /// (paragraphs/headings by tokens, verse by lines, tables by row
    /// groups) so no page ever needs mid-word surgery (§5). All
    /// measuring uses the selected §10 font (`fontName`, #30) so pages
    /// break where the rendered text actually wraps.
    public static func fragment(_ blocks: [ContentBlock], width: Double, fontSize: Double, pageHeight: Double, fontName: String = "SF Pro") -> [ContentBlock] {
        var out: [ContentBlock] = []
        for block in blocks {
            let height = BlockMeasurer.height(of: block, width: width, fontSize: fontSize, maxHeight: pageHeight, fontName: fontName)
            guard height > pageHeight else { out.append(block); continue }
            switch block.kind {
            case .heading(let tokens):
                out.append(contentsOf: fragmentText(tokens, isHeading: true, block: block, width: width, fontSize: fontSize, pageHeight: pageHeight, fontName: fontName))
            case .paragraph(let tokens):
                out.append(contentsOf: fragmentText(tokens, isHeading: false, block: block, width: width, fontSize: fontSize, pageHeight: pageHeight, fontName: fontName))
            case .verse(let kind, let lines):
                let lineHeights = lines.map { line in
                    BlockMeasurer.verseLineHeight(line, kind: kind, width: width, fontSize: fontSize, fontName: fontName)
                }
                var prefix = [0.0]
                prefix.reserveCapacity(lineHeights.count + 1)
                for height in lineHeights { prefix.append(prefix[prefix.count - 1] + height) }
                var start = 0
                while start < lines.count {
                    let end = fittingEnd(start: start, count: lines.count) { range in
                        verseSliceHeight(prefix: prefix, range: range) <= pageHeight
                    }
                    let slice = Array(lines[start..<end])
                    let first = slice.first?.first?.tokenIndex ?? block.tokenRange.lowerBound
                    let lastEnd = (slice.last?.last?.tokenIndex ?? first) + 1
                    out.append(ContentBlock(kind: .verse(kind: kind, lines: slice), tokenRange: first..<max(first + 1, lastEnd)))
                    start = end
                }
            case .table(let marker):
                let rows = marker.rows
                var start = 0
                while start < rows.count {
                    // Slice column count can change as rows are added, so
                    // measure the candidate slice (same as the old scan)
                    // and binary-search the fitting end (#118).
                    let end = fittingEnd(start: start, count: rows.count) { range in
                        BlockMeasurer.tableHeight(rows: Array(rows[range]), width: width, fontSize: fontSize, fontName: fontName) <= pageHeight
                    }
                    out.append(ContentBlock(kind: .table(marker), tokenRange: block.tokenRange, tableRowRange: start..<end))
                    start = end
                }
                if rows.isEmpty { out.append(block) }
            case .image:
                out.append(block) // height capped at render/measure time
            }
        }
        return out
    }

    private static func fragmentText(_ tokens: [Token], isHeading: Bool, block: ContentBlock, width: Double, fontSize: Double, pageHeight: Double, fontName: String) -> [ContentBlock] {
        var out: [ContentBlock] = []
        var start = 0
        while start < tokens.count {
            // Binary search the longest prefix that still fits (#118).
            // Prefix height is monotonic in token count, so this matches
            // the old greedy scan without remeasuring every growing slice.
            let end = fittingEnd(start: start, count: tokens.count) { range in
                BlockMeasurer.textHeight(tokens: tokens[range], isHeading: isHeading, width: width, fontSize: fontSize, fontName: fontName) <= pageHeight
            }
            let slice = Array(tokens[start..<end])
            let first = slice.first?.tokenIndex ?? block.tokenRange.lowerBound
            let lastEnd = (slice.last?.tokenIndex ?? first) + 1
            out.append(ContentBlock(kind: isHeading ? .heading(slice) : .paragraph(slice),
                                    tokenRange: first..<max(first + 1, lastEnd)))
            start = end
        }
        return out
    }

    /// Largest `end` in `(start, count]` whose `start..<end` slice fits.
    /// Always returns at least `start + 1` so a single overflowing unit
    /// still occupies its own fragment (§5: never drop content).
    private static func fittingEnd(start: Int, count: Int, fits: (Range<Int>) -> Bool) -> Int {
        let minEnd = start + 1
        guard minEnd < count else { return count }
        if !fits(start..<minEnd) { return minEnd }
        if fits(start..<count) { return count }
        var best = minEnd
        var low = minEnd + 1
        var high = count - 1
        while low <= high {
            let mid = low + (high - low) / 2
            if fits(start..<mid) {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best
    }

    private static func verseSliceHeight(prefix: [Double], range: Range<Int>) -> Double {
        let count = range.count
        guard count > 0 else { return 0 }
        return (prefix[range.upperBound] - prefix[range.lowerBound]) + Double(count - 1) * 2
    }
}

// MARK: - Block measurement (pagination heights)

/// UIKit text measurement mirroring the SwiftUI render metrics
/// (selected §10 font via `qrFont`, 0.35 line spacing, 0.7 paragraph
/// spacing, 20pt side insets handled by the caller's content width).
/// `fontName` defaults to "SF Pro" so pre-#30 call sites/tests keep
/// compiling; production paging always passes the selected font (#30).
enum BlockMeasurer {
    static let blockSpacing: Double = 14

    static func paragraphStyle(fontSize: Double) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = fontSize * 0.35
        style.paragraphSpacing = fontSize * 0.7
        return style
    }

    static func textHeight(_ text: String, font: UIFont, width: Double, fontSize: Double) -> Double {
        guard !text.isEmpty, width > 0 else { return fontSize * 1.4 }
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font,
            .paragraphStyle: paragraphStyle(fontSize: fontSize),
        ])
        let rect = attributed.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        return ceil(rect.height)
    }

    static func textHeight(tokens: ArraySlice<Token>, isHeading: Bool, width: Double, fontSize: Double, fontName: String) -> Double {
        if isHeading {
            let font = qrFont(name: fontName, size: CGFloat(fontSize * 1.4), weight: .bold)
            return textHeight(tokens.map(\.text).joined(separator: " "), font: font, width: width, fontSize: fontSize * 1.4)
        }
        let font = qrFont(name: fontName, size: CGFloat(fontSize), weight: .regular)
        return textHeight(tokens.map(\.text).joined(separator: " "), font: font, width: width, fontSize: fontSize)
    }

    static func verseLineHeight(_ line: [Token], kind: String, width: Double, fontSize: Double, fontName: String) -> Double {
        let font: UIFont = kind == "code"
            ? UIFont.monospacedSystemFont(ofSize: fontSize * 0.9, weight: .regular)
            : qrFont(name: fontName, size: CGFloat(fontSize), weight: .regular)
        return textHeight(line.map(\.text).joined(separator: " "), font: font, width: width, fontSize: fontSize)
    }

    static func height(of block: ContentBlock, width: Double, fontSize: Double, maxHeight: Double, fontName: String = "SF Pro") -> Double {
        switch block.kind {
        case .heading(let tokens):
            return textHeight(tokens: tokens[...], isHeading: true, width: width, fontSize: fontSize, fontName: fontName)
        case .paragraph(let tokens):
            return textHeight(tokens: tokens[...], isHeading: false, width: width, fontSize: fontSize, fontName: fontName)
        case .verse(let kind, let lines):
            var total = 0.0
            for line in lines {
                total += verseLineHeight(line, kind: kind, width: width, fontSize: fontSize, fontName: fontName)
            }
            return total + Double(max(0, lines.count - 1)) * 2
        case .image(let placement):
            return imageHeight(placement: placement, width: width, maxHeight: maxHeight)
        case .table(let marker):
            let range = block.tableRowRange ?? 0..<marker.rows.count
            let rows = Array(marker.rows[range])
            return tableHeight(rows: rows, width: width, fontSize: fontSize, fontName: fontName) + (marker.caption == nil ? 0 : fontSize * 1.6)
        }
    }

    static func imageHeight(placement: TokenCacheFile.ImagePlacementData, width: Double, maxHeight: Double) -> Double {
        guard let data = placement.data, let image = DecodedImageCache.image(for: data), image.size.width > 0 else {
            return max(90, width * 0.25) // placeholder/caption block
        }
        let fitted = width * image.size.height / image.size.width
        let cap = maxHeight.isFinite ? maxHeight : .greatestFiniteMagnitude
        return min(fitted, cap)
    }

    static func tableRowHeight(_ row: [String], columnCount: Int, width: Double, fontName: String) -> Double {
        let cellWidth = max(110, width / Double(max(1, columnCount))) - 12
        let cellFont = qrFont(name: fontName, size: 13, weight: .regular)
        var rowHeight = 0.0
        for cell in row {
            let rect = (cell as NSString).boundingRect(
                with: CGSize(width: cellWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: cellFont], context: nil)
            rowHeight = max(rowHeight, ceil(rect.height))
        }
        return rowHeight + 12 // cell padding
    }

    static func tableHeight(rows: [[String]], width: Double, fontSize: Double, fontName: String = "SF Pro") -> Double {
        guard !rows.isEmpty else { return fontSize * 2 }
        let columns = max(1, rows.map(\.count).max() ?? 1)
        var total = 0.0
        for row in rows {
            total += tableRowHeight(row, columnCount: columns, width: width, fontName: fontName)
        }
        return total
    }
}

/// Decode each image payload once and reuse it for measurement and
/// rendering (#118). `UIImage(data:)` in `body` re-decoded on every pass.
/// NSCache is thread-safe; the lock keeps Swift 6 shared-state checks happy.
final class DecodedImageCache: @unchecked Sendable {
    static let shared = DecodedImageCache()

    private let lock = NSLock()
    private let cache: NSCache<NSData, UIImage> = {
        let cache = NSCache<NSData, UIImage>()
        cache.countLimit = 64
        return cache
    }()

    static func image(for data: Data) -> UIImage? {
        shared.image(for: data)
    }

    private func image(for data: Data) -> UIImage? {
        let key = data as NSData
        lock.lock()
        if let cached = cache.object(forKey: key) {
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard let image = UIImage(data: data) else { return nil }
        lock.lock()
        cache.setObject(image, forKey: key)
        lock.unlock()
        return image
    }
}

// MARK: - Dictionary lookup (§5, issue #22)

/// Pure term cleaning for dictionary lookup: strip surrounding
/// punctuation/quotes, require at least one letter and two characters
/// (single letters and pure numbers have no useful definition entry).
public enum DictionaryTerm {
    public static func term(from word: String) -> String? {
        let stripped = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’()[]{}<>«».,;:!?…—–-"))
        guard stripped.count >= 2, stripped.contains(where: { $0.isLetter }) else { return nil }
        return stripped
    }
}

// MARK: - Verse line stepping (§5, issue #21)

/// Line-stepping over detected verse blocks: from any token inside a
/// block, the next step lands on the following line's first token
/// (nil past the last line — the caller falls back to normal advance,
/// which exits the block).
public enum VerseLineStepper {
    public static func verseBlock(containing tokenIndex: Int, chapterIndex: Int, in blocks: [TokenCacheFile.VerseBlockData]) -> TokenCacheFile.VerseBlockData? {
        blocks.first { block in
            guard block.chapterIndex == chapterIndex,
                  let first = block.lines.first, let last = block.lines.last else { return false }
            return tokenIndex >= first.start && tokenIndex < last.end
        }
    }

    public static func nextLineStart(after tokenIndex: Int, chapterIndex: Int, in blocks: [TokenCacheFile.VerseBlockData]) -> Int? {
        guard let block = verseBlock(containing: tokenIndex, chapterIndex: chapterIndex, in: blocks) else { return nil }
        let currentLineStart = block.lines.last(where: { $0.start <= tokenIndex })?.start ?? block.startTokenIndex
        return block.lines.first(where: { $0.start > currentLineStart })?.start
    }
}

// MARK: - Token flow layout (per-token tap/long-press targets)

/// Left-to-right wrapping layout: one subview per token, so paragraph
/// text keeps true per-word gestures (tap = position, long-press =
/// dictionary, highlighted token background) while wrapping normally.
struct FlowLayout: Layout {
    var horizontalSpacing: CGFloat = 5
    var verticalSpacing: CGFloat = 6

    struct Cache {
        var sizes: [CGSize] = []
        var width: CGFloat?
        var rows: [[(index: Int, size: CGSize)]] = []
        var height: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(sizes: subviews.map { $0.sizeThatFits(.unspecified) })
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        cache.width = nil
        cache.rows = []
        cache.height = 0
    }

    private func ensureRows(width: CGFloat, cache: inout Cache) {
        if cache.width == width { return }
        var lines: [[(index: Int, size: CGSize)]] = []
        var current: [(index: Int, size: CGSize)] = []
        var used: CGFloat = 0
        for (index, size) in cache.sizes.enumerated() {
            let needed = current.isEmpty ? size.width : used + horizontalSpacing + size.width
            if !current.isEmpty, needed > width {
                lines.append(current)
                current = [(index, size)]
                used = size.width
            } else {
                current.append((index, size))
                used = needed
            }
        }
        if !current.isEmpty { lines.append(current) }
        var height: CGFloat = 0
        for (i, line) in lines.enumerated() {
            height += (line.map(\.size.height).max() ?? 0) + (i > 0 ? verticalSpacing : 0)
        }
        cache.width = width
        cache.rows = lines
        cache.height = height
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = proposal.width ?? 0
        ensureRows(width: width, cache: &cache)
        return CGSize(width: width, height: cache.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        ensureRows(width: bounds.width, cache: &cache)
        var y = bounds.minY
        for line in cache.rows {
            let lineHeight = line.map(\.size.height).max() ?? 0
            var x = bounds.minX
            for entry in line {
                subviews[entry.index].place(
                    at: CGPoint(x: x, y: y), proposal: ProposedViewSize(entry.size))
                x += entry.size.width + horizontalSpacing
            }
            y += lineHeight + verticalSpacing
        }
    }
}

// MARK: - Block rendering

private struct BlockContentView: View {
    var block: ContentBlock
    var fontSize: CGFloat
    /// §10 page font: applied to heading/paragraph/verse/table text and
    /// (via BlockMeasurer in BlockPaginator) to pagination measurement.
    var fontName: String = "SF Pro"
    var textColorHex: String = ""

    /// Theme text color (§10/#31) for every block element — tokens,
    /// footnote daggers, captions, table cells. Empty hex (previews
    /// only; ReaderView always passes the palette) falls back to the
    /// dynamic label color.
    private var themeTextColor: Color {
        Color(uiColor(hex: textColorHex, fallback: .label))
    }
    private var themeSecondaryColor: Color { themeTextColor.opacity(0.65) }
    var highlightToken: Int?
    /// tokenIndex -> footnote text († segments).
    var footnoteByToken: [Int: String]
    var imageMaxHeight: Double
    var onTapToken: (Int) -> Void
    var onLongPressToken: (Token) -> Void
    var onFootnote: (String) -> Void
    var onImageTap: (UIImage) -> Void

    var body: some View {
        switch block.kind {
        case .heading(let tokens):
            tokenFlow(tokens, font: Font(qrFont(name: fontName, size: fontSize * 1.4, weight: .bold)), spacing: fontSize * 0.5)
        case .paragraph(let tokens):
            tokenFlow(tokens, font: Font(qrFont(name: fontName, size: fontSize)), spacing: fontSize * 0.35)
        case .verse(let kind, let lines):
            VStack(alignment: .leading, spacing: 2) {
                ForEach(lines.indices, id: \.self) { lineIndex in
                    tokenFlow(lines[lineIndex],
                              font: kind == "code" ? .system(size: fontSize * 0.9, design: .monospaced) : Font(qrFont(name: fontName, size: fontSize)),
                              spacing: fontSize * 0.2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .image(let placement):
            imageBlock(placement)
        case .table(let marker):
            tableBlock(marker)
        }
    }

    private func tokenFont(base: Font, token: Token) -> Font {
        var font = base
        if token.isItalic { font = font.italic() }
        if token.isBold { font = font.weight(.bold) }
        return font
    }

    @ViewBuilder
    private func tokenFlow(_ tokens: [Token], font: Font, spacing: CGFloat) -> some View {
        FlowLayout(horizontalSpacing: 5, verticalSpacing: spacing) {
            ForEach(tokens, id: \.tokenIndex) { token in
                HStack(spacing: 0) {
                    Text(token.text)
                        .font(tokenFont(base: font, token: token))
                        .foregroundStyle(themeTextColor)
                        .background(token.tokenIndex == highlightToken
                                    ? Color.yellow.opacity(0.45) : Color.clear)
                        .fixedSize(horizontal: true, vertical: false)
                        .onTapGesture { onTapToken(token.tokenIndex) }
                        .onLongPressGesture(minimumDuration: 0.35) { onLongPressToken(token) }
                        // [a11y #36] Each word is one VoiceOver element:
                        // its text as the label, gestures named in the hint.
                        .accessibilityLabel(token.text)
                        .accessibilityHint("Tap to set the reading place here. Long press for a dictionary definition")
                        .accessibilityAddTraits(.isButton)
                    if let note = footnoteByToken[token.tokenIndex] {
                        Text("†")
                            .font(font)
                            .foregroundStyle(themeSecondaryColor)
                            .fixedSize(horizontal: true, vertical: false)
                            .onTapGesture { onFootnote(note) }
                            .accessibilityLabel("Footnote") // [a11y #36]
                            .accessibilityHint("Shows the footnote for the preceding word")
                            .accessibilityAddTraits(.isButton) // [a11y #36]
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func imageBlock(_ placement: TokenCacheFile.ImagePlacementData) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let data = placement.data, let uiImage = DecodedImageCache.image(for: data) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: imageMaxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .onTapGesture { onImageTap(uiImage) }
                    .accessibilityLabel(placement.altText ?? "Illustration")
                    .accessibilityHint("Tap to enlarge") // [a11y #36]
                    .accessibilityAddTraits(.isButton) // [a11y #36]
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "photo")
                    Text(placement.altText ?? "Image unavailable")
                        .font(.caption)
                }
                .foregroundStyle(themeSecondaryColor)
                .frame(maxWidth: .infinity, minHeight: 90)
                .background(themeTextColor.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            if let alt = placement.altText, !alt.isEmpty, placement.data != nil {
                Text(alt)
                    .font(.caption)
                    .foregroundStyle(themeSecondaryColor)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func tableBlock(_ marker: TokenCacheFile.TableMarker) -> some View {
        let range = block.tableRowRange ?? 0..<marker.rows.count
        let rows = Array(marker.rows[range])
        VStack(alignment: .leading, spacing: 6) {
            if let caption = marker.caption, !caption.isEmpty {
                Text(caption)
                    .font(Font(qrFont(name: fontName, size: fontSize * 0.85, weight: .semibold)))
                    .foregroundStyle(themeTextColor)
            }
            if rows.isEmpty {
                Text("[Table — no readable rows]").font(.caption).foregroundStyle(themeSecondaryColor)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                        ForEach(rows.indices, id: \.self) { rowIndex in
                            let isHeader = (range.lowerBound + rowIndex) == 0
                            GridRow {
                                ForEach(rows[rowIndex].indices, id: \.self) { cellIndex in
                                    Text(rows[rowIndex][cellIndex])
                                        .font(Font(qrFont(name: fontName, size: 13, weight: isHeader ? .semibold : .regular)))
                                        .foregroundStyle(themeTextColor)
                                        .frame(minWidth: 110, alignment: .leading)
                                        .padding(6)
                                        .background(isHeader ? themeTextColor.opacity(0.08) : Color.clear)
                                        .border(themeTextColor.opacity(0.35), width: 0.5)
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Dictionary host (§5, issue #22)

/// System dictionary (`UIReferenceLibraryViewController`, offline)
/// wrapped for SwiftUI. Availability is checked by the caller via
/// `dictionaryHasDefinition(forTerm:)`; no definition → graceful alert.
private struct DictionaryHost: UIViewControllerRepresentable {
    var term: String
    func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        UIReferenceLibraryViewController(term: term)
    }
    func updateUIViewController(_ uiViewController: UIReferenceLibraryViewController, context: Context) {}
}

// MARK: - Scroll-mode first-visible tracking

private struct BlockTopPreferenceKey: PreferenceKey {
    static let defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

// MARK: - Pagination landing (#236)

/// Paginated Full Page reuses one view across chapter changes, so
/// `@State` paging anchors survive TOC/search jumps. Landing after
/// re-pagination must ignore the previous chapter's `anchorToken`
/// when `highlightToken` did not change (Contents sets 0; a search
/// hit can repeat the same token index). Same-chapter layout changes
/// still keep the current page anchor for §5 RSVP sync.
struct FullPagePaginationLanding: Equatable, Sendable {
    var landedChapterIndex: Int?
    var highlightToken: Int?
    var anchorToken: Int?
    var targetToken: Int?

    /// Token to land on at first appearance (#244): an explicit
    /// highlight/search target wins, otherwise the restored reading
    /// position (`highlightToken` is nil when opening directly in Full
    /// Page), otherwise chapter start.
    static func initialToken(highlightToken: Int?, initialToken: Int?) -> Int {
        max(0, highlightToken ?? initialToken ?? 0)
    }

    /// Parent `highlightToken` changed (RSVP jump, TOC, or search).
    mutating func applyHighlight(_ token: Int?) {
        highlightToken = token
        targetToken = token
        if let token {
            anchorToken = token
        }
    }

    /// Sync the parent's highlight before re-pagination. A parent that
    /// opened directly in Full Page still has `nil` here (#244); keep
    /// the restored initial landing token in that case.
    mutating func syncParentHighlight(_ token: Int?) {
        guard let token else { return }
        highlightToken = token
    }

    /// Page turns update the visible-word anchor only; highlight stays put.
    mutating func applyPageTurn(firstVisibleToken: Int) {
        anchorToken = firstVisibleToken
    }

    /// Token to land on after measuring pages for `chapterIndex`.
    mutating func tokenAfterPagination(chapterIndex: Int) -> Int {
        let chapterChanged = landedChapterIndex != chapterIndex
        let token: Int
        if chapterChanged {
            token = highlightToken ?? 0
            anchorToken = token
            targetToken = highlightToken
        } else {
            token = anchorToken ?? highlightToken ?? targetToken ?? 0
        }
        landedChapterIndex = chapterIndex
        return token
    }
}

// MARK: - SwiftUI wrapper with TOC + search + pagination (§5)

struct FullPageReaderView: View {
    var content: FullPageContent
    var chapterTitles: [String]
    var chapterIndex: Int
    var fontSize: CGFloat
    /// §10/§11 page font + theme (#30/#31): BlockContentView rendering,
    /// BlockMeasurer/BlockPaginator pagination measurement, and the page
    /// background all consume these — changing font/theme re-paginates
    /// (layout signature below includes fontName).
    var fontName: String = "SF Pro"
    var backgroundHex: String = ""
    var textColorHex: String = ""
    /// §10 in-app brightness (#31): device-specific, not synced (§11),
    /// so plain @AppStorage local defaults — never the system brightness.
    @AppStorage(SettingsKeys.fullPageBrightness) private var fullPageBrightness = SettingsDefaults.fullPageBrightness
    @State private var showsBrightness = false
    var isPaginated: Bool
    var highlightToken: Int?
    /// Saved/restored token for the first landing when `highlightToken`
    /// is nil (opening directly in Full Page, #244).
    var initialToken: Int? = nil
    var onPositionChange: (Int) -> Void // tokenIndex within chapter
    var onJumpToRSVP: (Int) -> Void
    var onSelectChapter: (Int) -> Void
    var searchResults: [BookPosition]
    var onSearch: (String) -> Void
    /// Submit searches immediately; typed queries go through `onSearch`.
    var onSearchSubmit: (String) -> Void = { _ in }
    var onJumpToPosition: (BookPosition) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion // [a11y #36] §12

    @State private var showsTOC = false
    @State private var showsSearch = false
    @State private var searchText = ""
    @State private var footnoteText: String?
    @State private var firstVisibleToken: Int = 0
    // Pagination state (§5/#18). Landing policy lives in
    // `FullPagePaginationLanding` so chapter jumps stay unit-testable (#236).
    @State private var currentPage = 0
    @State private var paginationLanding = FullPagePaginationLanding()
    @State private var suppressPageReport = false
    @State private var layoutSignature = ""
    @State private var pageBlocks: [ContentBlock] = []
    @State private var pages: [Range<Int>] = []
    // Dictionary (#22) + image enlargement (#19)
    @State private var dictionaryTerm: String?
    @State private var noDefinitionTerm: String?
    @State private var enlargedImage: UIImage?
    @State private var enlargedScale: CGFloat = 1
    // Scroll mode (§5 continuous)
    @State private var hasScrolled = false
    @State private var lastReportedToken: Int?

    var body: some View {
        VStack(spacing: 0) {
        GeometryReader { proxy in
            let width = max(200, proxy.size.width - 40)
            let height = max(240, proxy.size.height - 24)
            let signature = "\(Int(proxy.size.width))x\(Int(proxy.size.height))|\(Int(fontSize))|\(content.signature)|\(fontName)|\(backgroundHex)|\(textColorHex)"
            ScrollViewReader { scrollProxy in
                Group {
                    if content.blocks.isEmpty {
                        ContentUnavailableView("No text in this chapter", systemImage: "doc.text")
                    } else if isPaginated, !pages.isEmpty, layoutSignature == signature {
                        paginatedView(pageHeight: height)
                    } else {
                        scrollView(width: width, pageHeight: height, proxy: scrollProxy)
                    }
                }
            }
            // §10 in-app brightness (#31): dim overlay over the reading
            // surface only (toolbar/panels stay readable); system
            // brightness is never touched. Not in the layout signature —
            // dimming must not re-paginate.
            .overlay {
                Color.black
                    .opacity(InAppBrightness.overlayOpacity(forBrightness: fullPageBrightness))
                    .allowsHitTesting(false)
            }
            .task(id: signature) {
                guard isPaginated else { return }
                let measured = await measurePages(width: width, height: height)
                guard !Task.isCancelled else { return }
                pageBlocks = measured.0
                pages = measured.1
                layoutSignature = signature
                landAfterPagination(blocks: measured.0, pages: measured.1)
            }
            .onChange(of: highlightToken) { _, new in
                paginationLanding.applyHighlight(new)
                guard let new else { return }
                if isPaginated, !pages.isEmpty {
                    landOnPage(BlockPaginator.pageIndex(containing: new, in: pageBlocks, pages: pages))
                }
            }
            .onChange(of: currentPage) { _, page in
                guard pages.indices.contains(page) else {
                    // Consume any armed suppression so it cannot stick (#109).
                    suppressPageReport = false
                    return
                }
                let firstBlock = pageBlocks.indices.contains(pages[page].lowerBound) ? pageBlocks[pages[page].lowerBound] : nil
                let token = firstBlock?.firstTokenIndex ?? 0
                firstVisibleToken = token
                paginationLanding.applyPageTurn(firstVisibleToken: token)
                if suppressPageReport {
                    suppressPageReport = false
                } else {
                    onPositionChange(token)
                }
            }
        }
        if showsBrightness { brightnessPanel }
        if showsSearch { searchPanel }
        }
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button { showsTOC = true } label: { Label("Contents", systemImage: "list.bullet") }
                    .accessibilityHint("Open the chapter list") // [a11y #36]
                Button { showsSearch.toggle() } label: { Label("Search", systemImage: "magnifyingglass") }
                    .accessibilityHint("Search this book's text") // [a11y #36]
                    .accessibilityValue(showsSearch ? "Search panel open" : "Search panel closed") // [a11y #36]
                Button { showsBrightness.toggle() } label: { Label("Brightness", systemImage: "sun.max") }
                    .accessibilityLabel("Brightness")
                Spacer()
                if isPaginated, !pages.isEmpty {
                    Button { if currentPage > 0 { currentPage -= 1 } } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(currentPage <= 0)
                    .accessibilityLabel("Previous page")
                    .accessibilityHint("Go to page \(currentPage) of \(pages.count)") // [a11y #36]
                    Text("Page \(currentPage + 1) of \(pages.count)")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("Page \(currentPage + 1) of \(pages.count)") // [a11y #36]
                    Button { if currentPage < pages.count - 1 { currentPage += 1 } } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(currentPage >= pages.count - 1)
                    .accessibilityLabel("Next page")
                    .accessibilityHint("Go to page \(currentPage + 2) of \(pages.count)") // [a11y #36]
                    Spacer()
                }
                Button("RSVP from here") {
                    onJumpToRSVP(firstVisibleToken)
                }
                .accessibilityHint("Switch to RSVP at the first visible word of this page") // [a11y #36]
                .disabled(content.tokens.isEmpty)
            }
        }
        .background(backgroundHex.isEmpty ? Color.clear : Color(uiColor(hex: backgroundHex, fallback: .systemBackground)))
        .sheet(isPresented: Binding(get: { showsTOC }, set: { showsTOC = $0 })) {
            tocSheet
        }
        .sheet(isPresented: Binding(get: { dictionaryTerm != nil }, set: { if !$0 { dictionaryTerm = nil } })) {
            if let dictionaryTerm {
                DictionaryHost(term: dictionaryTerm)
                    .ignoresSafeArea()
            }
        }
        .alert("Footnote", isPresented: Binding(get: { footnoteText != nil }, set: { if !$0 { footnoteText = nil } })) {
            Button("Done", role: .cancel) { footnoteText = nil }
        } message: {
            Text(footnoteText ?? "")
        }
        .alert("No definition", isPresented: Binding(get: { noDefinitionTerm != nil }, set: { if !$0 { noDefinitionTerm = nil } })) {
            Button("OK", role: .cancel) { noDefinitionTerm = nil }
        } message: {
            Text("No dictionary definition for “\(noDefinitionTerm ?? "")” on this device. The system dictionary may not be downloaded yet (Settings → General → Dictionary).")
        }
        .fullScreenCover(isPresented: Binding(get: { enlargedImage != nil }, set: { if !$0 { enlargedImage = nil; enlargedScale = 1 } })) {
            if let enlargedImage { imageZoomView(enlargedImage) }
        }
        .onAppear {
            let token = FullPagePaginationLanding.initialToken(
                highlightToken: highlightToken,
                initialToken: initialToken
            )
            paginationLanding.applyHighlight(token)
            firstVisibleToken = token
        }
    }

    /// Off-main measurement + fragmentation + greedy paging (§18), all
    /// in the selected §10 font (#30).
    private func measurePages(width: Double, height: Double) async -> ([ContentBlock], [Range<Int>]) {
        let blocks: [ContentBlock] = content.blocks
        let fontSizeValue: Double = Double(fontSize)
        let pageHeight: Double = Double(height)
        let contentWidth: Double = width
        let selectedFont = fontName
        return await Task.detached(priority: .utility) { () -> ([ContentBlock], [Range<Int>]) in
            let fragments: [ContentBlock] = BlockPaginator.fragment(
                blocks, width: contentWidth, fontSize: fontSizeValue, pageHeight: pageHeight, fontName: selectedFont)
            let heights: [Double] = fragments.map { block in
                BlockMeasurer.height(of: block, width: contentWidth, fontSize: fontSizeValue, maxHeight: pageHeight, fontName: selectedFont)
            }
            let pages: [Range<Int>] = BlockPaginator.pages(
                blockHeights: heights, pageHeight: pageHeight, spacing: BlockMeasurer.blockSpacing)
            return (fragments, pages)
        }.value
    }

    /// Lands on `page` without echoing a position change (re-pagination /
    /// highlight sync). Suppression is armed only when the page actually
    /// changes: SwiftUI never fires `onChange(of: currentPage)` for an
    /// unchanged value, so arming it unconditionally would leave the flag
    /// set and swallow the next real page turn (#109).
    private func landOnPage(_ page: Int) {
        guard page != currentPage else { return }
        suppressPageReport = true
        currentPage = page
    }

    /// After re-pagination, land on the chapter jump target when the
    /// chapter changed; otherwise keep the current page anchor (§5/#236).
    private func landAfterPagination(blocks: [ContentBlock], pages: [Range<Int>]) {
        paginationLanding.syncParentHighlight(highlightToken)
        let chapterChanged = paginationLanding.landedChapterIndex != chapterIndex
        let token = paginationLanding.tokenAfterPagination(chapterIndex: chapterIndex)
        if chapterChanged {
            firstVisibleToken = token
        }
        landOnPage(BlockPaginator.pageIndex(containing: token, in: blocks, pages: pages))
    }

    private func scrollToToken(_ token: Int, proxy: ScrollViewProxy) {
        guard let block = block(containingToken: token, in: content.blocks) else { return }
        // [a11y #36] §12: jump without animation under Reduce Motion.
        if reduceMotion { proxy.scrollTo(block.firstTokenIndex, anchor: .top) }
        else { withAnimation { proxy.scrollTo(block.firstTokenIndex, anchor: .top) } }
    }

    // MARK: Paginated (§18): TabView pages, swipe + buttons, instant turns

    private func paginatedView(pageHeight: CGFloat) -> some View {
        TabView(selection: $currentPage) {
            ForEach(pages.indices, id: \.self) { page in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: BlockMeasurer.blockSpacing) {
                        ForEach(Array(pageBlocks[pages[page]].enumerated()), id: \.offset) { _, block in
                            blockView(block, imageMaxHeight: Double(pageHeight))
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .tag(page)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        // §10 theme background (#31): paginated pages must not fall back
        // to the system background behind light/dark/other themes.
        .background(backgroundHex.isEmpty ? Color.clear : Color(uiColor(hex: backgroundHex, fallback: .systemBackground)))
    }

    // MARK: Continuous scroll (§5 alternative per book)

    private func scrollView(width: Double, pageHeight: CGFloat, proxy: ScrollViewProxy) -> some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: BlockMeasurer.blockSpacing) {
                ForEach(content.blocks.indices, id: \.self) { index in
                    blockView(content.blocks[index], imageMaxHeight: Double(pageHeight) * 0.8)
                        .id(content.blocks[index].firstTokenIndex)
                        .background {
                            GeometryReader { blockProxy in
                                Color.clear.preference(
                                    key: BlockTopPreferenceKey.self,
                                    value: [index: blockProxy.frame(in: .named("fpScroll")).minY])
                            }
                        }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .coordinateSpace(name: "fpScroll")
        .onScrollPhaseChange { _, phase in
            if phase != .idle { hasScrolled = true }
        }
        .onPreferenceChange(BlockTopPreferenceKey.self) { tops in
            guard hasScrolled, !content.blocks.isEmpty else { return }
            // Topmost block at/below the viewport top = first visible.
            let visible = tops.filter { $0.value >= -20 }.sorted { $0.value < $1.value }
            guard let top = visible.first, content.blocks.indices.contains(top.key) else { return }
            let token = content.blocks[top.key].firstTokenIndex
            firstVisibleToken = token
            if lastReportedToken != token {
                lastReportedToken = token
                onPositionChange(token)
            }
        }
        .onChange(of: highlightToken) { _, new in
            guard let new else { return }
            scrollToToken(new, proxy: proxy)
        }
        .onChange(of: chapterIndex) { _, _ in
            // Chapter reuse can leave highlightToken unchanged (#236).
            scrollToToken(highlightToken ?? 0, proxy: proxy)
        }
        .onAppear {
            // Scroll mode has no page-landing pass, so land once here (#244).
            scrollToToken(FullPagePaginationLanding.initialToken(
                highlightToken: highlightToken,
                initialToken: initialToken
            ), proxy: proxy)
        }
    }

    private func block(containingToken token: Int, in blocks: [ContentBlock]) -> ContentBlock? {
        guard let index = BlockPaginator.blockIndex(containing: token, in: blocks) else { return nil }
        return blocks[index]
    }

    private func blockView(_ block: ContentBlock, imageMaxHeight: Double) -> some View {
        BlockContentView(
            block: block,
            fontSize: fontSize,
            fontName: fontName,
            textColorHex: textColorHex,
            highlightToken: highlightToken,
            footnoteByToken: content.footnoteByToken,
            imageMaxHeight: imageMaxHeight,
            onTapToken: { token in
                firstVisibleToken = token
                paginationLanding.anchorToken = token
                onPositionChange(token)
            },
            onLongPressToken: { lookup($0) },
            onFootnote: { footnoteText = $0 },
            onImageTap: { enlargedImage = $0 }
        )
    }

    // MARK: Dictionary lookup (#22)

    private func lookup(_ token: Token) {
        guard let term = DictionaryTerm.term(from: token.text) else { return }
        if UIReferenceLibraryViewController.dictionaryHasDefinition(forTerm: term) {
            dictionaryTerm = term
        } else {
            noDefinitionTerm = term
        }
    }

    // MARK: Image enlargement (#19)

    private func imageZoomView(_ image: UIImage) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ScrollView([.horizontal, .vertical], showsIndicators: false) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(enlargedScale)
            }
            .simultaneousGesture(MagnifyGesture()
                .onChanged { enlargedScale = min(max($0.magnification, 1), 5) })
            .onTapGesture(count: 2) { enlargedScale = 1 }
            Button {
                enlargedImage = nil
            } label: {
                Image(systemName: "xmark.circle.fill").font(.title)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .padding()
            .accessibilityLabel("Close")
            .accessibilityHint("Close the enlarged image") // [a11y #36]
        }
    }

    // MARK: TOC + search (§5)

    /// §10 in-app brightness panel (#31): local @AppStorage value,
    /// clamped by `InAppBrightness`; affects the dim overlay only.
    private var brightnessPanel: some View {
        HStack(spacing: 8) {
            Image(systemName: "sun.min")
            Slider(value: Binding(
                get: { fullPageBrightness },
                set: { fullPageBrightness = InAppBrightness.clamped($0) }
            ), in: InAppBrightness.minimum...InAppBrightness.maximum, step: 0.05)
                .accessibilityLabel("Brightness")
                .accessibilityValue("\(Int(InAppBrightness.clamped(fullPageBrightness) * 100))%")
            Image(systemName: "sun.max")
            Text("\(Int(InAppBrightness.clamped(fullPageBrightness) * 100))%")
                .font(.caption).foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding()
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private var tocSheet: some View {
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
                    // [a11y #36] Title + current-state as one combined row.
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(idx == chapterIndex
                        ? "\(chapterTitles[idx]), current chapter"
                        : chapterTitles[idx])
                    .accessibilityHint("Go to this chapter")
                    .accessibilityAddTraits(idx == chapterIndex ? [.isSelected] : [])
                }
            }
            .navigationTitle("Contents")
        }
        .presentationDetents([.medium, .large])
    }

    private var searchPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Search in book", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search in book") // [a11y #36]
                    .accessibilityHint("Type at least two characters; results appear below")
                    .onSubmit { onSearchSubmit(searchText) }
                    .onChange(of: searchText) { _, v in
                        // Always report the query so a drop below two
                        // characters can cancel an in-flight search (#121).
                        onSearch(v)
                    }
                if !searchText.isEmpty {
                    Text("\(searchResults.count) result\(searchResults.count == 1 ? "" : "s")")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("\(searchResults.count) result\(searchResults.count == 1 ? "" : "s")") // [a11y #36]
                }
            }
            if !searchResults.isEmpty {
                List(searchResults.prefix(50), id: \.self) { pos in
                    Button {
                        onJumpToPosition(pos)
                    } label: {
                        Text("Chapter \(pos.chapterIndex + 1), word \(pos.tokenIndex + 1)")
                    }
                    .accessibilityLabel("Chapter \(pos.chapterIndex + 1), word \(pos.tokenIndex + 1)") // [a11y #36]
                    .accessibilityHint("Go to this search result")
                }
                .frame(maxHeight: 180)
            }
        }
        .padding()
        .background(Color(uiColor: .secondarySystemBackground))
    }
}
