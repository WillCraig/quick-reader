import Foundation
import Testing
import UniformTypeIdentifiers
@testable import QuickReader

// Import routes + batch duplicates + broken-file handling
// (SPEC §7.4, §12; issues #26/#34/#37). Fixtures are generated in code
// into per-test temp directories — no real book bytes anywhere.

@Suite("Batch duplicate planning (§7.4, #34)")
struct ImportBatchPlannerTests {
    private var bookA: ExistingBookIdentity {
        ExistingBookIdentity(hash: "hash-a", title: "Alpha", author: "Ann Author")
    }

    @Test("A duplicate cancelled in a batch does not register; the next identical file still prompts")
    func cancelDoesNotRegister() {
        var planner = ImportBatchPlanner(existing: [bookA])
        let candidate = ImportCandidateIdentity(fileHash: "hash-a", title: "Alpha Copy", author: "Ann Author")

        let first = planner.decision(for: candidate)
        #expect(first == .duplicate(existingIndex: 0, sameHash: true))
        planner.commit(candidate: candidate, decision: first, choice: .cancel)
        #expect(planner.existing.count == 1)

        // Cancelled means "not imported": still a duplicate of the original.
        #expect(planner.decision(for: candidate) == .duplicate(existingIndex: 0, sameHash: true))
    }

    @Test("Files imported earlier in the same batch count as existing for later files")
    func withinBatchDuplicates() {
        var planner = ImportBatchPlanner(existing: [bookA])

        let beta = ImportCandidateIdentity(fileHash: "hash-b", title: "Beta", author: "Bob Writer")
        let betaDecision = planner.decision(for: beta)
        #expect(betaDecision == .none)
        planner.commit(candidate: beta, decision: betaDecision, choice: .keepBoth)
        #expect(planner.existing.count == 2)

        // Same hash as the just-imported Beta — duplicate of index 1,
        // even though Beta was not in the library when the batch began.
        let betaAgain = ImportCandidateIdentity(fileHash: "hash-b", title: "Beta (re-export)", author: "Bob Writer")
        #expect(planner.decision(for: betaAgain) == .duplicate(existingIndex: 1, sameHash: true))
    }

    @Test("Replace swaps the matched entry in place without growing the library")
    func replaceInPlace() {
        var planner = ImportBatchPlanner(existing: [bookA])
        let replacement = ImportCandidateIdentity(fileHash: "hash-a2", title: "Alpha", author: "Ann Author")
        let decision = planner.decision(for: replacement)
        #expect(decision == .duplicate(existingIndex: 0, sameHash: false))

        planner.commit(candidate: replacement, decision: decision, choice: .replace)
        #expect(planner.existing.count == 1)
        #expect(planner.existing[0].hash == "hash-a2")

        // The replacement's hash is now the known one.
        let sameAsReplacement = ImportCandidateIdentity(fileHash: "hash-a2", title: "Whatever", author: "Whoever")
        #expect(planner.decision(for: sameAsReplacement) == .duplicate(existingIndex: 0, sameHash: true))
    }

    @Test("Keep both appends; a third identical file prompts against the first copy")
    func keepBothAppends() {
        var planner = ImportBatchPlanner(existing: [bookA])
        let copy = ImportCandidateIdentity(fileHash: "hash-a3", title: "Alpha", author: "Ann Author")
        let decision = planner.decision(for: copy)
        planner.commit(candidate: copy, decision: decision, choice: .keepBoth)
        #expect(planner.existing.count == 2)
        // Hash matches the kept copy first (index 1), ahead of the
        // title/author match against the original (index 0).
        #expect(planner.decision(for: copy) == .duplicate(existingIndex: 1, sameHash: true))
    }

    @Test("Same file twice in one batch: second occurrence goes through the duplicate flow, never a silent double-import")
    func sameFileTwiceInBatch() {
        // The exact multi-select accident: identical candidate twice.
        let same = ImportCandidateIdentity(fileHash: "hash-same", title: "Same Book", author: "Same Author")

        // Via plan(): first is new, second is a same-hash duplicate of
        // the first (index 0 of the evolving library).
        let steps = ImportBatchPlanner.plan(
            existing: [],
            candidates: [same, same],
            choices: [.keepBoth, .cancel]
        )
        #expect(steps[0].decision == .none)
        #expect(steps[1].decision == .duplicate(existingIndex: 0, sameHash: true))

        // Via the sequential planner the view drives: importing the
        // first and cancelling the second leaves exactly one copy.
        var planner = ImportBatchPlanner(existing: [])
        let first = planner.decision(for: same)
        planner.commit(candidate: same, decision: first, choice: .keepBoth)
        let second = planner.decision(for: same)
        #expect(second == .duplicate(existingIndex: 0, sameHash: true))
        planner.commit(candidate: same, decision: second, choice: .cancel)
        #expect(planner.existing.count == 1)
    }

    @Test("plan() walks a whole batch sequentially with per-file choices")
    func planBatch() {
        let candidates = [
            // duplicate of A (same hash) → keep both
            ImportCandidateIdentity(fileHash: "hash-a", title: "Alpha", author: "Ann Author"),
            // new → choice ignored
            ImportCandidateIdentity(fileHash: "hash-b", title: "Beta", author: "Bob Writer"),
            // duplicate of the just-planned Beta (title/author) → cancel
            ImportCandidateIdentity(fileHash: "hash-b2", title: "beta!", author: "bob writer"),
            // duplicate of A again (title/author) → replace
            ImportCandidateIdentity(fileHash: "hash-a9", title: "Alpha", author: "Ann Author"),
        ]
        let steps = ImportBatchPlanner.plan(
            existing: [bookA],
            candidates: candidates,
            choices: [.keepBoth, .cancel, .cancel, .replace]
        )
        #expect(steps.count == 4)
        #expect(steps[0].decision == .duplicate(existingIndex: 0, sameHash: true))
        #expect(steps[1].decision == .none)
        // Evolving library is [A, kept Alpha copy, Beta] → Beta is index 2.
        #expect(steps[2].decision == .duplicate(existingIndex: 2, sameHash: false))
        #expect(steps[3].decision == .duplicate(existingIndex: 0, sameHash: false))
        #expect(steps[3].choice == .replace)
    }
}

@Suite("Import route URL filtering (§7.4, #26)")
struct ImportRouteURLTests {
    private func url(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/\(name)") }

    @Test("Only book extensions (any case) are book URLs, incl. TXT/MD/HTML (#48)")
    func bookURLFilter() {
        #expect(ImportRouteURLs.isBookURL(url("novel.epub")))
        #expect(ImportRouteURLs.isBookURL(url("paper.PDF")))
        #expect(ImportRouteURLs.isBookURL(url("notes.txt")))
        #expect(ImportRouteURLs.isBookURL(url("essay.md")))
        #expect(ImportRouteURLs.isBookURL(url("essay.markdown")))
        #expect(ImportRouteURLs.isBookURL(url("page.html")))
        #expect(ImportRouteURLs.isBookURL(url("page.HTM")))
        #expect(!ImportRouteURLs.isBookURL(url("noextension")))
        #expect(!ImportRouteURLs.isBookURL(url("archive.zip")))
    }

    @Test("Explicit picker UTIs resolve (no silent .data fallback)")
    func explicitUTIsResolve() {
        #expect(UTType("org.idpf.epub-container") != nil)
        #expect(UTType.pdf.identifier == "com.adobe.pdf")
        #expect(UTType.plainText.identifier == "public.plain-text")
        #expect(UTType("net.daringfireball.markdown") != nil)
        #expect(UTType.html.identifier == "public.html")
    }

    @Test("bookURLs filters, preserves order, and drops exact repeats")
    func bookURLsBatch() {
        let epub = url("a.epub")
        let pdf = url("b.pdf")
        let txt = url("readme.txt")
        let result = ImportRouteURLs.bookURLs(from: [txt, epub, pdf, epub, url("c.EPUB")])
        #expect(result == [txt, epub, pdf, url("c.EPUB")])
    }

    @Test("Canonical extension resolution: text exts, sniffing, EPUB-bytes-win (#48)")
    func canonicalExtensionResolution() {
        let markdown = Data("# Heading\n\nBody words here today.\n".utf8)
        let html = Data("<!DOCTYPE html><html><body>Words here.</body></html>".utf8)
        let plain = Data("Plain paragraph words here today.\n".utf8)
        let binary = Data([0x00, 0x01, 0x02, 0xFF])

        #expect(BookImporter.canonicalExtension(ext: "md", data: markdown) == "md")
        #expect(BookImporter.canonicalExtension(ext: "markdown", data: markdown) == "markdown")
        #expect(BookImporter.canonicalExtension(ext: "htm", data: html) == "html")
        #expect(BookImporter.canonicalExtension(ext: "txt", data: plain) == "txt")
        // Foreign/missing extensions fall back to content sniffing.
        #expect(BookImporter.canonicalExtension(ext: "dat", data: html) == "html")
        #expect(BookImporter.canonicalExtension(ext: "", data: markdown) == "markdown")
        #expect(BookImporter.canonicalExtension(ext: "", data: plain) == "txt")
        // EPUB bytes under a .txt name stay EPUB (renamed-file rescue):
        // the resolver only needs the zip local-file magic here.
        #expect(BookImporter.canonicalExtension(ext: "txt", data: Data([0x50, 0x4B, 0x03, 0x04, 0x00])) == "epub")
        #expect(BookImporter.canonicalExtension(ext: "zip", data: binary) == nil)
    }
}

@Suite("Importer failure cleanup and partial import (§12, #37)")
struct ImporterFailureTests {
    // MARK: helpers

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("QRImportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ data: Data, named name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func directoryContents(_ directory: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    /// Writes an import source file into its own temp subdir (so the
    /// destination directory assertions only see importer output), and
    /// returns (sourceURL, destDirectory).
    private func makeImportDirs() throws -> (source: URL, dest: URL) {
        let root = try makeTempDirectory()
        let sourceDir = root.appendingPathComponent("incoming", isDirectory: true)
        let destDir = root.appendingPathComponent("books", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        return (sourceDir, destDir)
    }

    // MARK: failures leave nothing behind

    @Test("Truncated EPUB zip throws naming the file and leaves no orphan files")
    func truncatedEPUBLeavesNothing() async throws {
        let (sourceDir, destDir) = try makeImportDirs()
        defer { try? FileManager.default.removeItem(at: sourceDir.deletingLastPathComponent()) }

        var truncated = makeMinimalEPUB(includeMissingChapter: false)
        truncated.removeLast(10)
        let source = try write(truncated, named: "broken.epub", in: sourceDir)

        var message: String?
        do {
            _ = try await BookImporter().prepare(url: source, directory: destDir)
        } catch {
            message = error.localizedDescription
        }
        #expect(message?.contains("broken.epub") == true, "error should name the file: \(message ?? "nil")")
        #expect(directoryContents(destDir).isEmpty)
    }

    @Test("Empty EPUB/PDF/TXT/MD/HTML throw naming the file and leave no orphan files")
    func emptyFilesLeaveNothing() async throws {
        for name in ["empty.epub", "empty.pdf", "empty.txt", "empty.md", "empty.html"] {
            let (sourceDir, destDir) = try makeImportDirs()
            defer { try? FileManager.default.removeItem(at: sourceDir.deletingLastPathComponent()) }

            let source = try write(Data(), named: name, in: sourceDir)
            var message: String?
            do {
                _ = try await BookImporter().prepare(url: source, directory: destDir)
            } catch {
                message = error.localizedDescription
            }
            #expect(message?.contains(name) == true, "\(name): error should name the file: \(message ?? "nil")")
            #expect(directoryContents(destDir).isEmpty)
        }
    }

    @Test("Corrupt PDF throws naming the file and leaves no orphan files")
    func corruptPDFLeavesNothing() async throws {
        let (sourceDir, destDir) = try makeImportDirs()
        defer { try? FileManager.default.removeItem(at: sourceDir.deletingLastPathComponent()) }

        let source = try write(Data("not a pdf at all, just some bytes".utf8), named: "corrupt.pdf", in: sourceDir)
        var message: String?
        do {
            _ = try await BookImporter().prepare(url: source, directory: destDir)
        } catch {
            message = error.localizedDescription
        }
        #expect(message?.contains("corrupt.pdf") == true, "error should name the file: \(message ?? "nil")")
        #expect(directoryContents(destDir).isEmpty)
    }

    @Test("Unsupported extension with non-book binary content throws and leaves nothing")
    func unsupportedLeavesNothing() async throws {
        let (sourceDir, destDir) = try makeImportDirs()
        defer { try? FileManager.default.removeItem(at: sourceDir.deletingLastPathComponent()) }

        // Binary bytes that sniff as nothing (PNG-ish magic + NULs).
        // (Text content under a foreign extension now sniffs as a
        // text book instead — see sniffedTextImports below.)
        let source = try write(Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02, 0x00]), named: "archive.zip", in: sourceDir)
        var message: String?
        do {
            _ = try await BookImporter().prepare(url: source, directory: destDir)
        } catch {
            message = error.localizedDescription
        }
        #expect(message?.contains("archive.zip") == true)
        #expect(directoryContents(destDir).isEmpty)
    }

    // MARK: success + partial

    @Test("Clean EPUB prepares, is not partial, and writes source + token cache")
    func cleanEPUBImports() async throws {
        let (sourceDir, destDir) = try makeImportDirs()
        defer { try? FileManager.default.removeItem(at: sourceDir.deletingLastPathComponent()) }

        let source = try write(makeMinimalEPUB(includeMissingChapter: false), named: "clean.epub", in: sourceDir)
        let prepared = try await BookImporter().prepare(url: source, directory: destDir)

        #expect(prepared.format == .epub)
        #expect(prepared.chapters.count == 1)
        #expect(prepared.wordCount > 0)
        #expect(!prepared.isPartialImport)
        #expect(prepared.warnings.isEmpty)
        let contents = directoryContents(destDir)
        #expect(contents.contains(prepared.sourceFileName))
        #expect(contents.contains(prepared.tokenCacheFileName))
        #expect(TokenCacheStore.load(fileName: prepared.tokenCacheFileName, directory: destDir) != nil)
    }

    @Test("EPUB with a missing spine chapter prepares as a partial import with warnings")
    func partialEPUBIsFlagged() async throws {
        let (sourceDir, destDir) = try makeImportDirs()
        defer { try? FileManager.default.removeItem(at: sourceDir.deletingLastPathComponent()) }

        let source = try write(makeMinimalEPUB(includeMissingChapter: true), named: "partial.epub", in: sourceDir)
        let prepared = try await BookImporter().prepare(url: source, directory: destDir)

        #expect(prepared.isPartialImport)
        #expect(prepared.chapters.count == 1)
        #expect(prepared.warnings.contains(where: { $0.contains("missing.xhtml") }))

        // Discarding (user cancels the partial prompt) removes both files.
        await BookImporter().discard(prepared, directory: destDir)
        #expect(directoryContents(destDir).isEmpty)
    }

    @Test("EPUB bytes under a foreign extension are sniffed by content")
    func sniffedEPUBImports() async throws {
        let (sourceDir, destDir) = try makeImportDirs()
        defer { try? FileManager.default.removeItem(at: sourceDir.deletingLastPathComponent()) }

        let source = try write(makeMinimalEPUB(includeMissingChapter: false), named: "renamed.txt", in: sourceDir)
        let prepared = try await BookImporter().prepare(url: source, directory: destDir)
        #expect(prepared.format == .epub)
        #expect(prepared.sourceFileName.hasSuffix(".epub"))
    }

    // MARK: TXT/Markdown/HTML routing (SPEC §7.3, issue #48)

    @Test("TXT with Gutenberg markers imports, strips license, writes source + cache")
    func cleanTXTImports() async throws {
        let (sourceDir, destDir) = try makeImportDirs()
        defer { try? FileManager.default.removeItem(at: sourceDir.deletingLastPathComponent()) }

        let text = """
        Headerword release line that must vanish entirely.
        Title: Imaginary Gardens
        Author: Ada Invento

        *** START OF THE PROJECT GUTENBERG EBOOK IMAGINARY GARDENS ***

        Chapter I

        Alpha beta gamma delta epsilon zeta eta theta iota kappa.

        *** END OF THE PROJECT GUTENBERG EBOOK IMAGINARY GARDENS ***
        Footerword license line that must vanish too.
        """
        let source = try write(Data(text.utf8), named: "gardens.txt", in: sourceDir)
        let prepared = try await BookImporter().prepare(url: source, directory: destDir)

        #expect(prepared.format == .txt)
        #expect(prepared.title == "Imaginary Gardens")
        #expect(prepared.author == "Ada Invento")
        #expect(prepared.chapters.count == 1)
        #expect(prepared.sourceFileName.hasSuffix(".txt"))
        let allText = prepared.chapters.flatMap(\.tokens).map(\.text).joined(separator: " ")
        #expect(!allText.contains("Headerword"))
        #expect(!allText.contains("Footerword"))
        #expect(TokenCacheStore.load(fileName: prepared.tokenCacheFileName, directory: destDir) != nil)
    }

    @Test("Markdown imports with heading chapters and .markdown badge")
    func cleanMarkdownImports() async throws {
        let (sourceDir, destDir) = try makeImportDirs()
        defer { try? FileManager.default.removeItem(at: sourceDir.deletingLastPathComponent()) }

        let text = """
        # Titled Essay

        ## Opening Part

        Alpha beta gamma delta epsilon zeta eta theta iota kappa.

        ## Closing Part

        Lambda mu nu xi omicron pi rho sigma tau upsilon phi.
        """
        let source = try write(Data(text.utf8), named: "essay.md", in: sourceDir)
        let prepared = try await BookImporter().prepare(url: source, directory: destDir)

        #expect(prepared.format == .markdown)
        #expect(prepared.title == "Titled Essay")
        #expect(prepared.chapters.map(\.title) == ["Opening Part", "Closing Part"])
        #expect(prepared.sourceFileName.hasSuffix(".md"))
        #expect(TokenCacheStore.load(fileName: prepared.tokenCacheFileName, directory: destDir) != nil)
    }

    @Test("HTML imports with <br> line-join and .html badge")
    func cleanHTMLImports() async throws {
        let (sourceDir, destDir) = try makeImportDirs()
        defer { try? FileManager.default.removeItem(at: sourceDir.deletingLastPathComponent()) }

        let html = "<!DOCTYPE html><html><head><title>Loose Essay</title></head><body>"
            + "Softly wrapped<br>second line here<br><br>Fresh paragraph begins now.</body></html>"
        let source = try write(Data(html.utf8), named: "loose.html", in: sourceDir)
        let prepared = try await BookImporter().prepare(url: source, directory: destDir)

        #expect(prepared.format == .html)
        #expect(prepared.title == "Loose Essay")
        #expect(prepared.sourceFileName.hasSuffix(".html"))
        let tokens = prepared.chapters[0].tokens
        let second = tokens.first(where: { $0.text == "second" })
        let fresh = tokens.first(where: { $0.text == "Fresh" })
        #expect(second?.isParagraphStart == false) // single <br> joined
        #expect(fresh?.isParagraphStart == true) // double <br> broke
    }

    @Test("Text content under foreign/no extension is sniffed and imported")
    func sniffedTextImports() async throws {
        let (sourceDir, destDir) = try makeImportDirs()
        defer { try? FileManager.default.removeItem(at: sourceDir.deletingLastPathComponent()) }

        let markdown = try write(Data("# Sniffed Heading\n\nBody words arrive here today.\n".utf8),
                                 named: "renamed.dat", in: sourceDir)
        let preparedMarkdown = try await BookImporter().prepare(url: markdown, directory: destDir)
        #expect(preparedMarkdown.format == .markdown)
        #expect(preparedMarkdown.sourceFileName.hasSuffix(".markdown"))

        let html = try write(Data("<html><body><h1>Sniffed Page</h1>Body words arrive here.</body></html>".utf8),
                             named: "chapter", in: sourceDir)
        let preparedHTML = try await BookImporter().prepare(url: html, directory: destDir)
        #expect(preparedHTML.format == .html)
        #expect(preparedHTML.title == "Sniffed Page")
    }

    @Test("purgeOrphanedFiles removes only unreferenced book/cache files")
    func purgeOrphans() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try write(Data("x".utf8), named: "kept.epub", in: dir)
        _ = try write(Data("x".utf8), named: "kept.epub.tokens.json", in: dir)
        _ = try write(Data("x".utf8), named: "kept.epub.searchindex.json", in: dir)
        _ = try write(Data("x".utf8), named: "orphan.pdf", in: dir)
        _ = try write(Data("x".utf8), named: "orphan.epub.tokens.json", in: dir)
        _ = try write(Data("x".utf8), named: "orphan.searchindex.json", in: dir)
        _ = try write(Data("x".utf8), named: "orphan.txt", in: dir)
        _ = try write(Data("x".utf8), named: "unrelated.xyz", in: dir)

        let removed = BookImporter.purgeOrphanedFiles(
            referencedFileNames: ["kept.epub", "kept.epub.tokens.json", "kept.epub.searchindex.json"],
            directory: dir
        )
        #expect(removed == ["orphan.epub.tokens.json", "orphan.pdf", "orphan.searchindex.json", "orphan.txt"])
        #expect(directoryContents(dir).sorted() == ["kept.epub", "kept.epub.searchindex.json", "kept.epub.tokens.json", "unrelated.xyz"])
    }

    // MARK: minimal EPUB fixture (STORE zip, built in code)

    private func makeMinimalEPUB(includeMissingChapter: Bool) -> Data {
        let container = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let missingItem = includeMissingChapter
            ? "<item id=\"chX\" href=\"missing.xhtml\" media-type=\"application/xhtml+xml\"/>"
            : ""
        let missingRef = includeMissingChapter ? "<itemref idref=\"chX\"/>" : ""
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Generated Import Fixture</dc:title><dc:creator>Test Author</dc:creator><dc:language>en</dc:language></metadata>
        <manifest>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        \(missingItem)
        </manifest>
        <spine>\(missingRef)<itemref idref="ch1"/></spine>
        </package>
        """
        let chapter1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter One</title></head><body>
        <h1>Chapter One</h1>
        <p>Alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu.</p>
        <p>Nu xi omicron pi rho sigma tau upsilon phi chi psi omega.</p>
        </body></html>
        """
        return makeStoreZip(files: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8)),
        ])
    }

    private func makeStoreZip(files: [(String, Data)]) -> Data {
        var out: [UInt8] = []
        struct Central {
            var name: [UInt8]
            var crc: UInt32
            var size: UInt32
            var localOffset: UInt32
        }
        var centrals: [Central] = []

        func put16(_ value: UInt16) {
            out.append(UInt8(value & 0xFF))
            out.append(UInt8((value >> 8) & 0xFF))
        }
        func put32(_ value: UInt32) {
            for shift in [0, 8, 16, 24] { out.append(UInt8((value >> UInt32(shift)) & 0xFF)) }
        }

        for (name, data) in files {
            let nameBytes = [UInt8](name.utf8)
            let payload = [UInt8](data)
            let crc = crc32(data)
            let localOffset = UInt32(out.count)
            put32(0x0403_4B50)
            put16(20)
            put16(0x0800)
            put16(0) // STORE
            put16(0)
            put16(0)
            put32(crc)
            put32(UInt32(payload.count))
            put32(UInt32(payload.count))
            put16(UInt16(nameBytes.count))
            put16(0)
            out.append(contentsOf: nameBytes)
            out.append(contentsOf: payload)
            centrals.append(Central(name: nameBytes, crc: crc, size: UInt32(payload.count), localOffset: localOffset))
        }

        let centralStart = UInt32(out.count)
        for central in centrals {
            put32(0x0201_4B50)
            put16(20)
            put16(20)
            put16(0x0800)
            put16(0)
            put16(0)
            put16(0)
            put32(central.crc)
            put32(central.size)
            put32(central.size)
            put16(UInt16(central.name.count))
            put16(0)
            put16(0)
            put16(0)
            put16(0)
            put32(0)
            put32(central.localOffset)
            out.append(contentsOf: central.name)
        }
        let centralSize = UInt32(out.count) - centralStart

        put32(0x0605_4B50)
        put16(0)
        put16(0)
        put16(UInt16(centrals.count))
        put16(UInt16(centrals.count))
        put32(centralSize)
        put32(centralStart)
        put16(0)
        return Data(out)
    }

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ ((crc & 1) != 0 ? 0xEDB8_8320 : 0)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
