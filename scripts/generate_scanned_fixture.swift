// Generates the SPEC §13 fixture 5 scanned-style PDF locally (issue #43).
//
// Renders original prose (written for this fixture; no third-party text)
// to page images, re-encodes each as JPEG for scan-like compression
// artifacts, and embeds each image as the sole content of a PDF page —
// an image-only PDF with no text layer, mimicking a scan. Also writes
// the ground-truth sidecar "<output>.ground-truth.txt".
//
// Usage (output MUST stay outside the repo — never commit the PDF or
// page images):
//   swift scripts/generate_scanned_fixture.swift /path/outside/repo/scanned-fixture5.pdf
//   QR_SCANNED_FIXTURE_PDF=/path/outside/repo/scanned-fixture5.pdf \
//     swift test --package-path Packages/PdfIngestion \
//     --filter testLocalScannedFixtureOCRQuality
//
// Measured 2026-12-22 on an M1 Max Mac (debug): Path B classification,
// OCR recall/precision 409/410 words (99.8%). See ACCEPTANCE.md §13 #5.

import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

let pagesText: [[String]] = [
    [
        "The old lighthouse stood above the harbour where the fishing boats gathered each morning in all weathers. For forty years its keeper, Thomas Wren, climbed the narrow stairs at dawn to trim the lamp and record the weather in a leather journal.",
        "He noted the direction of the wind, the height of the tide, and the name of every vessel that passed the point before noon. On the last day of October 1894, a storm from the northeast drove three ships toward the rocks below the tower.",
        "Wren lit the great lamp early that afternoon and kept it burning through the longest night of the year. By morning the storm had passed, the harbour was calm, and every crew came safely home.",
        "The village bells rang at sunrise, and the fishermen hung a wreath of oak leaves on the lighthouse door in his honour.",
    ],
    [
        "The journal survived in the lighthouse for another fifty years, copied by hand whenever the ink began to fade. Schoolchildren from the village read it aloud in winter, learning the names of storms long before their grandparents were born.",
        "In the spring of 1926 the lamp was replaced by an electric light, and Wren retired to a cottage near the pier. He died two years later, at eighty one, still keeping a small notebook by his bed.",
        "Travellers who visit the point today can climb the tower stairs and see the iron railing his hands polished smooth. The journal now rests in the harbour museum, open at the page for the great storm.",
        "Beside it lie his brass key, a tide table for 1894, and a photograph of the crew he guided home that night.",
    ],
    [
        "The museum keeper, a patient woman named Alice Ford, shows the journal to visitors every Sunday afternoon. She explains how the entries were made, why the handwriting changes in wet weather, and what the coded marks in the margin mean.",
        "Some marks record birds sighted during migration; others note the price of coal or the state of the roads. Together they form a portrait of a working life measured in tides, lamps, and seasons.",
        "When the wind rises in autumn, Ford still climbs the tower at dusk, as Wren did, to watch the light come on. The boats below answer with their horns, and the harbour seems, for a moment, unchanged.",
        "She writes her own small entries in the notebook he left behind, continuing the record in the same careful hand.",
    ],
]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2 else {
    fail("usage: swift generate_scanned_fixture.swift <output.pdf>")
}
let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])

// Enforce "output MUST stay outside the repo" BEFORE creating any file
// (no PDF, no sidecar on rejection). The sidecar sits next to the
// output, so the same check covers it. Repo root is two levels up
// from this script (.../scripts/generate_scanned_fixture.swift).
func absolutizedFileURL(forPath path: String) -> URL {
    if path.hasPrefix("/") {
        return URL(fileURLWithPath: path)
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(path)
}

func canonicalized(_ url: URL) -> URL {
    url.resolvingSymlinksInPath().standardizedFileURL
}

let scriptURL = absolutizedFileURL(forPath: #filePath)
let repoRootURL = canonicalized(
    scriptURL.deletingLastPathComponent().deletingLastPathComponent()
)
let canonicalOutputURL = canonicalized(absolutizedFileURL(forPath: CommandLine.arguments[1]))
let repoRootPath = repoRootURL.path
let insidePrefix = repoRootPath.hasSuffix("/") ? repoRootPath : repoRootPath + "/"
if canonicalOutputURL.path == repoRootPath || canonicalOutputURL.path.hasPrefix(insidePrefix) {
    fail("output path must be outside the repository: \(canonicalOutputURL.path) is inside the repository at \(repoRootPath) (the PDF and its .ground-truth.txt sidecar must never be written inside the repo)")
}

let pageWidth: CGFloat = 612
let pageHeight: CGFloat = 792
let scale: CGFloat = 3 // ~216 dpi at US Letter
let marginX: CGFloat = 72
let topY: CGFloat = pageHeight - 84
let textWidth = pageWidth - 2 * marginX
let fontSize: CGFloat = 16
let leading: CGFloat = 26
let paragraphGap: CGFloat = 18
let fontName = "Times-Roman"

let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)

func makeCTLine(_ text: String) -> CTLine {
    let attr = NSAttributedString(string: text, attributes: [.font: font as Any])
    return CTLineCreateWithAttributedString(attr as CFAttributedString)
}

func wrappedLines(forParagraph paragraph: String) -> [String] {
    var lines: [String] = []
    var current = ""
    for word in paragraph.split(separator: " ", omittingEmptySubsequences: true).map(String.init) {
        let candidate = current.isEmpty ? word : "\(current) \(word)"
        let width = CTLineGetTypographicBounds(makeCTLine(candidate), nil, nil, nil)
        if width <= textWidth || current.isEmpty {
            current = candidate
        } else {
            lines.append(current)
            current = word
        }
    }
    if !current.isEmpty { lines.append(current) }
    return lines
}

func renderPageImage(paragraphs: [String]) -> CGImage {
    let width = Int((pageWidth * scale).rounded())
    let height = Int((pageHeight * scale).rounded())
    guard let ctx = CGContext(
        data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { fail("could not create bitmap context") }
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.scaleBy(x: scale, y: scale)
    ctx.setFillColor(CGColor(gray: 0, alpha: 1))
    var y = topY
    for (index, paragraph) in paragraphs.enumerated() {
        if index > 0 { y -= paragraphGap }
        for line in wrappedLines(forParagraph: paragraph) {
            ctx.textPosition = CGPoint(x: marginX, y: y)
            CTLineDraw(makeCTLine(line), ctx)
            y -= leading
        }
    }
    guard let image = ctx.makeImage() else { fail("could not finish page image") }
    return image
}

/// Re-encode through JPEG so the embedded page carries scan-style
/// compression artifacts instead of pristine lossless pixels.
func jpegRoundTripped(_ image: CGImage) -> CGImage {
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
        fail("could not create JPEG destination")
    }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { fail("could not encode JPEG") }
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let roundTripped = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        fail("could not decode JPEG back")
    }
    return roundTripped
}

// Build the image-only PDF: each page's sole content is its image.
var mediaBox = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
guard let consumer = CGDataConsumer(url: outputURL as CFURL),
      let pdfCtx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
    fail("could not create PDF context at \(outputURL.path)")
}
for paragraphs in pagesText {
    let image = jpegRoundTripped(renderPageImage(paragraphs: paragraphs))
    pdfCtx.beginPDFPage(nil)
    pdfCtx.draw(image, in: CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight))
    pdfCtx.endPDFPage()
}
pdfCtx.closePDF()

// Ground-truth sidecar: every paragraph, pages separated by a blank line.
var groundTruth = ""
for (pageIndex, paragraphs) in pagesText.enumerated() {
    if pageIndex > 0 { groundTruth += "\n" }
    groundTruth += paragraphs.joined(separator: "\n") + "\n"
}
let sidecarURL = URL(fileURLWithPath: outputURL.path + ".ground-truth.txt")
do {
    try groundTruth.write(to: sidecarURL, atomically: true, encoding: .utf8)
} catch {
    fail("could not write ground truth: \(error)")
}

let pdfBytes: Int
do {
    let attrs = try FileManager.default.attributesOfItem(atPath: outputURL.path)
    guard let size = attrs[.size] as? NSNumber else {
        fail("could not read back written PDF at \(outputURL.path): missing size attribute")
    }
    pdfBytes = size.intValue
} catch {
    fail("could not read back written PDF at \(outputURL.path): \(error)")
}
let wordCount = groundTruth.split(whereSeparator: { $0.isWhitespace }).count
print("wrote \(outputURL.path) (\(pdfBytes) bytes, \(pagesText.count) pages, \(wordCount) ground-truth words)")
print("wrote \(sidecarURL.path)")
print("run the fixture-5 check with: QR_SCANNED_FIXTURE_PDF=\(outputURL.path) swift test --package-path Packages/PdfIngestion --filter testLocalScannedFixtureOCRQuality")
