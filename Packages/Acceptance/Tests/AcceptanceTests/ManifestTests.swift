import Acceptance
import Foundation
import XCTest

/// SPEC §13 manifest acceptance: `fixtures/manifest.json` must carry all
/// six fixtures with the required fields, honest generated-vs-real flags,
/// and — for the generated novel — numbers that match the in-code
/// generator exactly, so manifest and generator can never drift apart.
final class ManifestTests: XCTestCase {

    func testManifestHasAllSixFixturesWithRequiredFields() throws {
        let manifest = try AcceptanceSupport.loadManifest()

        XCTAssertEqual(manifest.fixtures.count, 6, "SPEC §13 lists exactly 6 fixtures")
        XCTAssertEqual(
            Set(manifest.fixtures.map(\.id)),
            [
                "mill-utilitarianism",
                "turing-computing-machinery",
                "vinge-singularity-html",
                "chalmers-singularity-pdf",
                "scanned-page-pdf",
                "synthetic-novel-520-page-epub",
            ]
        )

        let allowedSources: Set<String> = ["gutenberg", "public", "generated"]
        for fixture in manifest.fixtures {
            XCTAssertFalse(fixture.name.isEmpty, fixture.id)
            XCTAssertTrue(allowedSources.contains(fixture.source), "\(fixture.id): \(fixture.source)")
            XCTAssertFalse(fixture.licenseBasis.isEmpty, "\(fixture.id) must state its license basis")
            XCTAssertGreaterThan(fixture.importTimeBudgetSec, 0, fixture.id)
            XCTAssertFalse(fixture.status.isEmpty, fixture.id)
            XCTAssertFalse(fixture.notes.isEmpty, fixture.id)
            if let range = fixture.expectedWordCountRange {
                XCTAssertEqual(range.count, 2, "\(fixture.id) range must be [min, max]")
                XCTAssertLessThanOrEqual(range[0], range[1], fixture.id)
            }
            if let known = fixture.knownSentence {
                XCTAssertFalse(known.text.isEmpty, fixture.id)
                XCTAssertGreaterThanOrEqual(known.chapterIndex, 0, fixture.id)
                XCTAssertGreaterThanOrEqual(known.tokenIndex, 0, fixture.id)
            }
        }
    }

    func testGeneratedNovelEntryMatchesBuilderExactly() throws {
        let manifest = try AcceptanceSupport.loadManifest()
        let entry = try XCTUnwrap(manifest.fixture(id: "synthetic-novel-520-page-epub"))
        let novel = SyntheticNovelBuilder.make()

        XCTAssertEqual(entry.source, "generated")
        XCTAssertTrue(entry.generatedAtTestTime)
        XCTAssertNotNil(entry.generatedBy)
        XCTAssertFalse(entry.generatedBy?.isEmpty ?? true)

        // Pin the exact generated size: 26×20×2×5×10 = 52,000 regular body
        // words, +1 because the 11-word known sentence replaces a 10-word
        // generated one, +52 heading words ("Chapter N" × 26) = 52,053.
        XCTAssertEqual(novel.expectedWordCount, 52_053)
        XCTAssertEqual(entry.expectedChapters, novel.expectedChapterCount)
        XCTAssertEqual(entry.expectedChapters, 26)

        let range = try XCTUnwrap(entry.expectedWordCountRange)
        XCTAssertTrue(
            range[0] <= novel.expectedWordCount && novel.expectedWordCount <= range[1],
            "manifest range \(range) must contain generated count \(novel.expectedWordCount) (±1% per §13)"
        )

        let known = try XCTUnwrap(entry.knownSentence)
        XCTAssertEqual(known.text, novel.knownSentenceText)
        XCTAssertEqual(known.chapterIndex, novel.knownSentenceChapterIndex)
        XCTAssertEqual(known.tokenIndex, novel.knownSentenceTokenIndex)

    }

    func testRealFixturesAreFlaggedNotGeneratedWithLicenseBasis() throws {
        let manifest = try AcceptanceSupport.loadManifest()

        let mill = try XCTUnwrap(manifest.fixture(id: "mill-utilitarianism"))
        XCTAssertEqual(mill.source, "gutenberg")
        XCTAssertFalse(mill.generatedAtTestTime)
        XCTAssertNil(mill.generatedBy)
        XCTAssertTrue(
            mill.licenseBasis.lowercased().contains("public domain"),
            "Mill basis must cite public domain: \(mill.licenseBasis)"
        )
        XCTAssertTrue(
            (mill.licenseBasis + mill.notes).contains("FixturesLocal"),
            "Mill entry must point at the gitignored local-fetch directory"
        )

        // Measured 2026-12-22 with EpubKit on the fetched pg11224.epub
        // (debug Mac): 3 spine chapters, 30,632 tokens, import 1.758 s.
        // Pinned here so parser drift on the real file fails loudly.
        XCTAssertEqual(mill.expectedChapters, 3)
        let millRange = try XCTUnwrap(mill.expectedWordCountRange)
        XCTAssertTrue(
            millRange[0] <= 30_632 && 30_632 <= millRange[1],
            "Mill range \(millRange) must contain measured 30632 (±1%)"
        )
        let millKnown = try XCTUnwrap(mill.knownSentence)
        XCTAssertEqual(millKnown.chapterIndex, 1)
        XCTAssertEqual(millKnown.tokenIndex, 1)
        XCTAssertTrue(millKnown.text.hasPrefix("The author of this essay"))

        // Measured 2026-12-22 with PdfIngestion on locally supplied
        // copies (issue #42, debug Mac; counts only, files never
        // committed — see manifest notes for the exact copies):
        // Turing (UMBC born-digital, 22pp): reflow, 11,768 tokens,
        // 0.40 s, opening sentence at chapter 0 token 23.
        let turing = try XCTUnwrap(manifest.fixture(id: "turing-computing-machinery"))
        let turingRange = try XCTUnwrap(turing.expectedWordCountRange)
        XCTAssertTrue(
            turingRange[0] <= 11_768 && 11_768 <= turingRange[1],
            "Turing range \(turingRange) must contain measured 11768 (±1%)"
        )
        let turingKnown = try XCTUnwrap(turing.knownSentence)
        XCTAssertEqual(turingKnown.chapterIndex, 0)
        XCTAssertEqual(turingKnown.tokenIndex, 23)
        XCTAssertTrue(turingKnown.text.hasPrefix("I propose to consider"))

        // Chalmers (Gwern-hosted 2016 reprint, 54pp): reflow,
        // 26,381 tokens, 1.30 s, first body sentence at token 10.
        let chalmers = try XCTUnwrap(manifest.fixture(id: "chalmers-singularity-pdf"))
        let chalmersRange = try XCTUnwrap(chalmers.expectedWordCountRange)
        XCTAssertTrue(
            chalmersRange[0] <= 26_381 && 26_381 <= chalmersRange[1],
            "Chalmers range \(chalmersRange) must contain measured 26381 (±1%)"
        )
        let chalmersKnown = try XCTUnwrap(chalmers.knownSentence)
        XCTAssertEqual(chalmersKnown.chapterIndex, 0)
        XCTAssertEqual(chalmersKnown.tokenIndex, 10)
        XCTAssertTrue(chalmersKnown.text.hasPrefix("What happens when machines"))

        for id in ["turing-computing-machinery", "vinge-singularity-html", "chalmers-singularity-pdf"] {
            let entry = try XCTUnwrap(manifest.fixture(id: id), id)
            XCTAssertFalse(entry.generatedAtTestTime, id)
            XCTAssertNil(entry.generatedBy, id)
        }

        let scanned = try XCTUnwrap(manifest.fixture(id: "scanned-page-pdf"))
        XCTAssertEqual(scanned.source, "generated")
        XCTAssertTrue(scanned.generatedAtTestTime)
        XCTAssertNotNil(scanned.generatedBy)
    }
}
