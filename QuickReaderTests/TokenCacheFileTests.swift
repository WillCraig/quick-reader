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

    @Test("Corrupt token-cache bytes load as nil, not a crash")
    func corruptCacheLoadsNil() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenCacheCorruptTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("book.tokens.json")
        try Data([0xFF, 0x00, 0x7B, 0x22, 0x6E, 0x6F, 0x74, 0x2D, 0x6A, 0x73, 0x6F, 0x6E]).write(to: url)
        #expect(TokenCacheStore.load(fileName: "book.tokens.json", directory: dir) == nil)
    }
}

@Suite("SHA-256 hex encoding (#124)")
struct FileHashHexTests {
    @Test("Known SHA-256 vectors encode as lowercase hex")
    func knownVectors() {
        #expect(BookImporter.fileHash(data: Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(BookImporter.fileHash(data: Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(BookImporter.fileHash(data: Data("same".utf8)) == "0967115f2813a3541eaef77de9d9d5773f1c0c04314b0bbfe4ff3b3b1c55b5d5")
        #expect(BookImporter.fileHash(data: Data([0, 1, 2, 255])) == "3d1f57c984978ef98a18378c8166c1cb8ede02c03eeb6aee7e2f121dfeee3e56")
    }

    @Test("Hex output is 64 lowercase characters")
    func hexShape() {
        let hash = BookImporter.fileHash(data: Data("Quick Reader".utf8))
        #expect(hash.count == 64)
        #expect(hash == hash.lowercased())
        #expect(hash.allSatisfy { $0.isHexDigit })
    }
}

@Suite("Token cache image sidecars (#124)")
struct TokenCacheImageSidecarTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenCacheImageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cacheWithImages(_ bytes: Data) -> TokenCacheFile {
        var cache = sampleCache()
        cache.imagePlacements = [
            TokenCacheFile.ImagePlacementData(
                chapterIndex: 0, tokenIndex: 1, href: "cover.png", altText: "Cover", data: bytes),
            TokenCacheFile.ImagePlacementData(
                chapterIndex: 0, tokenIndex: 3, href: "missing.png", altText: "Missing", data: nil),
        ]
        return cache
    }

    @Test("Old base64-in-JSON caches still load image bytes")
    func oldBase64CacheStillLoads() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let imageBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])
        let original = cacheWithImages(imageBytes)
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        object["imagePlacements"] = [
            [
                "chapterIndex": 0,
                "tokenIndex": 1,
                "href": "cover.png",
                "altText": "Cover",
                "data": imageBytes.base64EncodedString(),
            ],
            [
                "chapterIndex": 0,
                "tokenIndex": 3,
                "href": "missing.png",
                "altText": "Missing",
            ],
        ]
        let cacheURL = dir.appendingPathComponent("legacy.tokens.json")
        try JSONSerialization.data(withJSONObject: object).write(to: cacheURL)

        let loaded = try #require(TokenCacheStore.load(fileName: "legacy.tokens.json", directory: dir))
        #expect(loaded.imagePlacements.count == 2)
        #expect(loaded.imagePlacements[0].data == imageBytes)
        #expect(loaded.imagePlacements[0].href == "cover.png")
        #expect(loaded.imagePlacements[1].data == nil)
        #expect(loaded.chapters == original.chapters)

        // Decode-once: the first open rewrites old base64 caches into sidecars.
        let rewritten = try Data(contentsOf: cacheURL)
        let rewrittenText = try #require(String(data: rewritten, encoding: .utf8))
        #expect(!rewrittenText.contains(imageBytes.base64EncodedString()))
        let reloaded = try #require(TokenCacheStore.load(fileName: "legacy.tokens.json", directory: dir))
        #expect(reloaded.imagePlacements[0].data == imageBytes)
    }

    @Test("New caches keep image bytes in sidecar files, not JSON")
    func newCacheUsesSidecars() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let imageBytes = Data(repeating: 0xAB, count: 256)
        let original = cacheWithImages(imageBytes)
        TokenCacheStore.save(original, fileName: "book.tokens.json", directory: dir)

        let json = try Data(contentsOf: dir.appendingPathComponent("book.tokens.json"))
        let jsonText = try #require(String(data: json, encoding: .utf8))
        #expect(!jsonText.contains(imageBytes.base64EncodedString()))
        let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let placements = try #require(object["imagePlacements"] as? [[String: Any]])
        #expect(placements.count == 2)
        #expect(placements[0]["data"] == nil)
        #expect(placements[0]["href"] as? String == "cover.png")

        let sidecar = dir
            .appendingPathComponent("book.tokens.json.images", isDirectory: true)
            .appendingPathComponent("0")
        #expect(FileManager.default.fileExists(atPath: sidecar.path))
        #expect(try Data(contentsOf: sidecar) == imageBytes)

        let loaded = try #require(TokenCacheStore.load(fileName: "book.tokens.json", directory: dir))
        #expect(loaded == original)
    }

    @Test("Removing a token cache also removes its image sidecars")
    func removeCacheRemovesSidecars() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        TokenCacheStore.save(cacheWithImages(Data([1, 2, 3])), fileName: "book.tokens.json", directory: dir)
        let sidecarDir = dir.appendingPathComponent("book.tokens.json.images", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: sidecarDir.path))

        BookImporter.removeTokenCacheFiles(tokenCacheFileName: "book.tokens.json", directory: dir)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("book.tokens.json").path))
        #expect(!FileManager.default.fileExists(atPath: sidecarDir.path))
    }
}
