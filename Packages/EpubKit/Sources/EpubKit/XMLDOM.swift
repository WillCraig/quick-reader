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

    /// All descendant text in document order, whitespace-collapsed.
    /// Iterative (explicit stack, issue #86) so a deeply nested tree
    /// cannot overflow the call stack however it was constructed.
    var textContent: String {
        var pieces: [String] = []
        var stack: [XMLNode] = []
        for child in children.reversed() { stack.append(child) }
        while let node = stack.popLast() {
            switch node {
            case .text(let string):
                pieces.append(string)
            case .element(let el):
                for child in el.children.reversed() { stack.append(child) }
            }
        }
        return pieces.joined(separator: " ").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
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
    /// unknown entity aborts the whole document. Rewrite the common HTML
    /// named entities to their numeric equivalents before parsing; the five
    /// XML-predefined entities are left alone. Unknown names are left as-is
    /// (the parser will report them, and the caller falls back gracefully).
    static func preprocessNamedEntities(_ data: Data) -> Data {
        guard let text = String(data: data, encoding: .utf8) else { return data }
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
               let scalar = namedEntities[name] {
                result.append("&#\(scalar);")
                index = text.index(after: cursor)
            } else {
                result.append(character)
                index = text.index(after: index)
            }
        }
        return Data(result.utf8)
    }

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
