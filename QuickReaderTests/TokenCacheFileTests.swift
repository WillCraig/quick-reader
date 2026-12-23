import Foundation
import RsvpEngine
import Testing
@testable import QuickReader

// Token cache on-disk format: packed encoding round-trips losslessly,
// legacy (full [[Token]]) caches still decode, and the packed form is
// materially smaller than the legacy JSON it replaces (a 215k-word
// novel was a 38 MB cache file before packing).

private func cacheToken(
    _ text: String, chapter: Int, index: Int, offset: Int,
    paragraphStart: Bool = false, heading: Bool = false,
    italic: Bool = false, bold: Bool = false,
    punct: PunctuationClass = .none
) -> Token {
    Token(text: text, chapterIndex: chapter, tokenIndex: index, characterOffset: offset,
          isParagraphStart: paragraphStart, isHeading: heading,
          isItalic: italic, isBold: bold, punctuationClass: punct)
}

private func sampleCache() -> TokenCacheFile {
    TokenCacheFile(
        chapters: [
            [
                cacheToken("Chapter", chapter: 0, index: 0, offset: 0, paragraphStart: true, heading: true),
                cacheToken("One,", chapter: 0, index: 1, offset: 8, punct: .comma),
                cacheToken("italic", chapter: 0, index: 2, offset: 14, italic: true),
                cacheToken("bold;", chapter: 0, index: 3, offset: 21, bold: true, punct: .semicolonColon),
                cacheToken("end.", chapter: 0, index: 4, offset: 27, punct: .sentenceEnd),
                cacheToken("para.", chapter: 0, index: 5, offset: 32, punct: .paragraphEnd),
                cacheToken("other—", chapter: 0, index: 6, offset: 38, punct: .other),
            ],
            [
                cacheToken("Next", chapter: 1, index: 0, offset: 0, paragraphStart: true),
                cacheToken("chapter.", chapter: 1, index: 1, offset: 5, punct: .paragraphEnd),
            ],
        ],
        chapterTitles: ["Chapter One", "Next"],
        footnotes: [FootnoteRef(id: "fn1", chapterIndex: 0, tokenIndex: 4, text: "note text")],
        tableRefs: [TokenCacheFile.TableMarker(chapterIndex: 0, tokenIndex: 2, rows: [["a"]], caption: "cap")])
}

@Suite("Token cache packed format")
struct TokenCacheFileTests {
    @Test("Packed encoding round-trips every token field exactly")
    func roundTrip() throws {
        let original = sampleCache()
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(TokenCacheFile.self, from: data)
        #expect(decoded == original)
    }

    @Test("Packed encoding is much smaller than legacy [[Token]] JSON")
    func compactSize() throws {
        let words = ["the", "quick", "brown", "whale,", "harpoon.", "Call", "me", "Ishmael;" ]
        var chapters: [[Token]] = []
        var offset = 0
        for chapter in 0..<10 {
            var tokens: [Token] = []
            for index in 0..<2000 {
                let text = words[(chapter + index) % words.count]
                tokens.append(cacheToken(
                    text, chapter: chapter, index: index, offset: offset,
                    paragraphStart: index % 50 == 0,
                    punct: text.hasSuffix(".") ? .sentenceEnd : (text.hasSuffix(",") ? .comma : .none)))
                offset += text.count + 1
            }
            chapters.append(tokens)
        }
        let cache = TokenCacheFile(
            chapters: chapters,
            chapterTitles: (0..<10).map { "Chapter \($0 + 1)" })
        let packedBytes = try JSONEncoder().encode(cache).count
        let legacyBytes = try JSONEncoder().encode(chapters).count
        #expect(packedBytes < legacyBytes / 2, "packed \(packedBytes) vs legacy \(legacyBytes)")
    }

    @Test("Legacy full-token caches still decode")
    func legacyDecode() throws {
        // The pre-packed on-disk shape: `chapters` as full [[Token]]
        // plus chapterTitles, no packed key, none of the newer keys.
        struct LegacyProbe: Codable {
            var chapters: [[Token]]
            var chapterTitles: [String]
        }
        let original = sampleCache()
        let legacy = LegacyProbe(chapters: original.chapters, chapterTitles: original.chapterTitles)
        let data = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(TokenCacheFile.self, from: data)
        #expect(decoded.chapters == original.chapters)
        #expect(decoded.chapterTitles == original.chapterTitles)
        #expect(decoded.footnotes.isEmpty)
        #expect(decoded.tableRefs.isEmpty)
    }

    @Test("Store save/load round-trips through a temp directory")
    func storeRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let original = sampleCache()
        TokenCacheStore.save(original, fileName: "book.tokens.json", directory: dir)
        let loaded = TokenCacheStore.load(fileName: "book.tokens.json", directory: dir)
        #expect(loaded == original)
    }
}
