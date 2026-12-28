import Foundation

/// A tiny read-only DOM over one XML document, built with Foundation's
/// `XMLParser`. EPUB container/OPF/nav/NCX/XHTML are all XML, so one
/// builder serves every stage of ingestion; downstream walks never touch
/// parser callbacks again.
///
/// Element names are stored both raw (`dc:title`) and as a normalised local
/// name (`title`, lower-cased) because EPUB producers vary in prefixing and
/// XHTML is case-normalised in practice. Attribute keys keep their raw
/// spelling (`epub:type`, `opf:role`) so namespace-qualified attributes can
/// be told apart from plain ones.
final class XMLElement {
    let rawName: String
    /// Lower-cased local name with any prefix stripped (`h1`, `title`, `p`).
    let name: String
    let attributes: [String: String]
    var children: [XMLNode] = []

    init(rawName: String, attributes: [String: String]) {
        self.rawName = rawName
        self.name = Self.localName(rawName)
        self.attributes = attributes
    }

    static func localName(_ raw: String) -> String {
        let local = raw.split(separator: ":").last.map(String.init) ?? raw
        return local.lowercased()
    }

    func attribute(_ key: String) -> String? {
        attributes[key]
    }

    /// Value of a namespace-qualified attribute by local name, e.g.
    /// `attribute(localName: "type")` finds `epub:type`.
    func attribute(localName: String) -> String? {
        if let exact = attributes[localName] { return exact }
        for (key, value) in attributes where XMLElement.localName(key) == localName.lowercased() {
            return value
        }
        return nil
    }

    /// Whitespace-separated attribute tokens (`class`, `properties`, …).
    func tokens(attribute key: String, localName: Bool = false) -> [String] {
        let raw: String?
        if localName { raw = attribute(localName: key) } else { raw = attributes[key] }
        guard let raw else { return [] }
        return raw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    var elementChildren: [XMLElement] {
        children.compactMap { if case .element(let el) = $0 { return el }; return nil }
    }

    /// Elements whose boundaries separate words in ``textContent``:
    /// block layout boxes, table structure, and line/row breaks.
    /// Inline elements (`em`, `strong`, `a`, `span`, …) are absent on
    /// purpose — they never split a word (issue #127).
    static let blockElementNames: Set<String> = [
        "address", "article", "aside", "blockquote", "caption", "dd", "div", "dl", "dt",
        "figure", "figcaption", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6",
        "header", "li", "main", "nav", "ol", "p", "pre", "section", "table", "tbody",
        "td", "tfoot", "th", "thead", "tr", "ul",
    ]

    /// All descendant text in document order, whitespace-collapsed.
    /// Adjacent text pieces are concatenated directly so a word split
    /// across inline markup (`Hel<em>lo</em>`) stays joined; a space is
    /// inserted only at block-element boundaries (issue #127), and the
    /// surrounding whitespace collapse then normalises runs (including
    /// source whitespace inside text nodes) to single spaces.
    /// Iterative (explicit stack, issue #86) so a deeply nested tree
    /// cannot overflow the call stack however it was constructed.
    var textContent: String {
        enum Task {
            case node(XMLNode)
            case blockEnd
        }
        var pieces: [String] = []
        var stack: [Task] = []
        for child in children.reversed() { stack.append(.node(child)) }
        while let task = stack.popLast() {
            switch task {
            case .blockEnd:
                pieces.append(" ")
            case .node(let node):
                switch node {
                case .text(let string):
                    pieces.append(string)
                case .element(let el):
                    if el.name == "br" || el.name == "hr" {
                        pieces.append(" ")
                    } else if Self.blockElementNames.contains(el.name) {
                        pieces.append(" ")
                        stack.append(.blockEnd)
                    }
                    for child in el.children.reversed() { stack.append(.node(child)) }
                }
            }
        }
        return pieces.joined().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Depth-first descendants (excluding self) matching `predicate`,
    /// in document (pre-order) order. Iterative (issue #86).
    func descendants(where predicate: (XMLElement) -> Bool) -> [XMLElement] {
        var result: [XMLElement] = []
        var stack: [XMLElement] = []
        for child in children.reversed() {
            if case .element(let el) = child { stack.append(el) }
        }
        while let el = stack.popLast() {
            if predicate(el) { result.append(el) }
            for child in el.children.reversed() {
                if case .element(let childElement) = child { stack.append(childElement) }
            }
        }
        return result
    }

    /// First descendant (document order, excluding self) matching
    /// `predicate`. Iterative (issue #86).
    func firstDescendant(where predicate: (XMLElement) -> Bool) -> XMLElement? {
        var stack: [XMLElement] = []
        for child in children.reversed() {
            if case .element(let el) = child { stack.append(el) }
        }
        while let el = stack.popLast() {
            if predicate(el) { return el }
            for child in el.children.reversed() {
                if case .element(let childElement) = child { stack.append(childElement) }
            }
        }
        return nil
    }
}

indirect enum XMLNode {
    case element(XMLElement)
    case text(String)
}

/// Builds an ``XMLElement`` tree (or a synthetic `#document` root) from XML
/// data. The parser class itself is never shared across concurrency
/// boundaries: it lives only inside the synchronous `parse` call.
enum XMLDOMParser {
    /// Maximum element nesting accepted while building a DOM (issue
    /// #86). Real EPUB/XHTML nesting is tens of levels; 512 is generous
    /// headroom while keeping every downstream walk — and DOM teardown
    /// — far from stack overflow. Deeper documents are rejected with
    /// ``XMLParseFailure`` rather than crashing the process.
    static let maxElementDepth = 512

    static func parse(_ data: Data) throws -> XMLElement {
        let prepared = preprocessNamedEntities(data)
        let builder = DOMBuilder()
        let parser = XMLParser(data: prepared)
        parser.delegate = builder
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        let parsed = parser.parse()
        // Checked first: aborting on excess depth makes `parse()` fail
        // (possibly with a generic abort error), but the real reason is
        // the depth limit.
        if builder.exceededDepth {
            throw XMLParseFailure(detail: "the document is nested too deeply (over \(maxElementDepth) levels)")
        }
        guard parsed, parser.parserError == nil else {
            let detail = parser.parserError.map { describe($0) } ?? "malformed XML"
            throw XMLParseFailure(detail: detail)
        }
        return builder.root
    }

    private static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        if let underlying = nsError.userInfo[XMLParser.errorDomain] as? Error {
            return (underlying as NSError).localizedDescription
        }
        return nsError.localizedDescription
    }

    /// XHTML in the wild uses named entities (`&mdash;`, `&nbsp;`, …) that a
    /// non-validating parser without the XHTML DTD cannot resolve, and one
    /// unknown entity aborts the whole document (issue #92). So: decode
    /// the data to text with BOM/declaration-aware encoding detection
    /// (UTF-16 XHTML included), rewrite named entities to numeric
    /// character references — known names via ``namedEntities``, any
    /// remaining `&name;` as U+FFFD — and re-encode as UTF-8 with the
    /// XML declaration's encoding rewritten to match. The five
    /// XML-predefined entities and numeric references are left alone.
    static func preprocessNamedEntities(_ data: Data) -> Data {
        var text = decodeXMLText(data)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let sanitized = sanitizeNamedEntities(text)
        return Data(rewritingEncodingDeclaration(sanitized).utf8)
    }

    /// Rewrites every `&name;` (except the XML-predefined five) to a
    /// numeric character reference: the table value when known, U+FFFD
    /// otherwise, so no single unknown entity can fail the document.
    /// Numeric references (`&#123;`, `&#x1F;`) and a bare `&` that does
    /// not form a `&name;` pass through untouched.
    private static func sanitizeNamedEntities(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            guard character == "&" else {
                result.append(character)
                index = text.index(after: index)
                continue
            }
            // Scan for `&name;` with a short alphanumeric name.
            var cursor = text.index(after: index)
            var name = ""
            while cursor < text.endIndex, text[cursor].isLetter || text[cursor].isNumber {
                name.append(text[cursor])
                cursor = text.index(after: cursor)
                if name.count > 32 { break }
            }
            if cursor < text.endIndex, text[cursor] == ";", !name.isEmpty,
               !xmlPredefinedEntities.contains(name) {
                result.append("&#\(namedEntities[name] ?? 0xFFFD);")
                index = text.index(after: cursor)
            } else {
                result.append(character)
                index = text.index(after: index)
            }
        }
        return result
    }

    /// Decodes XML data using, in order: a byte-order mark, the
    /// leading-byte patterns of XML 1.0 Appendix F (BOM-less UTF-16/32
    /// sniffed from the `<` of `<?xml`), the `encoding` pseudo-attribute
    /// of the XML declaration read from an ASCII-compatible prefix, and
    /// finally UTF-8 with a Latin-1 fallback (which maps every byte, so
    /// decoding never loses data).
    private static func decodeXMLText(_ data: Data) -> String {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return "" }
        // BOMs. UTF-32 LE (FF FE 00 00) must be checked before UTF-16 LE.
        if bytes.starts(with: [0xFF, 0xFE, 0x00, 0x00]) {
            if let text = String(data: Data(bytes.dropFirst(4)), encoding: .utf32LittleEndian) { return text }
        } else if bytes.starts(with: [0x00, 0x00, 0xFE, 0xFF]) {
            if let text = String(data: Data(bytes.dropFirst(4)), encoding: .utf32BigEndian) { return text }
        } else if bytes.starts(with: [0xFF, 0xFE]) {
            if let text = String(data: Data(bytes.dropFirst(2)), encoding: .utf16LittleEndian) { return text }
        } else if bytes.starts(with: [0xFE, 0xFF]) {
            if let text = String(data: Data(bytes.dropFirst(2)), encoding: .utf16BigEndian) { return text }
        } else if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            if let text = String(data: Data(bytes.dropFirst(3)), encoding: .utf8) { return text }
        }
        // No (usable) BOM: sniff UTF-32/16 from the leading `<`.
        if bytes.count >= 4, bytes[0] == 0x3C, bytes[1] == 0x00, bytes[2] == 0x00, bytes[3] == 0x00 {
            if let text = String(data: data, encoding: .utf32LittleEndian) { return text }
        } else if bytes.count >= 4, bytes[0] == 0x00, bytes[1] == 0x00, bytes[2] == 0x00, bytes[3] == 0x3C {
            if let text = String(data: data, encoding: .utf32BigEndian) { return text }
        } else if bytes.count >= 2, bytes[0] == 0x3C, bytes[1] == 0x00 {
            if let text = String(data: data, encoding: .utf16LittleEndian) { return text }
        } else if bytes.count >= 2, bytes[0] == 0x00, bytes[1] == 0x3C {
            if let text = String(data: data, encoding: .utf16BigEndian) { return text }
        }
        // ASCII-compatible encodings: the declaration itself is ASCII,
        // so read the declared encoding from a prefix and honour it.
        let prefix = String(decoding: bytes[..<min(bytes.count, 1024)], as: UTF8.self)
        if let name = declaredEncodingName(in: prefix),
           let encoding = xmlEncoding(named: name),
           let text = String(data: data, encoding: encoding) {
            return text
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        return String(bytes.map { Character(UnicodeScalar($0)) })
    }

    /// The `encoding` name declared in an ASCII-compatible prefix, if
    /// the prefix holds a complete `<?xml ...?>` declaration.
    private static func declaredEncodingName(in prefix: String) -> String? {
        guard let start = index(of: "<?xml", in: prefix, from: prefix.startIndex),
              let closeStart = index(of: "?>", in: prefix, from: start)
        else { return nil }
        return declaredEncoding(in: String(prefix[start..<closeStart]))?.name
    }

    /// Rewrites the XML declaration's encoding to UTF-8: the data is
    /// re-encoded as UTF-8 after decoding, so a declaration naming the
    /// original encoding would make the parser misread it. Documents
    /// without a declaration are left alone (UTF-8 is the XML default).
    private static func rewritingEncodingDeclaration(_ text: String) -> String {
        guard text.hasPrefix("<?xml"),
              let closeStart = index(of: "?>", in: text, from: text.startIndex),
              let declared = declaredEncoding(in: String(text[..<closeStart]))
        else { return text }
        // The declared value range indexes the head copy, which is a
        // prefix of `text`, so the same offsets locate it in `text`.
        var result = text
        result.replaceSubrange(declared.valueRange, with: "UTF-8")
        return result
    }

    /// The value range and name of the `encoding` pseudo-attribute in
    /// an XML declaration head (the text before the closing `?>`).
    private static func declaredEncoding(in head: String) -> (valueRange: Range<String.Index>, name: String)? {
        guard let encStart = index(of: "encoding", in: head, from: head.startIndex) else { return nil }
        let after = head[head.index(encStart, offsetBy: "encoding".count)...]
        guard let openQuote = after.firstIndex(where: { $0 == "\"" || $0 == "'" }) else { return nil }
        let valueStart = after.index(after: openQuote)
        guard let closeQuote = after[valueStart...].firstIndex(of: after[openQuote]) else { return nil }
        return (valueStart..<closeQuote, String(after[valueStart..<closeQuote]))
    }

    /// First index at or after `start` where `needle` occurs, if any.
    /// (Hand-rolled over `firstIndex`/`hasPrefix` so the result is
    /// always a `String.Index` into `text` itself.)
    private static func index(of needle: String, in text: String, from start: String.Index) -> String.Index? {
        guard !needle.isEmpty else { return start }
        var cursor = start
        while cursor < text.endIndex {
            if text[cursor...].hasPrefix(needle) { return cursor }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    /// Maps an XML `encoding` name to a Foundation encoding. Unlisted
    /// names return nil and the caller falls back (UTF-8, then Latin-1).
    private static func xmlEncoding(named name: String) -> String.Encoding? {
        switch name.trimmingCharacters(in: .whitespaces).lowercased() {
        case "utf-8", "utf8": return .utf8
        case "utf-16": return .utf16
        case "utf-16le": return .utf16LittleEndian
        case "utf-16be": return .utf16BigEndian
        case "utf-32": return .utf32
        case "utf-32le": return .utf32LittleEndian
        case "utf-32be": return .utf32BigEndian
        case "us-ascii", "ascii": return .ascii
        case "iso-8859-1", "iso8859-1", "iso8859", "latin1", "l1": return .isoLatin1
        case "iso-8859-2", "iso8859-2", "latin2", "l2": return .isoLatin2
        case "windows-1250", "cp1250": return .windowsCP1250
        case "windows-1251", "cp1251": return .windowsCP1251
        case "windows-1252", "cp1252": return .windowsCP1252
        case "shift_jis", "shift-jis", "sjis": return .shiftJIS
        case "euc-jp": return .japaneseEUC
        case "iso-2022-jp": return .iso2022JP
        case "macintosh", "macroman": return .macOSRoman
        default: return nil
        }
    }

    /// The five XML-predefined entities: the parser resolves these
    /// itself, so preprocessing must never rewrite them.
    private static let xmlPredefinedEntities: Set<String> = ["amp", "lt", "gt", "quot", "apos"]

    /// Shared with the HTML text parser (`TextBookParser`); internal
    /// rather than private so the two entity tables cannot drift.
    static let namedEntities: [String: UInt32] = [
        "nbsp": 0xA0, "iexcl": 0xA1, "cent": 0xA2, "pound": 0xA3, "yen": 0xA5,
        "sect": 0xA7, "copy": 0xA9, "laquo": 0xAB, "reg": 0xAE, "deg": 0xB0,
        "plusmn": 0xB1, "middot": 0xB7, "raquo": 0xBB, "frac12": 0xBD,
        "iquest": 0xBF, "times": 0xD7, "divide": 0xF7,
        "ndash": 0x2013, "mdash": 0x2014, "lsquo": 0x2018, "rsquo": 0x2019,
        "sbquo": 0x201A, "ldquo": 0x201C, "rdquo": 0x201D, "bdquo": 0x201E,
        "dagger": 0x2020, "Dagger": 0x2021, "bull": 0x2022, "hellip": 0x2026,
        "permil": 0x2030, "prime": 0x2032, "Prime": 0x2033,
        "euro": 0x20AC, "trade": 0x2122, "larr": 0x2190, "uarr": 0x2191,
        "rarr": 0x2192, "darr": 0x2193, "harr": 0x2194,
        "minus": 0x2212, "infin": 0x221E, "ne": 0x2260, "le": 0x2264, "ge": 0x2265,
        "alpha": 0x3B1, "beta": 0x3B2, "gamma": 0x3B3, "delta": 0x3B4,
        "epsilon": 0x3B5, "lambda": 0x3BB, "mu": 0x3BC, "pi": 0x3C0,
        "sigma": 0x3C3, "tau": 0x3C4, "phi": 0x3C6, "omega": 0x3C9,
        "eacute": 0xE9, "Eacute": 0xC9, "egrave": 0xE8, "agrave": 0xE0,
        "ccedil": 0xE7, "ntilde": 0xF1, "ouml": 0xF6, "Ouml": 0xD6,
        "uuml": 0xFC, "Uuml": 0xDC, "auml": 0xE4, "Auml": 0xC4,
        "szlig": 0xDF, "aring": 0xE5, "oslash": 0xF8, "ae": 0xE6, "oe": 0x153,
        "lsquor": 0x201A,
        "shy": 0xAD, "ensp": 0x2002, "emsp": 0x2003, "thinsp": 0x2009,
        "zwsp": 0x200B, "zwnj": 0x200C, "zwj": 0x200D, "lrm": 0x200E, "rlm": 0x200F,
        "spades": 0x2660, "clubs": 0x2663, "hearts": 0x2665, "diams": 0x2666,
    ]
}

private final class DOMBuilder: NSObject, XMLParserDelegate {
    let root = XMLElement(rawName: "#document", attributes: [:])
    private(set) var exceededDepth = false
    private var stack: [XMLElement] = []

    override init() {
        stack = [root]
        super.init()
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard !exceededDepth else { return }
        // `stack` holds `[#document, ...open elements]`, so the new
        // element's depth is `stack.count` (first element: 1). Reject
        // (and stop the parser) as soon as nesting passes the limit —
        // XMLParser stops here instead of building the unbounded stack
        // a crafted ~1 MB document would otherwise produce (issue #86).
        guard stack.count <= XMLDOMParser.maxElementDepth else {
            exceededDepth = true
            parser.abortParsing()
            return
        }
        let element = XMLElement(rawName: elementName, attributes: attributeDict)
        stack[stack.count - 1].children.append(.element(element))
        stack.append(element)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard !exceededDepth else { return }
        if stack.count > 1 { stack.removeLast() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !exceededDepth, !string.isEmpty else { return }
        stack[stack.count - 1].children.append(.text(string))
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard !exceededDepth else { return }
        if let string = String(data: CDATABlock, encoding: .utf8), !string.isEmpty {
            stack[stack.count - 1].children.append(.text(string))
        }
    }
}
