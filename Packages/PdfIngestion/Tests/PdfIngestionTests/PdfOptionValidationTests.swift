import XCTest
import CoreGraphics
@testable import PdfIngestion

/// Regression coverage for issue #142: public PdfIngestion option
/// structs used to accept arbitrary `edgeFraction`, repetition
/// thresholds, and `renderScale` values.
final class PdfOptionValidationTests: XCTestCase {

    private let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)

    // MARK: - Stored values

    func testDefaultOptionsKeepDocumentedValues() {
        let reflow = PdfReflowOptions()
        XCTAssertEqual(reflow.headerFooterRepetitionThreshold, 0.6)
        XCTAssertEqual(reflow.headerFooterMinimumPages, 3)
        XCTAssertEqual(reflow.edgeFraction, 0.12)
        XCTAssertTrue(reflow.extractEmphasis)

        let ocr = PdfOCROptions()
        XCTAssertEqual(ocr.renderScale, 3)
        XCTAssertNil(ocr.recognitionLanguages)
    }

    func testInRangeOptionValuesArePreserved() {
        let reflow = PdfReflowOptions(
            headerFooterRepetitionThreshold: 0.8,
            headerFooterMinimumPages: 4,
            edgeFraction: 0.2,
            extractEmphasis: false)
        XCTAssertEqual(reflow.headerFooterRepetitionThreshold, 0.8)
        XCTAssertEqual(reflow.headerFooterMinimumPages, 4)
        XCTAssertEqual(reflow.edgeFraction, 0.2)
        XCTAssertFalse(reflow.extractEmphasis)

        let ocr = PdfOCROptions(recognitionLanguages: ["en-US"], renderScale: 2)
        XCTAssertEqual(ocr.renderScale, 2)
        XCTAssertEqual(ocr.recognitionLanguages, ["en-US"])
    }

    func testEdgeFractionAboveHalfIsClampedIntoSafeRange() {
        for raw in [0.500_000_1, 0.51, 0.9, 1.0, 12.0] {
            let options = PdfReflowOptions(edgeFraction: raw)
            XCTAssertGreaterThanOrEqual(options.edgeFraction, 0, "raw \(raw)")
            XCTAssertLessThan(
                options.edgeFraction, 0.5,
                "edgeFraction \(raw) must stay below 0.5 so top and bottom zones cannot cover the page")
        }
    }

    func testNegativeAndNonFiniteEdgeFractionAreClamped() {
        for raw in [-0.1, -3.0, Double.nan, Double.infinity, -Double.infinity] {
            let options = PdfReflowOptions(edgeFraction: raw)
            XCTAssertTrue(options.edgeFraction.isFinite, "raw \(raw)")
            XCTAssertGreaterThanOrEqual(options.edgeFraction, 0, "raw \(raw)")
            XCTAssertLessThan(options.edgeFraction, 0.5, "raw \(raw)")
        }
    }

    func testNonPositiveRepetitionThresholdIsClampedToPositiveRange() {
        for raw in [0.0, -0.1, -1.0, Double.nan, Double.infinity, -Double.infinity] {
            let options = PdfReflowOptions(headerFooterRepetitionThreshold: raw)
            XCTAssertTrue(options.headerFooterRepetitionThreshold.isFinite, "raw \(raw)")
            XCTAssertGreaterThan(
                options.headerFooterRepetitionThreshold, 0,
                "threshold \(raw) must be positive so unique edge lines are not stripped")
            XCTAssertLessThanOrEqual(options.headerFooterRepetitionThreshold, 1, "raw \(raw)")
        }
    }

    func testRepetitionThresholdAboveOneIsClamped() {
        let options = PdfReflowOptions(headerFooterRepetitionThreshold: 1.5)
        XCTAssertEqual(options.headerFooterRepetitionThreshold, 1)
    }

    func testNonFiniteAndNonPositiveRenderScaleAreClamped() {
        for raw: CGFloat in [.nan, .infinity, -.infinity, 0, -1, -0.5] {
            let options = PdfOCROptions(renderScale: raw)
            XCTAssertTrue(options.renderScale.isFinite, "raw \(raw)")
            XCTAssertGreaterThan(
                options.renderScale, 0,
                "renderScale \(raw) must be finite and > 0")
        }
    }

    func testMutatingOptionPropertiesStillClampsInvalidValues() {
        var reflow = PdfReflowOptions()
        reflow.edgeFraction = 0.9
        reflow.headerFooterRepetitionThreshold = 0
        XCTAssertLessThan(reflow.edgeFraction, 0.5)
        XCTAssertGreaterThan(reflow.headerFooterRepetitionThreshold, 0)

        var ocr = PdfOCROptions()
        ocr.renderScale = .nan
        XCTAssertTrue(ocr.renderScale.isFinite)
        XCTAssertGreaterThan(ocr.renderScale, 0)
    }

    // MARK: - Behaviour the invalid values used to cause

    func testOversizedEdgeFractionDoesNotStripRepeatedBodyText() {
        // Mid-page body text repeated on every page. With an unclamped
        // edgeFraction > 0.5 every line is an "edge", so repetition
        // stripping would delete this sentence.
        let body = "Repeated body sentence that must survive."
        let pages = (0..<3).map { pageIndex in
            [
                boundedLine("Unique header \(pageIndex)", y: 750, pageIndex: pageIndex),
                boundedLine(body, y: 390, pageIndex: pageIndex),
                boundedLine("Closing body line \(pageIndex).", y: 360, pageIndex: pageIndex),
            ]
        }
        let stripped = PdfLineExtractor.strippingHeadersFooters(
            pages: pages,
            options: PdfReflowOptions(edgeFraction: 0.9))
        for page in stripped {
            XCTAssertTrue(
                page.map(\.text).contains(body),
                "body text was stripped: \(page.map(\.text))")
        }
    }

    func testNonPositiveThresholdDoesNotStripUniqueEdgeLines() {
        // Each page has a distinct header. Digits are wild-carded for
        // repetition matching, so the heads must differ by more than a
        // page number. A non-positive threshold treats every counted
        // edge key as "repeated" and deletes them.
        let headers = ["Alpha running head", "Beta running head", "Gamma running head"]
        let bodies = [
            "Opening body text stays put.",
            "Middle body text stays put.",
            "Closing body text stays put.",
        ]
        let pages = (0..<3).map { pageIndex in
            [
                boundedLine(headers[pageIndex], y: 750, pageIndex: pageIndex),
                boundedLine(bodies[pageIndex], y: 390, pageIndex: pageIndex),
            ]
        }
        for threshold in [0.0, -1.0] {
            let stripped = PdfLineExtractor.strippingHeadersFooters(
                pages: pages,
                options: PdfReflowOptions(headerFooterRepetitionThreshold: threshold))
            for (pageIndex, page) in stripped.enumerated() {
                XCTAssertEqual(
                    page.map(\.text),
                    [headers[pageIndex], bodies[pageIndex]],
                    "threshold \(threshold) stripped unique edge text")
            }
        }
    }

    func testInvalidRenderScaleDoesNotReachPageRendering() throws {
        // `makeReadable` feeds `options.renderScale` into `renderPage`.
        // After clamping, a non-finite/non-positive scale must not be
        // stored, so OCR never sees NaN/zero/negative.
        for raw: CGFloat in [.nan, 0, -2] {
            let scale = PdfOCROptions(renderScale: raw).renderScale
            XCTAssertTrue(scale.isFinite && scale > 0, "stored scale \(scale) from \(raw)")
            let dimensions = try PdfIngestor.validatedRenderDimensions(
                pageWidth: 612, pageHeight: 792, scale: scale)
            XCTAssertGreaterThan(dimensions.width, 0)
            XCTAssertGreaterThan(dimensions.height, 0)
        }
    }

    private func boundedLine(_ text: String, y: CGFloat, pageIndex: Int) -> ExtractedLine {
        ExtractedLine(
            text: text,
            bounds: CGRect(x: 72, y: y, width: 400, height: 12),
            pageRect: pageRect,
            pageIndex: pageIndex,
            isBold: false,
            isItalic: false,
            hasReliableBounds: true)
    }
}
