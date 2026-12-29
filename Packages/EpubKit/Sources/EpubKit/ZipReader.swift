import Compression
import Foundation

/// Minimal read-only ZIP reader built on the central directory (SPEC §7.1
/// step 1, §15 "purpose-built EPUB parser — it's zip + XML + XHTML").
///
/// Supports STORE (method 0) and DEFLATE (method 8). DEFLATE is decoded with
/// the Compression framework's `COMPRESSION_ZLIB` algorithm, which Apple's
/// headers define as the raw DEFLATE stream of RFC 1951 — exactly what ZIP
/// method 8 stores (no zlib wrapper, windowBits −15).
///
/// Deliberate limitations (a clear ``EpubError`` is thrown, never a crash):
/// ZIP64 sizes/offsets and multi-disk archives are rejected; bzip2/LZMA and
/// other methods are rejected per entry. A normal novel EPUB needs none of
/// these, and the 4 GiB ZIP64 envelope is far beyond a book file.
struct ZipArchive: Sendable {
    struct Entry: Sendable, Equatable {
        var name: String
        var method: UInt16
        var compressedSize: Int
        var uncompressedSize: Int
        var crc32: UInt32
        var localHeaderOffset: Int
    }

    /// Absolute cap on one entry's inflated size (issue #85). A normal
    /// novel EPUB entry is a few MiB at most; 128 MiB leaves generous
    /// headroom for image-heavy books while bounding a hostile entry's
    /// expansion regardless of its compressed size. Entries claiming
    /// more are rejected with an ``EpubError`` before any inflation
    /// allocation, never by trapping on a failed huge allocation.
    static let maxUncompressedEntrySize = 128 * 1024 * 1024

    /// Bounded scratch chunk used by the streaming inflate (issue #85):
    /// output grows only as bytes are actually produced, in chunks of
    /// this size, instead of preallocating the header-claimed size.
    static let inflateChunkSize = 64 * 1024

    let fileName: String
    let entries: [Entry]
    /// Archive bytes kept as `Data` (issue #125). Parsing and entry
    /// reads go through `withUnsafeBytes` so a `Data` slice with a
    /// non-zero `startIndex` still indexes from 0 inside the buffer.
    private let archive: Data
    private let byName: [String: Entry]

    /// Parses only the central directory. Entry payloads are inflated
    /// lazily by ``data(forEntryNamed:)`` so a book with a damaged late
    /// chapter still yields its earlier chapters (partial import, §12).
    init(data: Data, fileName: String) throws {
        guard !data.isEmpty else { throw EpubError.emptyFile(file: fileName) }
        guard data.count >= 22 else {
            throw EpubError.corruptZip(file: fileName, detail: "the file is too small to be a ZIP archive")
        }

        let parsed: [Entry] = try data.withUnsafeBytes { bytes in
            func u16(_ offset: Int) throws -> Int {
                guard offset >= 0, offset + 2 <= bytes.count else {
                    throw EpubError.corruptZip(file: fileName, detail: "unexpected end of file at byte \(offset)")
                }
                return Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            }
            func u32(_ offset: Int) throws -> UInt32 {
                guard offset >= 0, offset + 4 <= bytes.count else {
                    throw EpubError.corruptZip(file: fileName, detail: "unexpected end of file at byte \(offset)")
                }
                return UInt32(bytes[offset])
                    | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16)
                    | (UInt32(bytes[offset + 3]) << 24)
            }

            // Locate End Of Central Directory (signature 0x06054b50), scanning
            // back over a possible trailing comment (max 64 KiB + 22 bytes).
            let eocdSignature: UInt32 = 0x0605_4b50
            let searchFloor = max(0, bytes.count - (65_557))
            var eocdOffset: Int?
            var probe = bytes.count - 22
            while probe >= searchFloor {
                if try u32(probe) == eocdSignature {
                    let commentLength = try u16(probe + 20)
                    if probe + 22 + commentLength == bytes.count {
                        eocdOffset = probe
                        break
                    }
                }
                probe -= 1
            }
            guard let eocd = eocdOffset else {
                throw EpubError.corruptZip(file: fileName, detail: "no ZIP end-of-directory record was found")
            }

            let diskNumber = try u16(eocd + 4)
            let centralDisk = try u16(eocd + 6)
            let entriesOnDisk = try u16(eocd + 8)
            let totalEntries = try u16(eocd + 10)
            let centralSize = Int(try u32(eocd + 12))
            let centralOffset = Int(try u32(eocd + 16))
            if diskNumber != 0 || centralDisk != 0 || entriesOnDisk != totalEntries {
                throw EpubError.unsupportedZipFeature(file: fileName, feature: "multi-disk archives")
            }
            if totalEntries == 0xFFFF || centralSize == 0xFFFF_FFFF || centralOffset == 0xFFFF_FFFF {
                throw EpubError.unsupportedZipFeature(file: fileName, feature: "ZIP64 archives over 4 GiB")
            }
            guard centralOffset >= 0, centralOffset + centralSize <= bytes.count else {
                throw EpubError.corruptZip(file: fileName, detail: "the ZIP directory lies outside the file")
            }

            var parsed: [Entry] = []
            var cursor = centralOffset
            for _ in 0..<totalEntries {
                guard try u32(cursor) == 0x0201_4b50 else {
                    throw EpubError.corruptZip(file: fileName, detail: "damaged ZIP directory entry at byte \(cursor)")
                }
                let method = try u16(cursor + 10)
                let crc = try u32(cursor + 16)
                let compressedSize = try u32(cursor + 20)
                let uncompressedSize = try u32(cursor + 24)
                let nameLength = try u16(cursor + 28)
                let extraLength = try u16(cursor + 30)
                let commentLength = try u16(cursor + 32)
                let localOffset = try u32(cursor + 42)
                if compressedSize == 0xFFFF_FFFF || uncompressedSize == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                    throw EpubError.unsupportedZipFeature(file: fileName, feature: "ZIP64 archives over 4 GiB")
                }
                let nameStart = cursor + 46
                let nameEnd = nameStart + nameLength
                guard nameEnd + extraLength + commentLength <= bytes.count else {
                    throw EpubError.corruptZip(file: fileName, detail: "truncated ZIP directory entry")
                }
                let rawName = Array(bytes[nameStart..<nameEnd])
                var name = String(bytes: rawName, encoding: .utf8)
                    ?? String(bytes: rawName, encoding: .isoLatin1)
                    ?? ""
                // Some Windows-created archives use backslashes.
                name = name.replacingOccurrences(of: "\\", with: "/")
                parsed.append(Entry(
                    name: name,
                    method: UInt16(method),
                    compressedSize: Int(compressedSize),
                    uncompressedSize: Int(uncompressedSize),
                    crc32: crc,
                    localHeaderOffset: Int(localOffset)
                ))
                cursor = nameEnd + extraLength + commentLength
            }
            return parsed
        }

        self.fileName = fileName
        self.archive = data
        self.entries = parsed
        var map: [String: Entry] = [:]
        for entry in parsed where !entry.name.hasSuffix("/") {
            if map[entry.name] == nil { map[entry.name] = entry }
        }
        self.byName = map
    }

    var entryNames: [String] { entries.map(\.name) }

    func containsEntry(named name: String) -> Bool {
        byName[name] != nil
    }

    /// Inflates one entry. Sizes and offsets come from the central
    /// directory (immune to per-entry data descriptors), the local header
    /// only locates the payload, and the CRC-32 is verified afterwards.
    func data(forEntryNamed name: String) throws -> Data {
        guard let entry = byName[name] else {
            throw EpubError.missingFile(file: fileName, path: name)
        }
        // Absolute per-entry cap (issue #85), checked before copying or
        // inflating anything: a header claiming more is rejected outright
        // instead of driving a huge allocation. Thrown per entry, so the
        // caller's partial-import handling can skip just this entry.
        guard entry.uncompressedSize >= 0, entry.uncompressedSize <= Self.maxUncompressedEntrySize else {
            throw EpubError.corruptZip(
                file: fileName,
                detail: "entry \(name) expands to \(entry.uncompressedSize) bytes, over the \(Self.maxUncompressedEntrySize)-byte limit for a single EPUB entry")
        }
        let inflated: Data = try archive.withUnsafeBytes { bytes in
            func u16(_ offset: Int) throws -> Int {
                guard offset >= 0, offset + 2 <= bytes.count else {
                    throw EpubError.corruptZip(file: fileName, detail: "entry \(name) has a damaged local header")
                }
                return Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            }
            func u32(_ offset: Int) throws -> UInt32 {
                guard offset >= 0, offset + 4 <= bytes.count else {
                    throw EpubError.corruptZip(file: fileName, detail: "entry \(name) has a damaged local header")
                }
                return UInt32(bytes[offset])
                    | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16)
                    | (UInt32(bytes[offset + 3]) << 24)
            }

            let local = entry.localHeaderOffset
            guard try u32(local) == 0x0403_4b50 else {
                throw EpubError.corruptZip(file: fileName, detail: "entry \(name) has a damaged local header")
            }
            let localNameLength = try u16(local + 26)
            let localExtraLength = try u16(local + 28)
            let dataStart = local + 30 + localNameLength + localExtraLength
            let dataEnd = dataStart + entry.compressedSize
            guard dataStart >= 0, dataEnd <= bytes.count, dataStart <= dataEnd else {
                throw EpubError.corruptZip(file: fileName, detail: "entry \(name) is truncated")
            }
            let compressed = UnsafeRawBufferPointer(rebasing: bytes[dataStart..<dataEnd])

            switch entry.method {
            case 0: // STORE
                guard entry.compressedSize == entry.uncompressedSize else {
                    throw EpubError.corruptZip(file: fileName, detail: "stored entry \(name) has inconsistent sizes")
                }
                return Data(compressed)
            case 8: // DEFLATE (raw RFC 1951)
                return try Self.inflateRawDeflate(compressed, expectedSize: entry.uncompressedSize, entryName: name, fileName: fileName)
            default:
                throw EpubError.unsupportedZipFeature(
                    file: fileName,
                    feature: "compression method \(entry.method) used by \(name)")
            }
        }

        guard inflated.count == entry.uncompressedSize else {
            throw EpubError.corruptZip(
                file: fileName,
                detail: "entry \(name) expanded to \(inflated.count) bytes, expected \(entry.uncompressedSize)")
        }
        guard Self.crc32(inflated) == entry.crc32 else {
            throw EpubError.corruptZip(file: fileName, detail: "entry \(name) failed its checksum and may be damaged")
        }
        return inflated
    }

    /// Decodes ONE zip entry, trying candidate spellings of the path
    /// (exact, percent-decoded, %-encoded) since EPUB hrefs are URL-escaped
    /// while zip entry names usually are not — see `EpubBookPath`.
    func data(forBookPath path: String) throws -> Data {
        for candidate in EpubBookPath.candidateEntryNames(for: path) {
            if containsEntry(named: candidate) {
                return try data(forEntryNamed: candidate)
            }
        }
        throw EpubError.missingFile(file: fileName, path: path)
    }

    func containsBookPath(_ path: String) -> Bool {
        EpubBookPath.candidateEntryNames(for: path).contains { containsEntry(named: $0) }
    }

    /// Bounded incremental inflate (issue #85): decodes through a
    /// streaming ``compression_stream`` into a fixed-size scratch chunk,
    /// appending produced bytes to the output as they arrive. A lying
    /// header therefore never forces a `expectedSize` allocation up
    /// front — output memory grows only with bytes the stream actually
    /// produces, and decoding aborts (throws) as soon as it produces
    /// more than the declared (already capped) size.
    static func inflateRawDeflate(_ compressed: [UInt8], expectedSize: Int, entryName: String, fileName: String) throws -> Data {
        try compressed.withUnsafeBytes { raw in
            try inflateRawDeflate(raw, expectedSize: expectedSize, entryName: entryName, fileName: fileName)
        }
    }

    static func inflateRawDeflate(_ compressed: UnsafeRawBufferPointer, expectedSize: Int, entryName: String, fileName: String) throws -> Data {
        guard expectedSize >= 0 else {
            throw EpubError.corruptZip(file: fileName, detail: "entry \(entryName) claims an implausible expanded size")
        }
        // Absolute cap first: no allocation or decoding work at all for
        // an entry over the limit, whatever its compressed size claims.
        guard expectedSize <= maxUncompressedEntrySize else {
            throw EpubError.corruptZip(file: fileName, detail: "entry \(entryName) expands to \(expectedSize) bytes, over the \(maxUncompressedEntrySize)-byte limit for a single EPUB entry")
        }
        if expectedSize == 0 { return Data() }
        // DEFLATE cannot expand input by more than ~1032x; refusing absurd
        // claims up front keeps a lying header from forcing work, with the
        // multiplication checked so it cannot itself overflow/trap.
        let (ratioProduct, overflowed) = compressed.count.multipliedReportingOverflow(by: 1032)
        let (plausibleSum, sumOverflowed) = ratioProduct.addingReportingOverflow(1024 * 1024)
        let maxPlausible = (overflowed || sumOverflowed) ? Int.max : plausibleSum
        guard expectedSize <= maxPlausible else {
            throw EpubError.corruptZip(file: fileName, detail: "entry \(entryName) claims an implausible expanded size")
        }
        guard !compressed.isEmpty else {
            throw EpubError.corruptZip(file: fileName, detail: "entry \(entryName) is truncated")
        }

        var output: [UInt8] = []
        // Bounded initial reservation only; the buffer grows toward
        // `expectedSize` solely as decoding actually produces bytes.
        output.reserveCapacity(min(expectedSize, inflateChunkSize * 4))

        // `compression_stream_init` zeroes the buffer fields, so the
        // placeholder pointers here are never dereferenced; they only
        // satisfy Swift's non-null pointer import of the C struct.
        var dstPlaceholder: UInt8 = 0
        var srcPlaceholder: UInt8 = 0
        var stream = compression_stream(dst_ptr: &dstPlaceholder, dst_size: 0, src_ptr: &srcPlaceholder, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw EpubError.corruptZip(file: fileName, detail: "entry \(entryName) could not be inflated")
        }
        defer { compression_stream_destroy(&stream) }

        // COMPRESSION_ZLIB in Apple's Compression framework is the raw
        // DEFLATE format (RFC 1951, `deflateInit2(..., -15, ...)` in zlib
        // terms) — precisely ZIP method 8's payload.
        guard let srcBase = compressed.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            throw EpubError.corruptZip(file: fileName, detail: "entry \(entryName) is truncated")
        }
        var chunk = [UInt8](repeating: 0, count: inflateChunkSize)
        try chunk.withUnsafeMutableBufferPointer { dst in
            guard let dstBase = dst.baseAddress else {
                throw EpubError.corruptZip(file: fileName, detail: "entry \(entryName) could not be inflated")
            }
            stream.src_ptr = srcBase
            stream.src_size = compressed.count
            stream.dst_ptr = dstBase
            stream.dst_size = dst.count
            while true {
                let srcBefore = stream.src_size
                let dstBefore = stream.dst_size
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = dstBefore - stream.dst_size
                if produced > 0 {
                    guard output.count + produced <= expectedSize else {
                        throw EpubError.corruptZip(file: fileName, detail: "entry \(entryName) expands beyond its declared \(expectedSize) bytes")
                    }
                    output.append(contentsOf: UnsafeBufferPointer(start: dstBase, count: produced))
                }
                if status == COMPRESSION_STATUS_END { break }
                guard status == COMPRESSION_STATUS_OK else {
                    throw EpubError.corruptZip(file: fileName, detail: "entry \(entryName) could not be inflated")
                }
                // With FINALIZE set, a call that neither consumes
                // input nor produces output means the stream ended
                // early (truncated/corrupt); bail instead of looping.
                if produced == 0, stream.src_size == srcBefore {
                    throw EpubError.corruptZip(file: fileName, detail: "entry \(entryName) is truncated")
                }
                if stream.dst_size == 0 {
                    stream.dst_ptr = dstBase
                    stream.dst_size = dst.count
                }
            }
        }
        guard output.count == expectedSize else {
            throw EpubError.corruptZip(file: fileName, detail: "entry \(entryName) could not be inflated")
        }
        return Data(output)
    }

    /// IEEE CRC-32 lookup table (reflected polynomial 0xEDB88320).
    private static let crc32Table: [UInt32] = {
        (0..<256).map { index in
            var crc = UInt32(index)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
            }
            return crc
        }
    }()

    /// Standard ZIP CRC-32 (IEEE polynomial, reflected).
    static func crc32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { crc32(buffer: $0) }
    }

    static func crc32<S: Sequence>(_ data: S) -> UInt32 where S.Element == UInt8 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = crc32Table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func crc32(buffer: UnsafeRawBufferPointer) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in buffer {
            crc = crc32Table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

/// Book-internal path handling: EPUB hrefs are URL references relative to
/// the OPF (e.g. `chapter%201.xhtml`, `../text/ch1.xhtml#frag`), while zip
/// entry names are literal paths (`OEBPS/chapter 1.xhtml`). Resolution is
/// purely lexical — no filesystem is involved.
enum EpubBookPath {
    /// Directory portion of a book path (`OEBPS/content.opf` → `OEBPS`), or "".
    static func directory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    /// Resolves `href` (as written in the OPF/manifest) against `baseDir`,
    /// stripping any fragment/query and collapsing `.`/`..` segments.
    static func resolve(baseDir: String, href: String) -> String {
        var ref = href
        if let hash = ref.firstIndex(of: "#") { ref = String(ref[..<hash]) }
        if let query = ref.firstIndex(of: "?") { ref = String(ref[..<query]) }
        if let decoded = ref.removingPercentEncoding { ref = decoded }
        let combined: String
        if ref.hasPrefix("/") {
            combined = String(ref.dropFirst())
        } else if baseDir.isEmpty {
            combined = ref
        } else {
            combined = baseDir + "/" + ref
        }
        var segments: [String] = []
        for segment in combined.split(separator: "/", omittingEmptySubsequences: true) {
            switch segment {
            case ".":
                continue
            case "..":
                if !segments.isEmpty { segments.removeLast() }
            default:
                segments.append(String(segment))
            }
        }
        return segments.joined(separator: "/")
    }

    /// Entry-name spellings to try for a resolved book path, in order.
    static func candidateEntryNames(for path: String) -> [String] {
        var candidates = [path]
        if let decoded = path.removingPercentEncoding, decoded != path {
            candidates.append(decoded)
        }
        // Some producers percent-encode zip entry names themselves.
        var encoded = ""
        for scalar in path.unicodeScalars {
            if scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "._-/".contains(Character(scalar))) {
                encoded.append(Character(scalar))
            } else {
                for byte in String(Character(scalar)).utf8 {
                    encoded += String(format: "%%%02X", byte)
                }
            }
        }
        if encoded != path { candidates.append(encoded) }
        return candidates
    }

    /// Splits an href into file part and fragment (both percent-decoded).
    static func splitFragment(_ href: String) -> (file: String, fragment: String?) {
        guard let hash = href.firstIndex(of: "#") else {
            return (href.removingPercentEncoding ?? href, nil)
        }
        let file = String(href[..<hash])
        let fragment = String(href[href.index(after: hash)...])
        return (file.removingPercentEncoding ?? file, fragment.isEmpty ? nil : fragment)
    }
}
