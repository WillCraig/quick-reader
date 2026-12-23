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
        // A DRM EPUB carries META-INF/encryption.xml (Adobe/Mobisystems
        // lock its chapters, so without this check it would only fail
        // later as "no chapters parsed"). Name the real problem up front.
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

        // Chapters are spine documents with at least one token. Cover
        // pages, TOC pages and pure endnote files produce none and drop
        // out; every anchor is remapped onto the retained numbering.
        let retained = walked.filter { !$0.result.tokens.isEmpty }
        guard !retained.isEmpty else {
            throw EpubError.noChaptersParsed(file: fileName)
        }
        var retainedIndexBySpine: [Int: Int] = [:]
        for (retainedIndex, document) in retained.enumerated() {
            retainedIndexBySpine[document.spineIndex] = retainedIndex
        }
        let tokenCountsBySpine: [Int: Int] = Dictionary(
            uniqueKeysWithValues: walked.map { ($0.spineIndex, $0.result.tokens.count) })

        func mapPosition(spineIndex: Int, tokenIndex: Int) -> (chapterIndex: Int, tokenIndex: Int) {
            if let retainedIndex = retainedIndexBySpine[spineIndex] {
                let count = tokenCountsBySpine[spineIndex] ?? 0
                return (retainedIndex, min(tokenIndex, count))
            }
            // Dropped chapter: anchor at the end of the previous retained
            // chapter, or the start of the next one.
            let previous = retained.last(where: { $0.spineIndex < spineIndex })
            if let previous, let retainedIndex = retainedIndexBySpine[previous.spineIndex] {
                return (retainedIndex, previous.result.tokens.count)
            }
            if let first = retained.first, let retainedIndex = retainedIndexBySpine[first.spineIndex] {
                return (retainedIndex, 0)
            }
            return (0, 0) // unreachable: retained is non-empty
        }

        // --- chapters ------------------------------------------------------
        var titleByHref: [String: String] = [:]
        for entry in tocRaw where titleByHref[entry.resolvedHref] == nil {
            titleByHref[entry.resolvedHref] = entry.title
        }

        var chapters: [EpubChapter] = []
        chapters.reserveCapacity(retained.count)
        for (retainedIndex, document) in retained.enumerated() {
            var tokens = document.result.tokens
            for index in tokens.indices {
                tokens[index].chapterIndex = retainedIndex
            }
            let title = titleByHref[document.href]
                ?? document.headingTitle
                ?? "Chapter \(retainedIndex + 1)"
            let count = tokens.count
            let placements = document.result.images.map {
                ImagePlacement(chapterIndex: retainedIndex,
                               tokenIndex: min($0.tokenIndex, count),
                               href: $0.href, altText: $0.altText)
            }
            let verses = document.result.verseBlocks.compactMap { block -> VerseBlockRef? in
                let lines = block.lines.compactMap { line -> VerseLineSpan? in
                    let start = min(line.start, count), end = min(line.end, count)
                    return end > start ? VerseLineSpan(startToken: start, endToken: end) : nil
                }
                guard !lines.isEmpty else { return nil }
                return VerseBlockRef(chapterIndex: retainedIndex,
                                     startTokenIndex: min(block.startTokenIndex, count),
                                     kind: block.kind, lines: lines)
            }
            chapters.append(EpubChapter(
                index: retainedIndex,
                title: title,
                href: document.href,
                tokens: tokens,
                text: document.result.text,
                imageHrefs: document.result.imageHrefs,
                imagePlacements: placements,
                verseBlocks: verses))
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
        let toc = tocRaw.map { entry -> TocEntry in
            var chapterIndex: Int?
            if let spineDocument = spineDocuments.first(where: { $0.href == entry.resolvedHref }) {
                chapterIndex = retainedIndexBySpine[spineDocument.spineIndex]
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

    /// True when the archive declares encrypted (DRM) content: an
    /// `encryption.xml` entry under `META-INF/` (case-insensitive; zip
    /// entry names vary by producer).
    private static func isDRMProtected(archive: ZipArchive) -> Bool {
        archive.entryNames.contains { name in
            let lowered = name.lowercased()
            return lowered == "meta-inf/encryption.xml"
                || (lowered.hasPrefix("meta-inf/") && lowered.hasSuffix("/encryption.xml"))
        }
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
