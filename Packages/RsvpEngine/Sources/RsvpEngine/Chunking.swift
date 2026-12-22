import Foundation

/// One RSVP frame in chunk mode (§4.3: 1 / 2 / 3 words per frame).
public struct Chunk: Codable, Equatable, Sendable {
    public var tokens: [Token]

    public init(tokens: [Token]) {
        self.tokens = tokens
    }

    public var text: String {
        tokens.map(\.text).joined(separator: " ")
    }

    public var isEmpty: Bool { tokens.isEmpty }

    /// Anchor token index: the middle word — `count / 2`, i.e. index 1 for
    /// both 3-word chunks (exact middle) and 2-word chunks (upper middle),
    /// 0 for single words. The ORP anchors on this token (§4.3/§4.1).
    public var anchorTokenIndex: Int {
        guard !tokens.isEmpty else { return 0 }
        return min(tokens.count / 2, tokens.count - 1)
    }

    public var anchorToken: Token? {
        guard tokens.indices.contains(anchorTokenIndex) else { return nil }
        return tokens[anchorTokenIndex]
    }

    /// ORP index within the anchor word (see `ORP`).
    public var orpIndexInAnchorWord: Int {
        guard let anchor = anchorToken else { return 0 }
        return ORP.orpIndex(for: anchor.text)
    }

    /// `Character` offset of the ORP letter within `text` (the space-joined
    /// chunk string), so a renderer can split the frame at the focal point.
    public var orpIndexInChunkText: Int {
        var offset = 0
        for index in 0..<anchorTokenIndex {
            offset += tokens[index].text.count + 1 // token + separating space
        }
        return offset + orpIndexInAnchorWord
    }
}

public enum Chunker {
    public static let minChunkSize = 1
    public static let maxChunkSize = 3

    /// Chunk sizes from settings/UI are clamped into 1...3.
    public static func normalizedChunkSize(_ chunkSize: Int) -> Int {
        min(max(chunkSize, minChunkSize), maxChunkSize)
    }

    /// Groups tokens sequentially into chunks of `chunkSize` (clamped to
    /// 1...3). The final chunk may be short. Empty input ⇒ empty output.
    public static func chunks(of tokens: [Token], chunkSize: Int) -> [Chunk] {
        let size = normalizedChunkSize(chunkSize)
        guard !tokens.isEmpty else { return [] }
        var result: [Chunk] = []
        var start = 0
        while start < tokens.count {
            let end = min(start + size, tokens.count)
            result.append(Chunk(tokens: Array(tokens[start..<end])))
            start = end
        }
        return result
    }
}

extension Array where Element == Token {
    public func rsvpChunks(chunkSize: Int) -> [Chunk] {
        Chunker.chunks(of: self, chunkSize: chunkSize)
    }
}
