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

        let allowedSources = Set(FixtureSource.allCases)
        let allowedStatuses = Set(FixtureStatus.allCases)
        for fixture in manifest.fixtures {
            XCTAssertFalse(fixture.name.isEmpty, fixture.id)
            XCTAssertTrue(allowedSources.contains(fixture.source), "\(fixture.id): \(fixture.source)")
            XCTAssertFalse(fixture.licenseBasis.isEmpty, "\(fixture.id) must state its license basis")
            XCTAssertGreaterThan(fixture.importTimeBudgetSec, 0, fixture.id)
            XCTAssertTrue(allowedStatuses.contains(fixture.status), "\(fixture.id): \(fixture.status)")
            XCTAssertFalse(fixture.notes.isEmpty, fixture.id)
            if let range = fixture.expectedWordCountRange {
                XCTAssertLessThanOrEqual(range.lowerBound, range.upperBound, fixture.id)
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

        XCTAssertEqual(entry.source, .generated)
        XCTAssertEqual(entry.status, .automated)
        XCTAssertTrue(entry.generatedNotCommitted)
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
            range.contains(novel.expectedWordCount),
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
        XCTAssertEqual(mill.source, .gutenberg)
        XCTAssertEqual(mill.status, .measured)
        XCTAssertFalse(mill.generatedNotCommitted)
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
            millRange.contains(30_632),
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
        XCTAssertEqual(turing.status, .measured)
        let turingRange = try XCTUnwrap(turing.expectedWordCountRange)
        XCTAssertTrue(
            turingRange.contains(11_768),
            "Turing range \(turingRange) must contain measured 11768 (±1%)"
        )
        let turingKnown = try XCTUnwrap(turing.knownSentence)
        XCTAssertEqual(turingKnown.chapterIndex, 0)
        XCTAssertEqual(turingKnown.tokenIndex, 23)
        XCTAssertTrue(turingKnown.text.hasPrefix("I propose to consider"))

        // Chalmers (Gwern-hosted 2016 reprint, 54pp): reflow,
        // 26,381 tokens, 1.30 s, first body sentence at token 10.
        let chalmers = try XCTUnwrap(manifest.fixture(id: "chalmers-singularity-pdf"))
        XCTAssertEqual(chalmers.status, .measured)
        let chalmersRange = try XCTUnwrap(chalmers.expectedWordCountRange)
        XCTAssertTrue(
            chalmersRange.contains(26_381),
            "Chalmers range \(chalmersRange) must contain measured 26381 (±1%)"
        )
        let chalmersKnown = try XCTUnwrap(chalmers.knownSentence)
        XCTAssertEqual(chalmersKnown.chapterIndex, 0)
        XCTAssertEqual(chalmersKnown.tokenIndex, 10)
        XCTAssertTrue(chalmersKnown.text.hasPrefix("What happens when machines"))

        let vinge = try XCTUnwrap(manifest.fixture(id: "vinge-singularity-html"))
        XCTAssertEqual(vinge.status, .manual)
        XCTAssertNil(vinge.expectedWordCountRange)

        for id in ["turing-computing-machinery", "vinge-singularity-html", "chalmers-singularity-pdf"] {
            let entry = try XCTUnwrap(manifest.fixture(id: id), id)
            XCTAssertFalse(entry.generatedNotCommitted, id)
            XCTAssertNil(entry.generatedBy, id)
        }

        let scanned = try XCTUnwrap(manifest.fixture(id: "scanned-page-pdf"))
        XCTAssertEqual(scanned.source, .generated)
        XCTAssertEqual(scanned.status, .measured)
        XCTAssertTrue(scanned.generatedNotCommitted)
        XCTAssertNotNil(scanned.generatedBy)
        let scannedRange = try XCTUnwrap(scanned.expectedWordCountRange)
        XCTAssertEqual(scannedRange, 406...414)
        XCTAssertTrue(scannedRange.contains(410), "scanned range must contain the 410-word ground truth")
    }

    func testUnknownSourceAndStatusFailAtDecode() throws {
        XCTAssertThrowsError(
            try decodeManifest(replacing: "\"source\": \"gutenberg\"", with: "\"source\": \"wikipedia\""),
            "unknown source must fail at decode, not survive as a free-form string"
        )
        XCTAssertThrowsError(
            try decodeManifest(replacing: "\"status\": \"measured\"", with: "\"status\": \"guessed\""),
            "unknown status must fail at decode, not survive as a free-form string"
        )
    }

    func testWordCountRangeRejectsMissingOneElementAndInvertedBounds() throws {
        XCTAssertThrowsError(
            try decodeManifest(replacing: "\"expectedWordCountRange\": [30325, 30938]", with: "\"expectedWordCountRange\": []"),
            "an empty range is missing both bounds and must fail at decode"
        )
        XCTAssertThrowsError(
            try decodeManifest(replacing: "\"expectedWordCountRange\": [30325, 30938]", with: "\"expectedWordCountRange\": [30325]"),
            "a 1-element range must fail at decode rather than later at [0]/[1]"
        )
        XCTAssertThrowsError(
            try decodeManifest(replacing: "\"expectedWordCountRange\": [30325, 30938]", with: "\"expectedWordCountRange\": [30938, 30325]"),
            "an inverted range must fail at decode"
        )
        XCTAssertThrowsError(
            try decodeManifest(removingKey: "expectedWordCountRange"),
            "a missing expectedWordCountRange key must fail at decode"
        )
        XCTAssertNoThrow(
            try decodeManifest(replacing: "\"expectedWordCountRange\": [30325, 30938]", with: "\"expectedWordCountRange\": null"),
            "null remains the honest unmeasured value"
        )
    }

    func testScannedFixtureIsGeneratedByManualScriptNotAtTestTime() throws {
        let manifest = try AcceptanceSupport.loadManifest()
        let scanned = try XCTUnwrap(manifest.fixture(id: "scanned-page-pdf"))

        XCTAssertTrue(
            scanned.generatedNotCommitted,
            "fixture 5 bytes are generated and never committed"
        )
        XCTAssertTrue(
            scanned.generatedBy?.contains("scripts/generate_scanned_fixture.swift") ?? false,
            "fixture 5 must name the manually run generator script"
        )
        XCTAssertFalse(
            scanned.licenseBasis.lowercased().contains("generated at test time"),
            "fixture 5 license basis must not claim test-time generation"
        )
        XCTAssertFalse(
            scanned.licenseBasis.lowercased().contains("at test time"),
            "fixture 5 is produced by a manually run script; the OCR test skips without that local PDF"
        )

        let novel = try XCTUnwrap(manifest.fixture(id: "synthetic-novel-520-page-epub"))
        XCTAssertTrue(
            novel.licenseBasis.lowercased().contains("at test time"),
            "fixture 6 is the in-process generated novel"
        )
    }

    func testManifestJSONUsesClosedVocabularyAndReadableRangeArrays() throws {
        let json = try String(contentsOf: AcceptanceSupport.manifestURL, encoding: .utf8)
        XCTAssertFalse(json.contains("generatedAtTestTime"), "renamed flag must not linger in the JSON")
        XCTAssertTrue(json.contains("\"generatedNotCommitted\""))
        XCTAssertTrue(json.contains("\"expectedWordCountRange\": [30325, 30938]"))
        XCTAssertTrue(json.contains("\"source\": \"gutenberg\""))
        XCTAssertTrue(json.contains("\"status\": \"measured\""))
        XCTAssertTrue(json.contains("\"status\": \"manual\""))
        XCTAssertTrue(json.contains("\"status\": \"automated\""))
    }

    private func decodeManifest(
        replacing needle: String? = nil,
        with replacement: String? = nil,
        removingKey: String? = nil
    ) throws -> FixtureManifest {
        var json = try String(contentsOf: AcceptanceSupport.manifestURL, encoding: .utf8)
        if let needle, let replacement {
            XCTAssertTrue(json.contains(needle), "manifest fixture setup must contain \(needle)")
            json = json.replacingOccurrences(of: needle, with: replacement)
        }
        if let removingKey {
            json = json.replacingOccurrences(
                of: "\\n\\s*\"\(removingKey)\": \\[[^\\]]*\\],",
                with: "",
                options: .regularExpression
            )
        }
        return try JSONDecoder().decode(FixtureManifest.self, from: Data(json.utf8))
    }
}
