import Foundation
import PDFKit
import CoreGraphics

#if canImport(AppKit)
import AppKit
typealias PdfPlatformFont = NSFont
#elseif canImport(UIKit)
import UIKit
typealias PdfPlatformFont = UIFont
#endif

/// A single extracted line of text with its page-space bounds.
/// Coordinates are PDF page space (origin bottom-left, y up) for PDFKit
/// lines, and a normalised 1000×1000 space for Vision OCR lines.
struct ExtractedLine {
    var text: String
    var bounds: CGRect
    var pageRect: CGRect
    var pageIndex: Int
    var isBold: Bool
    var isItalic: Bool
    /// False when PDFKit gave no usable bounds; ordering then falls back
    /// to extraction order and edge detection is positional.
    var hasReliableBounds: Bool

    var minX: CGFloat { bounds.minX }
    var maxX: CGFloat { bounds.maxX }
    var minY: CGFloat { bounds.minY }
    var maxY: CGFloat { bounds.maxY }
    var centerX: CGFloat { bounds.midX }
    var centerY: CGFloat { bounds.midY }
    var width: CGFloat { bounds.width }
    var height: CGFloat { bounds.height }

    /// Normalised text for header/footer comparison: trimmed, whitespace
    /// collapsed, lowercased, digits removed (so "Page 2" ≈ "Page 7").
    var normalizedForRepetition: String {
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
        return collapsed.unicodeScalars
            .filter { !CharacterSet.decimalDigits.contains($0) }
            .reduce(into: "") { $0.append(Character($1)) }
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    static func normalize(_ string: String) -> String {
        string.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
            .trimmingCharacters(in: .whitespaces)
    }
}

enum PdfLineExtractor {

    // MARK: PDFKit lines

    /// Lines of one page via `page.string` split on "\n", with real bounds
    /// from `page.selection(for:)` ranges. Falls back to sequential
    /// synthetic bounds (extraction order) when a selection has no bounds.
    static func lines(for page: PDFPage, pageIndex: Int, extractEmphasis: Bool) -> [ExtractedLine] {
        guard let string = page.string, !string.isEmpty else { return [] }
        let pageRect = page.bounds(for: .mediaBox)
        let nsString = string as NSString
        var result: [ExtractedLine] = []
        var location = 0
        var syntheticY = pageRect.maxY

        for rawLine in nsString.components(separatedBy: "\n") {
            let length = (rawLine as NSString).length
            let range = NSRange(location: location, length: length)
            location += length + 1 // the "\n"
            let text = collapseWhitespace(rawLine)
            guard !text.isEmpty else { continue }

            var bounds = CGRect.zero
            var reliable = false
            var bold = false
            var italic = false
            if let selection = page.selection(for: range) {
                let selectionBounds = selection.bounds(for: page)
                if selectionBounds.width > 0, selectionBounds.height > 0 {
                    bounds = selectionBounds
                    reliable = true
                }
                if extractEmphasis {
                    (bold, italic) = emphasis(of: selection.attributedString)
                }
            }
            if !reliable {
                syntheticY -= 14
                bounds = CGRect(x: pageRect.minX, y: syntheticY, width: pageRect.width, height: 12)
            } else {
                syntheticY = bounds.minY
            }
            result.append(ExtractedLine(
                text: text,
                bounds: bounds,
                pageRect: pageRect,
                pageIndex: pageIndex,
                isBold: bold,
                isItalic: italic,
                hasReliableBounds: reliable
            ))
        }
        return result
    }

    static func collapseWhitespace(_ string: String) -> String {
        string.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Majority-font bold/italic by character count. Best effort only:
    /// subset font names like "ABCDEE+Helvetica-Bold" still match.
    static func emphasis(of attributed: NSAttributedString?) -> (bold: Bool, italic: Bool) {
        guard let attributed, attributed.length > 0 else { return (false, false) }
        var boldChars = 0
        var italicChars = 0
        var total = 0
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attrs, range, _ in
            guard let font = attrs[.font] as? PdfPlatformFont else { return }
            let name = font.fontName.lowercased()
            total += range.length
            if name.contains("bold") { boldChars += range.length }
            if name.contains("italic") || name.contains("oblique") { italicChars += range.length }
        }
        guard total > 0 else { return (false, false) }
        return (boldChars * 2 >= total, italicChars * 2 >= total)
    }

    // MARK: Reading order (y-desc + optional column split)

    /// Lines sorted top-to-bottom; when a wide mid-page gutter exists,
    /// left column first, then right (SPEC §7.2 "columns detected and read
    /// in order"). Spanning lines (titles, headings, captions) split the
    /// page into vertical bands; within each band the left column reads
    /// before the right column, and spanning lines keep their vertical
    /// position between bands (#254).
    ///
    /// Simplified gutter heuristic (documented in README): merge the
    /// x-intervals of non-spanning lines (< 62% page width); a gap between
    /// merged intervals counts as a column gutter when its centre lies in
    /// the middle 40% of the page, it is at least max(24pt, 5% page width)
    /// wide, and ≥3 lines lie entirely on each side. Widest such gap wins.
    /// One gutter per page — multi-column (>2) layouts read as 2 columns.
    static func readingOrder(_ lines: [ExtractedLine]) -> [ExtractedLine] {
        let yDesc = { (a: ExtractedLine, b: ExtractedLine) in
            if a.maxY != b.maxY { return a.maxY > b.maxY }
            return a.minX < b.minX
        }
        guard lines.count >= 6, lines.allSatisfy({ $0.hasReliableBounds }),
              let gutter = detectGutter(in: lines) else {
            return lines.sorted(by: yDesc)
        }
        let pageWidth = lines[0].pageRect.width
        let isSpanning: (ExtractedLine) -> Bool = {
            $0.width >= 0.62 * pageWidth || ($0.minX < gutter.minX && $0.maxX > gutter.maxX)
        }
        let columnLines = lines.filter { !isSpanning($0) }
        let spanning = lines.filter(isSpanning)
        let left = columnLines.filter { $0.centerX < gutter.midX }.sorted(by: yDesc)
        let right = columnLines.filter { $0.centerX >= gutter.midX }.sorted(by: yDesc)
        guard !left.isEmpty, !right.isEmpty else { return lines.sorted(by: yDesc) }

        // Interleave spanning lines with the column bands by vertical
        // position (#254): lines above a spanning line read left then
        // right, then the spanning line, then the next band below it.
        let spanningSorted = spanning.sorted(by: yDesc)
        var remainingLeft = left
        var remainingRight = right
        var ordered: [ExtractedLine] = []
        ordered.reserveCapacity(lines.count)
        for separator in spanningSorted {
            let threshold = separator.centerY
            let leftBand = remainingLeft.filter { $0.centerY > threshold }
            let rightBand = remainingRight.filter { $0.centerY > threshold }
            ordered.append(contentsOf: leftBand)
            ordered.append(contentsOf: rightBand)
            remainingLeft.removeAll { $0.centerY > threshold }
            remainingRight.removeAll { $0.centerY > threshold }
            ordered.append(separator)
        }
        ordered.append(contentsOf: remainingLeft)
        ordered.append(contentsOf: remainingRight)
        return ordered
    }

    static func detectGutter(in lines: [ExtractedLine]) -> CGRect? {
        guard let first = lines.first else { return nil }
        let pageRect = first.pageRect
        let pageWidth = pageRect.width
        guard pageWidth > 0 else { return nil }
        let skinny = lines.filter { $0.width < 0.62 * pageWidth }
        guard skinny.count >= 6 else { return nil }

        // Merge x-intervals (2pt tolerance).
        let intervals = skinny
            .map { (min: $0.minX, max: $0.maxX) }
            .sorted { $0.min < $1.min }
        var merged: [(min: CGFloat, max: CGFloat)] = []
        for interval in intervals {
            if var last = merged.last, interval.min <= last.max + 2 {
                last.max = max(last.max, interval.max)
                merged[merged.count - 1] = last
            } else {
                merged.append(interval)
            }
        }

        let minimumGutterWidth = max(24, 0.05 * pageWidth)
        let low = pageRect.minX + 0.3 * pageWidth
        let high = pageRect.minX + 0.7 * pageWidth
        var best: CGRect?
        var bestWidth: CGFloat = 0
        for i in 0..<(merged.count - 1) {
            let gapMin = merged[i].max
            let gapMax = merged[i + 1].min
            let gapWidth = gapMax - gapMin
            let centre = (gapMin + gapMax) / 2
            guard gapWidth >= minimumGutterWidth, centre >= low, centre <= high else { continue }
            let leftCount = skinny.count { $0.maxX <= gapMin + 2 }
            let rightCount = skinny.count { $0.minX >= gapMax - 2 }
            guard leftCount >= 3, rightCount >= 3 else { continue }
            if gapWidth > bestWidth {
                bestWidth = gapWidth
                best = CGRect(x: gapMin, y: 0, width: gapWidth, height: pageRect.height)
            }
        }
        return best
    }

    // MARK: Header/footer + page-number stripping

    /// Strips (a) edge lines repeated on ≥ threshold of pages, and
    /// (b) standalone page-number lines at the page edges.
    /// Pages are processed before reading-order sorting; page membership
    /// is by array position.
    static func strippingHeadersFooters(
        pages: [[ExtractedLine]],
        options: PdfReflowOptions
    ) -> [[ExtractedLine]] {
        let pageCount = pages.count

        func isEdge(_ line: ExtractedLine, indexInPage: Int, pageLineCount: Int) -> Bool {
            if line.hasReliableBounds {
                let h = line.pageRect.height
                let topZone = line.pageRect.maxY - options.edgeFraction * h
                let bottomZone = line.pageRect.minY + options.edgeFraction * h
                return line.maxY >= topZone || line.minY <= bottomZone
            }
            // No bounds: first/last two lines are the edges, positionally.
            return indexInPage < 2 || indexInPage >= pageLineCount - 2
        }

        // Repetition counts (pages, not occurrences), edge lines only.
        var repeatedKeys: Set<String> = []
        if pageCount >= options.headerFooterMinimumPages {
            var pageCounts: [String: Int] = [:]
            for page in pages {
                var seenOnPage: Set<String> = []
                for (i, line) in page.enumerated() where isEdge(line, indexInPage: i, pageLineCount: page.count) {
                    let key = line.normalizedForRepetition
                    if !key.isEmpty { seenOnPage.insert(key) }
                }
                for key in seenOnPage { pageCounts[key, default: 0] += 1 }
            }
            for (key, count) in pageCounts where Double(count) / Double(pageCount) >= options.headerFooterRepetitionThreshold {
                repeatedKeys.insert(key)
            }
        }

        // Enumerate by array position: page membership is positional
        // (see doc comment), so the position is also the page index the
        // page-number plausibility check needs (#141).
        return pages.enumerated().map { pageIndex, page in
            page.enumerated().compactMap { index, line -> ExtractedLine? in
                guard isEdge(line, indexInPage: index, pageLineCount: page.count) else { return line }
                if isStandalonePageNumber(
                    line.text, pageIndex: pageIndex, pageCount: pageCount) { return nil }
                if repeatedKeys.contains(line.normalizedForRepetition) { return nil }
                return line
            }
        }
    }

    /// "7", "Page 7", "Page 7 of 12", "— 7 —" and similar, as a whole line.
    ///
    /// #141: a numeric line is only a page number when its value is a
    /// plausible folio for *this* document — `1...pageCount` for a page
    /// at `pageIndex`. Without the range check, any ≤5-digit edge line
    /// was stripped, deleting numeric headings/years ("1984", "1914")
    /// from short books. An out-of-range/invalid context never strips.
    /// (Equality with `pageIndex + 1` is deliberately not required:
    /// printed folios restart/offset after front matter.)
    static func isStandalonePageNumber(
        _ rawText: String,
        pageIndex: Int,
        pageCount: Int
    ) -> Bool {
        guard pageCount > 0, pageIndex >= 0, pageIndex < pageCount else { return false }
        func isPlausibleFolio(_ value: Int) -> Bool {
            value >= 1 && value <= pageCount
        }
        var text = rawText.trimmingCharacters(in: .whitespaces)
        // Strip surrounding decoration punctuation.
        while let first = text.first, "-–—·•()[]".contains(first) {
            text.removeFirst()
            text = text.trimmingCharacters(in: .whitespaces)
        }
        while let last = text.last, "-–—·•()[]".contains(last) {
            text.removeLast()
            text = text.trimmingCharacters(in: .whitespaces)
        }
        if text.isEmpty { return false }
        // Pure digits whose value could be this document's folio.
        // `Int(_:)` returns nil (no trap) on overflow for huge inputs.
        if text.allSatisfy({ $0.isNumber }), let value = Int(text) {
            return isPlausibleFolio(value)
        }
        // "Page N" / "Page N of M" / "Page N/M": N must be plausible.
        let lowered = text.lowercased()
        for prefix in ["page ", "page. ", "page\t"] where lowered.hasPrefix(prefix) {
            let rest = lowered.dropFirst(prefix.count)
            let parts = rest.components(separatedBy: CharacterSet(charactersIn: " /of-"))
                .filter { !$0.isEmpty }
            let alpha = parts.filter { $0.contains(where: { $0.isLetter }) }
            let digits = parts.filter { $0.allSatisfy({ $0.isNumber }) }
            if (alpha.isEmpty || alpha == ["of"]), !digits.isEmpty, digits.count <= 2,
               let first = digits.first, let value = Int(first), isPlausibleFolio(value) {
                return true
            }
        }
        return false
    }
}
