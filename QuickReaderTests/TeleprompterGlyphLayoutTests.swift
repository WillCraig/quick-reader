import CoreGraphics
import Foundation
import Testing
import UIKit
@testable import QuickReader

// Issue #108: computeTokenFlowY treated UTF-16 character offsets as
// NSLayoutManager glyph indexes. Layout can be exercised off-UI.

/// Holds the text storage so NSLayoutManager's unowned textStorage stays valid.
private final class LayoutFixture {
    let storage: NSTextStorage
    let layoutManager: NSLayoutManager
    let container: NSTextContainer
    let text: String
    let containerWidth: CGFloat
    let topPadding: CGFloat

    init(text: String, containerWidth: CGFloat = 120, fontSize: CGFloat = 17, topPadding: CGFloat = 40) {
        self.text = text
        self.containerWidth = containerWidth
        self.topPadding = topPadding
        storage = NSTextStorage(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: fontSize)
        ])
        layoutManager = NSLayoutManager()
        container = NSTextContainer(size: CGSize(width: containerWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
    }

    var utf16Length: Int { (text as NSString).length }
}

@Suite("Teleprompter character-to-glyph layout mapping (#108)")
struct TeleprompterGlyphLayoutTests {
    @Test("Shaped Arabic text maps a later token off the UTF-16 character index")
    func arabicCharacterIndexIsNotGlyphIndex() throws {
        let text = String(repeating: "مرحبا ", count: 30) + "ENDTOKEN"
        let fixture = LayoutFixture(text: text)
        let range = (text as NSString).range(of: "ENDTOKEN")
        try #require(range.location != NSNotFound)
        try #require(fixture.layoutManager.numberOfGlyphs != fixture.utf16Length)

        let mapped = try #require(TeleprompterGlyphLayout.glyphIndex(
            forCharacterRange: range,
            layoutManager: fixture.layoutManager
        ))
        let expected = fixture.layoutManager.glyphRange(
            forCharacterRange: range,
            actualCharacterRange: nil
        ).location
        #expect(mapped == expected)
        #expect(mapped != range.location)
    }

    @Test("Flow Y for a shaped token uses the mapped glyph's line, not the UTF-16 offset")
    func flowYUsesMappedGlyphLine() throws {
        let text = String(repeating: "مرحبا ", count: 30) + "ENDTOKEN"
        let fixture = LayoutFixture(text: text, containerWidth: 120)
        let ns = text as NSString
        let range = ns.range(of: "ENDTOKEN")
        try #require(range.location != NSNotFound)

        let mappedGlyph = fixture.layoutManager.glyphRange(
            forCharacterRange: range,
            actualCharacterRange: nil
        ).location
        let buggyGlyph = min(range.location, fixture.layoutManager.numberOfGlyphs - 1)
        let mappedLine = fixture.layoutManager.lineFragmentRect(forGlyphAt: mappedGlyph, effectiveRange: nil)
        let buggyLine = fixture.layoutManager.lineFragmentRect(forGlyphAt: buggyGlyph, effectiveRange: nil)
        try #require(mappedLine.minY != buggyLine.minY || mappedGlyph != buggyGlyph)

        let expected = TeleprompterSync.flowY(
            lineY: mappedLine.minY,
            glyphX: fixture.layoutManager.location(forGlyphAt: mappedGlyph).x,
            lineHeight: mappedLine.height,
            containerWidth: fixture.containerWidth,
            topPadding: fixture.topPadding
        )
        let buggy = TeleprompterSync.flowY(
            lineY: buggyLine.minY,
            glyphX: fixture.layoutManager.location(forGlyphAt: buggyGlyph).x,
            lineHeight: buggyLine.height,
            containerWidth: fixture.containerWidth,
            topPadding: fixture.topPadding
        )

        let flowY = TeleprompterGlyphLayout.tokenFlowY(
            tokenNSRanges: [range],
            layoutManager: fixture.layoutManager,
            containerWidth: fixture.containerWidth,
            topPadding: fixture.topPadding
        )
        let actual = try #require(flowY.last)
        #expect(actual == expected)
        #expect(actual != buggy)
    }

    @Test("ASCII tokens still map to the matching glyph and stay on the laid-out line")
    func asciiIdentityMapping() throws {
        let fixture = LayoutFixture(text: "hello world", containerWidth: 400)
        let range = NSRange(location: 6, length: 5) // "world"
        let mapped = try #require(TeleprompterGlyphLayout.glyphIndex(
            forCharacterRange: range,
            layoutManager: fixture.layoutManager
        ))
        #expect(mapped == fixture.layoutManager.glyphIndexForCharacter(at: 6))

        let flowY = TeleprompterGlyphLayout.tokenFlowY(
            tokenNSRanges: [NSRange(location: 0, length: 5), range],
            layoutManager: fixture.layoutManager,
            containerWidth: fixture.containerWidth,
            topPadding: fixture.topPadding
        )
        #expect(flowY.count == 2)
        #expect(flowY[1] > flowY[0])
    }

    @Test("Combining marks still resolve through a glyph range")
    func combiningMarksMapToGlyph() throws {
        let text = "cafe\u{0301} naive"
        let fixture = LayoutFixture(text: text, containerWidth: 400)
        let range = (text as NSString).range(of: "naive")
        try #require(range.location != NSNotFound)
        let mapped = try #require(TeleprompterGlyphLayout.glyphIndex(
            forCharacterRange: range,
            layoutManager: fixture.layoutManager
        ))
        let expected = fixture.layoutManager.glyphRange(
            forCharacterRange: range,
            actualCharacterRange: nil
        ).location
        #expect(mapped == expected)
        #expect(mapped < fixture.layoutManager.numberOfGlyphs)
    }

    @Test("Empty ranges and out-of-bounds indexes return no glyph")
    func emptyAndOutOfBoundsAreSafe() {
        let fixture = LayoutFixture(text: "hello", containerWidth: 400)
        #expect(TeleprompterGlyphLayout.glyphIndex(
            forCharacterRange: NSRange(location: 0, length: 0),
            layoutManager: fixture.layoutManager
        ) == nil)
        #expect(TeleprompterGlyphLayout.glyphIndex(
            forCharacterRange: NSRange(location: 10_000, length: 1),
            layoutManager: fixture.layoutManager
        ) == nil)
        #expect(TeleprompterGlyphLayout.glyphIndex(
            forCharacterRange: NSRange(location: NSNotFound, length: 1),
            layoutManager: fixture.layoutManager
        ) == nil)
        #expect(TeleprompterGlyphLayout.glyphIndex(
            forCharacterRange: NSRange(location: 0, length: 1),
            layoutManager: NSLayoutManager()
        ) == nil)

        let flowY = TeleprompterGlyphLayout.tokenFlowY(
            tokenNSRanges: [
                NSRange(location: 0, length: 5),
                NSRange(location: 5, length: 0),
                NSRange(location: 10_000, length: 1)
            ],
            layoutManager: fixture.layoutManager,
            containerWidth: fixture.containerWidth,
            topPadding: fixture.topPadding
        )
        #expect(flowY.count == 3)
        #expect(flowY[1] == flowY[0])
        #expect(flowY[2] == flowY[0])
    }
}
