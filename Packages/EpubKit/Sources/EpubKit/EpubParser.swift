import Foundation
import RsvpEngine

/// EPUB ingestion entry point (SPEC §7.1).
///
/// Pipeline: ZIP → `container.xml` → OPF (metadata/manifest/spine) →
/// per-spine XHTML walked into the §4.2 token stream, with footnote
/// definitions excluded into popover data, tables skipped into
/// ``TableRef`` markers, manifest images collected (cover bytes loaded),
/// and a full-text index built over the result.
///
/// Failures are plain-language ``EpubError``s naming the file (SPEC §12).
/// Partial import (§12): a spine file that is missing or unparseable is
/// skipped with a note in ``EpubBook/warnings`` and the chapters that did
/// parse are returned — an error is thrown only when no chapter survives.
public enum EpubParser {
    /// Parses an EPUB from in-memory data.
    /// - Parameter fileName: used only in error messages/warnings.
    public static func parse(data: Data, fileName: String = "book.epub") throws -> EpubBook {
        guard !data.isEmpty else { throw EpubError.emptyFile(file: fileName) }
        let archive = try ZipArchive(data: data, fileName: fileName)

        // --- DRM (SPEC §1 non-goal) ---------------------------------------
        // A DRM EPUB encrypts its content documents/OPF in
        // META-INF/encryption.xml (Adobe/Mobisystems lock its chapters,
        // so without this check it would only fail later as "no chapters
        // parsed"). Font obfuscation alone (IDPF/Adobe) also writes that
        // file but leaves the text readable, so `isDRMProtected` parses
        // it rather than reacting to its mere presence (issue #89).
        // Name the real problem up front.
        if Self.isDRMProtected(archive: archive) {
            throw EpubError.drmProtected(file: fileName)
        }
        var warnings: [String] = []

        // --- container + OPF ------------------------------------------
        let opfPath = try OPFParser.rootfilePath(in: archive, epubFileName: fileName)
        guard archive.containsBookPath(opfPath) else {
            throw EpubError.missingOPF(file: fileName, path: opfPath)
        }
        let opf = try OPFParser.parse(
            data: try archive.data(forBookPath: opfPath),
            opfPath: opfPath,
            epubFileName: fileName)

        // --- TOC: nav (EPUB 3) → NCX (EPUB 2) --------------------------
        var tocRaw: [RawTocEntry] = []
        if let navItem = TocParser.navItem(in: opf) {
            do {
                tocRaw = try TocParser.parseNav(
                    data: try archive.data(forBookPath: navItem.resolvedHref),
                    navPath: navItem.resolvedHref)
            } catch let error as EpubError {
                warnings.append(error.message)
            } catch {
                warnings.append("The table of contents (\(navItem.resolvedHref)) could not be read; chapter titles were taken from the text itself.")
            }
        }
        if tocRaw.isEmpty, let ncxItem = TocParser.ncxItem(in: opf) {
            do {
                tocRaw = try TocParser.parseNCX(
                    data: try archive.data(forBookPath: ncxItem.resolvedHref),
                    ncxPath: ncxItem.resolvedHref)
            } catch let error as EpubError {
                warnings.append(error.message)
            } catch {
                warnings.append("The table of contents (\(ncxItem.resolvedHref)) could not be read; chapter titles were taken from the text itself.")
            }
        }

        // --- images + cover ---------------------------------------------
        // Manifest references only here; alt text from chapter `<img>`
        // placements is merged onto the refs below, once chapters exist
        // (issue #27).
        let images = Self.manifestImageRefs(from: opf)

        var coverData: Data?
        if let coverItem = opf.coverItem {
            do {
                coverData = try archive.data(forBookPath: coverItem.resolvedHref)
            } catch let error as EpubError {
                warnings.append(error.message)
            }
        }

        // --- spine documents (pass 1: DOMs) -----------------------------
        struct SpineDocument {
            var spineIndex: Int
            var href: String
            var dom: XMLElement
            var headingTitle: String?
        }
        var spineDocuments: [SpineDocument] = []
        for (spineIndex, spineItem) in opf.spine.enumerated() {
            // Non-linear spine items (linear="no") are auxiliary pages —
            // cover, title page, in-book TOC — outside the reading order.
            // They are never chapters, however much text they carry.
            guard spineItem.linear else { continue }
            guard let item = opf.manifestById[spineItem.idref] else {
                warnings.append("A spine entry (\(spineItem.idref)) has no matching file in the manifest and was skipped.")
                continue
            }
            guard isChapterDocument(item) else { continue }
            let href = item.resolvedHref
            let chapterData: Data
            do {
                chapterData = try archive.data(forBookPath: href)
            } catch let error as EpubError {
                warnings.append(error.message + " That chapter was skipped.")
                continue
            }
            let dom: XMLElement
            do {
                dom = try XMLDOMParser.parse(chapterData)
            } catch {
                let detail = (error as? XMLParseFailure)?.detail ?? "malformed XML"
                warnings.append("\(href) could not be read (\(detail)). That chapter was skipped.")
                continue
            }
            spineDocuments.append(SpineDocument(
                spineIndex: spineIndex,
                href: href,
                dom: dom,
                headingTitle: ChapterWalker.firstHeading(in: dom)))
        }
        guard !spineDocuments.isEmpty else {
            throw EpubError.noChaptersParsed(file: fileName)
        }

        // Footnote definitions anywhere in the book, so reference
        // markers can be recognised even in earlier chapters.
        var knownFootnoteIDs: Set<String> = []
        for document in spineDocuments {
            knownFootnoteIDs.formUnion(ChapterWalker.footnoteDefinitionIDs(in: document.dom))
        }

        // --- spine documents (pass 2: walk to tokens) -------------------
        struct WalkedDocument {
            var spineIndex: Int
            var href: String
            var headingTitle: String?
            var result: ChapterWalkResult
        }
        var walked: [WalkedDocument] = []
        for document in spineDocuments {
            let walker = ChapterWalker(
                spineIndex: document.spineIndex,
                baseDirectory: EpubBookPath.directory(of: document.href),
                knownFootnoteIDs: knownFootnoteIDs)
            walked.append(WalkedDocument(
                spineIndex: document.spineIndex,
                href: document.href,
                headingTitle: document.headingTitle,
                result: walker.walk(document: document.dom)))
        }

        // --- logical chapters ---------------------------------------------
        // EPUB producers chunk long books into arbitrary spine files that
        // do not align with chapters (Gutenberg's Ebookmaker slices
        // "on div" every ~140 KB), while the nav/NCX TOC points at real
        // chapter starts via fragment ids inside those files. Chapters
        // are therefore cut at TOC fragments: each walked document is
        // split at the token where a TOC entry's fragment element sits
        // (the walker already records every element id's token index in
        // `bodyIDPositions`), and the pieces become chapters in reading
        // order. Documents without resolvable TOC fragments keep the
        // older one-file-one-chapter behaviour.
        //
        // Which TOC depth defines chapters? The shallowest depth with at
        // least 8 resolved entries (falling back to the shallowest
        // resolved depth overall): Gutenberg puts its 136 chapters at
        // depth 0 with a couple of depth-1 subtitles that must not
        // become chapters, while part-structured books put a handful of
        // parts at depth 0 (too few to be the reading units) and their
        // chapters below them.
        var walkedByHref: [String: WalkedDocument] = [:]
        for document in walked where walkedByHref[document.href] == nil {
            walkedByHref[document.href] = document
        }
        var titleByHref: [String: String] = [:]
        for entry in tocRaw where titleByHref[entry.resolvedHref] == nil {
            titleByHref[entry.resolvedHref] = entry.title
        }

        let resolvedToc: [(entry: RawTocEntry, spineIndex: Int, tokenIndex: Int)] = tocRaw.compactMap { entry in
            guard let fragment = entry.fragment,
                  let document = walkedByHref[entry.resolvedHref],
                  let pos = document.result.bodyIDPositions[fragment],
                  pos.spineIndex == document.spineIndex
            else { return nil }
            return (entry, document.spineIndex, pos.tokenIndex)
        }
        let cutDepth: Int? = {
            let depths = Array(Set(resolvedToc.map(\.entry.depth))).sorted()
            for depth in depths where resolvedToc.filter({ $0.entry.depth == depth }).count >= 8 {
                return depth
            }
            return depths.first
        }()
        var cutsBySpine: [Int: [(token: Int, title: String)]] = [:]
        if let cutDepth {
            for item in resolvedToc where item.entry.depth == cutDepth {
                cutsBySpine[item.spineIndex, default: []].append((item.tokenIndex, item.entry.title))
            }
            for spineIndex in cutsBySpine.keys {
                // Deduplicate by token in document order first (so the first
                // TOC entry in document order wins for any given token), then
                // sort by token ascending. This avoids Swift's unstable sort
                // when two entries share the same token — without this the
                // retained title would be non-deterministic.
                var seen = Set<Int>()
                let deduped = cutsBySpine[spineIndex]!
                    .filter { seen.insert($0.token).inserted }
                cutsBySpine[spineIndex] = deduped.sorted { $0.token < $1.token }
            }
        }

        /// One piece of a spine document inside one logical chapter.
        /// `baseTokenIndex` is where the piece starts within its chapter
        /// (non-zero for pieces merged across a file boundary).
        struct Segment {
            var spineIndex: Int
            var start: Int
            var end: Int
            var chapterIndex: Int
            var baseTokenIndex: Int
        }
        var segments: [Segment] = []
        var chapterTokens: [[Token]] = []
        var chapterTitles: [String] = []
        var chapterHrefs: [String] = []

        for document in walked {
            let tokens = document.result.tokens
            guard !tokens.isEmpty else { continue }
            let docCuts = cutsBySpine[document.spineIndex] ?? []
            // (start, end, title); a nil title marks the piece before a
            // document's first cut — the tail of the previous chapter
            // continuing across the (arbitrary) file boundary.
            var parts: [(start: Int, end: Int, title: String?)] = []
            if docCuts.isEmpty {
                parts.append((0, tokens.count, titleByHref[document.href] ?? document.headingTitle))
            } else {
                if docCuts[0].token > 0 {
                    parts.append((0, docCuts[0].token, nil))
                }
                for (offset, cut) in docCuts.enumerated() {
                    let end = offset + 1 < docCuts.count ? docCuts[offset + 1].token : tokens.count
                    parts.append((cut.token, end, cut.title))
                }
            }
            for part in parts where part.end > part.start {
                if part.title == nil, !chapterTokens.isEmpty {
                    let chapterIndex = chapterTokens.count - 1
                    let base = chapterTokens[chapterIndex].count
                    chapterTokens[chapterIndex].append(contentsOf: tokens[part.start..<part.end])
                    segments.append(Segment(
                        spineIndex: document.spineIndex, start: part.start, end: part.end,
                        chapterIndex: chapterIndex, baseTokenIndex: base))
                } else {
                    let chapterIndex = chapterTokens.count
                    chapterTokens.append(Array(tokens[part.start..<part.end]))
                    chapterTitles.append(
                        part.title ?? titleByHref[document.href] ?? document.headingTitle
                        ?? "Chapter \(chapterIndex + 1)")
                    chapterHrefs.append(document.href)
                    segments.append(Segment(
                        spineIndex: document.spineIndex, start: part.start, end: part.end,
                        chapterIndex: chapterIndex, baseTokenIndex: 0))
                }
            }
        }
        guard !chapterTokens.isEmpty else {
            throw EpubError.noChaptersParsed(file: fileName)
        }

        // Renumber every token into its logical chapter (§4.2 positions
        // are chapter-relative) and rebuild offsets with the tokenizer's
        // own rule, so positions stay exact across file-boundary merges.
        for chapterIndex in chapterTokens.indices {
            var offset = 0
            for tokenIndex in chapterTokens[chapterIndex].indices {
                if tokenIndex > 0 {
                    offset += chapterTokens[chapterIndex][tokenIndex].isParagraphStart ? 2 : 1
                }
                chapterTokens[chapterIndex][tokenIndex].chapterIndex = chapterIndex
                chapterTokens[chapterIndex][tokenIndex].tokenIndex = tokenIndex
                chapterTokens[chapterIndex][tokenIndex].characterOffset = offset
                offset += chapterTokens[chapterIndex][tokenIndex].text.count
            }
        }

        func chapterText(_ tokens: [Token]) -> String {
            var text = ""
            for (index, token) in tokens.enumerated() {
                if index > 0 { text += token.isParagraphStart ? "\n\n" : " " }
                text += token.text
            }
            return text
        }

        /// Maps a spine-document token position onto the logical chapter
        /// numbering: the segment containing it, else the end of the
        /// surrounding/previous piece, else the start of the book.
        func mapPosition(spineIndex: Int, tokenIndex: Int) -> (chapterIndex: Int, tokenIndex: Int) {
            if let segment = segments.last(where: {
                $0.spineIndex == spineIndex && tokenIndex >= $0.start && tokenIndex < $0.end
            }) {
                return (segment.chapterIndex, segment.baseTokenIndex + (tokenIndex - segment.start))
            }
            if let segment = segments.last(where: {
                $0.spineIndex == spineIndex && $0.end <= tokenIndex
            }) {
                return (segment.chapterIndex, segment.baseTokenIndex + (segment.end - segment.start))
            }
            if let segment = segments.last(where: { $0.spineIndex < spineIndex }) {
                return (segment.chapterIndex, chapterTokens[segment.chapterIndex].count)
            }
            if let segment = segments.first {
                return (segment.chapterIndex, segment.baseTokenIndex)
            }
            return (0, 0) // unreachable: chapters are non-empty here
        }

        // Placed images + verse blocks, remapped per segment.
        var placementsByChapter: [Int: [ImagePlacement]] = [:]
        var hrefsByChapter: [Int: [String]] = [:]
        var versesByChapter: [Int: [VerseBlockRef]] = [:]
        for document in walked {
            for image in document.result.images {
                let mapped = mapPosition(spineIndex: document.spineIndex, tokenIndex: image.tokenIndex)
                placementsByChapter[mapped.chapterIndex, default: []].append(ImagePlacement(
                    chapterIndex: mapped.chapterIndex, tokenIndex: mapped.tokenIndex,
                    href: image.href, altText: image.altText))
                if !(hrefsByChapter[mapped.chapterIndex]?.contains(image.href) ?? false) {
                    hrefsByChapter[mapped.chapterIndex, default: []].append(image.href)
                }
            }
            for block in document.result.verseBlocks {
                guard let segment = segments.first(where: {
                    $0.spineIndex == document.spineIndex
                        && block.startTokenIndex >= $0.start && block.startTokenIndex < $0.end
                }) else { continue }
                let lines = block.lines.compactMap { line -> VerseLineSpan? in
                    let start = max(line.start, segment.start), end = min(line.end, segment.end)
                    guard end > start else { return nil }
                    return VerseLineSpan(
                        startToken: segment.baseTokenIndex + (start - segment.start),
                        endToken: segment.baseTokenIndex + (end - segment.start))
                }
                guard let first = lines.first, let last = lines.last else { continue }
                versesByChapter[segment.chapterIndex, default: []].append(VerseBlockRef(
                    chapterIndex: segment.chapterIndex, startTokenIndex: first.startToken,
                    kind: block.kind, lines: lines))
            }
        }

        var chapters: [EpubChapter] = []
        chapters.reserveCapacity(chapterTokens.count)
        for chapterIndex in chapterTokens.indices {
            chapters.append(EpubChapter(
                index: chapterIndex,
                title: chapterTitles[chapterIndex],
                href: chapterHrefs[chapterIndex],
                tokens: chapterTokens[chapterIndex],
                text: chapterText(chapterTokens[chapterIndex]),
                imageHrefs: hrefsByChapter[chapterIndex] ?? [],
                imagePlacements: placementsByChapter[chapterIndex] ?? [],
                verseBlocks: versesByChapter[chapterIndex] ?? []))
        }

        // --- footnotes: anchor definitions at their references ------------
        var noterefByFragment: [String: (spineIndex: Int, tokenIndex: Int)] = [:]
        var bodyIDByID: [String: (spineIndex: Int, tokenIndex: Int)] = [:]
        for document in walked {
            for noteref in document.result.noterefs where noterefByFragment[noteref.fragment] == nil {
                noterefByFragment[noteref.fragment] = (noteref.spineIndex, noteref.tokenIndex)
            }
            for (id, position) in document.result.bodyIDPositions where bodyIDByID[id] == nil {
                bodyIDByID[id] = position
            }
        }

        var footnotes: [FootnoteRef] = []
        var seenFootnoteIDs: Set<String> = []
        var definitionOrdinal = 0
        for document in walked {
            for definition in document.result.footnotes {
                definitionOrdinal += 1
                guard !definition.text.isEmpty else { continue }

                var anchor: (spineIndex: Int, tokenIndex: Int)?
                if let id = definition.elementId, let ref = noterefByFragment[id] {
                    anchor = ref
                }
                if anchor == nil {
                    for fragment in definition.backlinkFragments {
                        if let position = bodyIDByID[fragment] {
                            anchor = position
                            break
                        }
                    }
                }
                if anchor == nil {
                    anchor = (spineIndex: definition.spineIndex, tokenIndex: definition.tokenIndex)
                }
                guard let anchor else { continue }
                let mapped = mapPosition(spineIndex: anchor.spineIndex, tokenIndex: anchor.tokenIndex)

                let footnoteID = definition.elementId ?? "footnote-\(definitionOrdinal)"
                if seenFootnoteIDs.contains(footnoteID) {
                    warnings.append("A duplicate footnote (\(footnoteID)) was skipped.")
                    continue
                }
                seenFootnoteIDs.insert(footnoteID)
                footnotes.append(FootnoteRef(
                    id: footnoteID,
                    chapterIndex: mapped.chapterIndex,
                    tokenIndex: mapped.tokenIndex,
                    text: definition.text))
            }
        }

        // --- tables ---------------------------------------------------------
        var tableRefs: [TableRef] = []
        for document in walked {
            for table in document.result.tables {
                let mapped = mapPosition(spineIndex: table.spineIndex, tokenIndex: table.tokenIndex)
                tableRefs.append(TableRef(chapterIndex: mapped.chapterIndex, tokenIndex: mapped.tokenIndex,
                                          rows: table.rows, caption: table.caption))
            }
        }

        // --- placed image bytes (issue #19) -------------------------------
        // Only hrefs referenced from retained chapter bodies are loaded;
        // the rest of the manifest stays metadata-only (§7.1 step 5).
        var imageDataByHref: [String: Data] = [:]
        var warnedHrefs: Set<String> = []
        for chapter in chapters {
            for placement in chapter.imagePlacements where imageDataByHref[placement.href] == nil && !warnedHrefs.contains(placement.href) {
                do {
                    imageDataByHref[placement.href] = try archive.data(forBookPath: placement.href)
                } catch let error as EpubError {
                    warnings.append(error.message + " That image will show its caption instead.")
                    warnedHrefs.insert(placement.href)
                }
            }
        }

        // --- TOC with chapter indices ---------------------------------------
        // A resolving fragment lands on its logical chapter (the segment
        // containing the fragment element); anything else falls back to
        // the first segment of the entry's spine document, or nil when
        // that document produced no chapter (cover/TOC/endnote files).
        let toc = tocRaw.map { entry -> TocEntry in
            var chapterIndex: Int?
            if let document = walkedByHref[entry.resolvedHref] {
                if let fragment = entry.fragment,
                   let pos = document.result.bodyIDPositions[fragment],
                   pos.spineIndex == document.spineIndex
                {
                    chapterIndex = mapPosition(
                        spineIndex: document.spineIndex, tokenIndex: pos.tokenIndex).chapterIndex
                } else {
                    chapterIndex = segments.first(where: {
                        $0.spineIndex == document.spineIndex
                    })?.chapterIndex
                }
            }
            return TocEntry(
                title: entry.title,
                href: entry.resolvedHref,
                fragment: entry.fragment,
                chapterIndex: chapterIndex,
                depth: entry.depth)
        }

        // Alt text lives on `<img>` placements, not the manifest:
        // surface the first placement alt per href on the manifest
        // refs, so `EpubBook.images` is directly listable (issue #27).
        var altByHref: [String: String] = [:]
        for chapter in chapters {
            for placement in chapter.imagePlacements where altByHref[placement.href] == nil {
                if let alt = placement.altText, !alt.isEmpty {
                    altByHref[placement.href] = alt
                }
            }
        }
        let imagesWithAlts = images.map { ref -> EpubImageRef in
            guard ref.altText == nil, let alt = altByHref[ref.href] else { return ref }
            var copy = ref
            copy.altText = alt
            return copy
        }

        return EpubBook(
            metadata: opf.metadata,
            chapters: chapters,
            footnotes: footnotes,
            tableRefs: tableRefs,
            images: imagesWithAlts,
            coverData: coverData,
            toc: toc,
            warnings: warnings,
            imageDataByHref: imageDataByHref)
    }

    /// Parses an EPUB file at `url`. Read failures are plain-language
    /// ``EpubError``s, like every other ingestion failure.
    public static func parse(url: URL) throws -> EpubBook {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw EpubError.unreadableFile(path: url.path, detail: error.localizedDescription)
        }
        return try parse(data: data, fileName: url.lastPathComponent.isEmpty ? "book.epub" : url.lastPathComponent)
    }

    // MARK: - Lightweight image listing/bytes (issue #27, §7.5 cover picker)
    //
    // These read only `container.xml` + the OPF (plus the one requested
    // image entry): no spine walk, no tokenisation, so listing a book's
    // images for the cover picker never re-imports it. All failures are
    // the same plain-language `EpubError`s as a full parse.

    /// Manifest image references for an EPUB, without parsing chapters.
    /// `altText` is nil (the manifest carries no alt text — see
    /// `EpubBook.images` after a full parse); `isDeclaredCover` marks
    /// the declared cover item.
    public static func manifestImages(data: Data, fileName: String = "book.epub") throws -> [EpubImageRef] {
        try imageArchive(data: data, fileName: fileName).images
    }

    /// Manifest image references for the EPUB at `url`; see
    /// `manifestImages(data:fileName:)`.
    public static func manifestImages(url: URL) throws -> [EpubImageRef] {
        try imageArchive(url: url).images
    }

    /// Opens an EPUB's manifest images for repeated on-demand byte
    /// reads (`EpubImageArchive.data(forHref:)`) from a single open —
    /// use this for a picker grid instead of `imageData(data:href:)`
    /// per cell.
    public static func imageArchive(data: Data, fileName: String = "book.epub") throws -> EpubImageArchive {
        let (archive, opf) = try loadOPF(data: data, fileName: fileName)
        return EpubImageArchive(images: manifestImageRefs(from: opf), archive: archive)
    }

    /// Opens the EPUB at `url` for on-demand image bytes; see
    /// `imageArchive(data:fileName:)`.
    public static func imageArchive(url: URL) throws -> EpubImageArchive {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw EpubError.unreadableFile(path: url.path, detail: error.localizedDescription)
        }
        return try imageArchive(
            data: data,
            fileName: url.lastPathComponent.isEmpty ? "book.epub" : url.lastPathComponent)
    }

    /// Bytes of one manifest image by resolved href (as in
    /// `EpubImageRef.href`), without parsing chapters. Throws
    /// `EpubError.missingFile` when `href` is not a manifest image.
    public static func imageData(data: Data, href: String, fileName: String = "book.epub") throws -> Data {
        try imageArchive(data: data, fileName: fileName).data(forHref: href)
    }

    /// Bytes of one manifest image from the EPUB at `url`; see
    /// `imageData(data:href:fileName:)`.
    public static func imageData(url: URL, href: String) throws -> Data {
        try imageArchive(url: url).data(forHref: href)
    }

    /// Container + OPF only — the shared front half of the lightweight
    /// image APIs (and the same DRM stance as a full parse).
    private static func loadOPF(data: Data, fileName: String) throws -> (archive: ZipArchive, opf: OPFDocument) {
        guard !data.isEmpty else { throw EpubError.emptyFile(file: fileName) }
        let archive = try ZipArchive(data: data, fileName: fileName)
        if Self.isDRMProtected(archive: archive) {
            throw EpubError.drmProtected(file: fileName)
        }
        let opfPath = try OPFParser.rootfilePath(in: archive, epubFileName: fileName)
        guard archive.containsBookPath(opfPath) else {
            throw EpubError.missingOPF(file: fileName, path: opfPath)
        }
        let opf = try OPFParser.parse(
            data: try archive.data(forBookPath: opfPath),
            opfPath: opfPath,
            epubFileName: fileName)
        return (archive, opf)
    }

    /// Manifest items whose media type is an image, as public refs
    /// flagging the declared-cover item (no alt text at this stage).
    private static func manifestImageRefs(from opf: OPFDocument) -> [EpubImageRef] {
        let coverId = opf.coverItem?.id
        return opf.manifest
            .filter { $0.mediaType.lowercased().hasPrefix("image/") }
            .map {
                EpubImageRef(
                    id: $0.id, href: $0.resolvedHref, mediaType: $0.mediaType,
                    isDeclaredCover: coverId != nil && $0.id == coverId)
            }
    }

    /// Font-obfuscation `EncryptionMethod/@Algorithm` URIs (lower-cased
    /// for comparison): IDPF embedding and Adobe RC. Entries using these
    /// merely scramble embedded fonts — the text stays readable — so
    /// they never count as DRM (issue #89).
    private static let fontObfuscationAlgorithms: Set<String> = [
        "http://www.idpf.org/2008/embedding",
        "http://ns.adobe.com/pdf/enc#rc",
    ]

    /// Font file extensions (lower-cased, without the dot). A
    /// `CipherReference` to one of these targets a font, not a content
    /// document/OPF, so it cannot lock the text away either.
    private static let fontFileExtensions: Set<String> = [
        "otf", "ttf", "woff", "woff2", "pfb",
    ]

    /// True when the archive declares DRM-encrypted content.
    ///
    /// `META-INF/encryption.xml` alone is not the signal (issue #89):
    /// readable EPUBs carry it to declare IDPF/Adobe font obfuscation.
    /// DRM is reported only when an `EncryptedData` entry uses a
    /// content cipher (anything other than a font-obfuscation algorithm
    /// above) on a target other than a font file — in practice the OPF
    /// or a spine/content document. Entries naming a font file, and
    /// font-obfuscation entries whatever they name, are ignored.
    ///
    /// Fail-closed judgment call: an unreadable or malformed
    /// `encryption.xml`, one with no `EncryptedData` at all, or a
    /// content-cipher entry missing its `CipherData`/`CipherReference`
    /// URI still counts as DRM. That preserves the previous
    /// presence-based stance (and its fixture, an AES entry with no
    /// `CipherData`) for declarations that cannot be understood,
    /// instead of letting an undecodable book fail later with the
    /// misleading "no chapters parsed".
    private static func isDRMProtected(archive: ZipArchive) -> Bool {
        guard let entryName = encryptionEntryName(in: archive) else { return false }
        let document: XMLElement
        do {
            document = try XMLDOMParser.parse(try archive.data(forEntryNamed: entryName))
        } catch {
            return true
        }
        let encryptedData = document.descendants(where: { $0.name == "encrypteddata" })
        guard !encryptedData.isEmpty else { return true }
        for entry in encryptedData {
            if fontObfuscationAlgorithms.contains(encryptionAlgorithm(of: entry)) {
                continue
            }
            // Content cipher with no readable target: fail closed as
            // DRM (see doc comment).
            guard let uri = cipherReferenceURI(of: entry) else { return true }
            // A font file locked this way leaves the text readable.
            if isFontURI(uri) { continue }
            return true
        }
        return false
    }

    /// The `encryption.xml` entry under `META-INF/` (case-insensitive;
    /// zip entry names vary by producer), preserving its stored
    /// spelling for the exact-name read.
    private static func encryptionEntryName(in archive: ZipArchive) -> String? {
        archive.entryNames.first { name in
            let lowered = name.lowercased()
            return lowered == "meta-inf/encryption.xml"
                || (lowered.hasPrefix("meta-inf/") && lowered.hasSuffix("/encryption.xml"))
        }
    }

    /// Normalised (trimmed, lower-cased) `EncryptionMethod/@Algorithm`
    /// of one `EncryptedData` entry; "" when absent — treated as a
    /// content cipher (fail closed), never as font obfuscation.
    private static func encryptionAlgorithm(of encryptedData: XMLElement) -> String {
        guard let method = encryptedData.firstDescendant(where: { $0.name == "encryptionmethod" }),
              let algorithm = method.attribute("Algorithm") ?? method.attribute(localName: "Algorithm")
        else { return "" }
        return algorithm.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// `CipherData/CipherReference/@URI` of one `EncryptedData` entry,
    /// or nil when the entry carries no usable reference.
    private static func cipherReferenceURI(of encryptedData: XMLElement) -> String? {
        guard let reference = encryptedData.firstDescendant(where: { $0.name == "cipherreference" }) else {
            return nil
        }
        let uri = reference.attribute("URI") ?? reference.attribute(localName: "URI")
        let trimmed = uri?.trimmingCharacters(in: .whitespaces)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    /// True when a `CipherReference` URI names a font file. Fragment,
    /// query and percent-escapes are stripped first; anything without a
    /// recognised font extension is treated as a content target (fail
    /// closed).
    private static func isFontURI(_ uri: String) -> Bool {
        var ref = uri
        if let hash = ref.firstIndex(of: "#") { ref = String(ref[..<hash]) }
        if let query = ref.firstIndex(of: "?") { ref = String(ref[..<query]) }
        if let decoded = ref.removingPercentEncoding { ref = decoded }
        guard let dot = ref.lastIndex(of: ".") else { return false }
        let extensionPart = ref[ref.index(after: dot)...]
        // A dot in a directory segment (`a.b/chapter`) is not an extension.
        guard !extensionPart.contains("/") else { return false }
        return fontFileExtensions.contains(extensionPart.lowercased())
    }

    /// Spine items that are chapter documents (XHTML/HTML/XML). Image and
    /// other non-text spine items in fixed-layout books are not chapters.
    private static func isChapterDocument(_ item: ManifestItemParsed) -> Bool {
        let mediaType = item.mediaType.lowercased()
        if mediaType.contains("xhtml") || mediaType == "text/html" || mediaType.contains("html") {
            return true
        }
        if mediaType.isEmpty {
            let href = item.href.lowercased()
            return href.hasSuffix(".xhtml") || href.hasSuffix(".html") || href.hasSuffix(".htm") || href.hasSuffix(".xml")
        }
        return mediaType.contains("xml") && !mediaType.hasPrefix("image/")
    }
}
