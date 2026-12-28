import Foundation

struct RawTocEntry: Sendable {
    var title: String
    var resolvedHref: String
    var fragment: String?
    var depth: Int
}

/// Chapter-title sources in precedence order (SPEC §7.1 step 2):
/// EPUB 3 nav document → EPUB 2 NCX → (spine boundaries provide the
/// chapters themselves) → first heading in the document.
///
/// Both parsers return flattened entries in document order with a
/// nesting `depth`; titles map onto chapters by resolved file path.
enum TocParser {
    // MARK: - EPUB 3 nav

    static func navItem(in opf: OPFDocument) -> ManifestItemParsed? {
        if let item = opf.manifest.first(where: { $0.properties.contains("nav") }) {
            return item
        }
        if let item = opf.manifestById["nav"] ?? opf.manifestById["toc"] {
            return item
        }
        return opf.manifest.first(where: { item in
            item.mediaType == "application/xhtml+xml"
                && (item.href.lowercased().contains("nav") || item.href.lowercased().contains("toc"))
        })
    }

    static func parseNav(data: Data, navPath: String) throws -> [RawTocEntry] {
        let root = try XMLDOMParser.parse(data)

        // Prefer nav[epub:type="toc"], fall back to the first <nav>
        let navElements = root.descendants(where: { $0.name == "nav" })
        let tocNav = navElements.first(where: { element in
            let typeValues = element.tokens(attribute: "type", localName: true)
            return typeValues.contains("toc")
        })
        let navElement = tocNav ?? (navElements.first ?? root)

        let baseDir = EpubBookPath.directory(of: navPath)
        var entries: [RawTocEntry] = []
        collectNavLinks(in: navElement, listDepth: 0, baseDir: baseDir, into: &entries)
        return entries
    }

    /// Iterative document-order walk (issue #86): an explicit stack
    /// carrying each element's list depth replaces recursion, so deeply
    /// nested nav markup cannot overflow the call stack. Entries are
    /// appended in the same order the recursive walk produced them.
    private static func collectNavLinks(in element: XMLElement, listDepth: Int, baseDir: String, into entries: inout [RawTocEntry]) {
        var stack: [(element: XMLElement, listDepth: Int)] = []
        for child in element.children.reversed() {
            if case .element(let childElement) = child {
                stack.append((element: childElement, listDepth: listDepth))
            }
        }
        while let task = stack.popLast() {
            let childElement = task.element
            if childElement.name == "ol" || childElement.name == "ul" {
                for child in childElement.children.reversed() {
                    if case .element(let nested) = child {
                        stack.append((element: nested, listDepth: task.listDepth + 1))
                    }
                }
            } else if childElement.name == "a", let href = childElement.attribute("href") {
                let title = childElement.textContent
                let (file, fragment) = EpubBookPath.splitFragment(href)
                if !title.isEmpty {
                    entries.append(RawTocEntry(
                        title: title,
                        resolvedHref: EpubBookPath.resolve(baseDir: baseDir, href: file),
                        fragment: fragment,
                        depth: max(0, task.listDepth - 1)))
                }
                for child in childElement.children.reversed() {
                    if case .element(let nested) = child {
                        stack.append((element: nested, listDepth: task.listDepth))
                    }
                }
            } else {
                for child in childElement.children.reversed() {
                    if case .element(let nested) = child {
                        stack.append((element: nested, listDepth: task.listDepth))
                    }
                }
            }
        }
    }

    // MARK: - EPUB 2 NCX

    static func ncxItem(in opf: OPFDocument) -> ManifestItemParsed? {
        if let ncxId = opf.ncxId, let item = opf.manifestById[ncxId] {
            return item
        }
        if let item = opf.manifest.first(where: { $0.mediaType == "application/x-dtbncx+xml" }) {
            return item
        }
        return opf.manifest.first(where: { $0.href.lowercased().hasSuffix(".ncx") })
    }

    static func parseNCX(data: Data, ncxPath: String) throws -> [RawTocEntry] {
        let root = try XMLDOMParser.parse(data)
        guard let navMap = root.firstDescendant(where: { $0.name == "navmap" }) else {
            return []
        }
        let baseDir = EpubBookPath.directory(of: ncxPath)
        var collected: [(order: Int, playOrder: Int?, entry: RawTocEntry)] = []
        collectNavPoints(in: navMap, depth: 0, baseDir: baseDir, into: &collected)

        // Honour playOrder only when every point declares one; otherwise
        // document order (which is already reading order in sane NCXs).
        if !collected.isEmpty, collected.allSatisfy({ $0.playOrder != nil }) {
            collected.sort {
                let lhs = $0.playOrder ?? Int.max
                let rhs = $1.playOrder ?? Int.max
                return lhs == rhs ? $0.order < $1.order : lhs < rhs
            }
        }
        return collected.map(\.entry)
    }

    /// Iterative document-order walk (issue #86), mirroring
    /// `collectNavLinks`: `depth` increments only for a navpoint's
    /// children, exactly as the recursive version did.
    private static func collectNavPoints(
        in element: XMLElement,
        depth: Int,
        baseDir: String,
        into collected: inout [(order: Int, playOrder: Int?, entry: RawTocEntry)]
    ) {
        var stack: [(element: XMLElement, depth: Int)] = []
        for child in element.children.reversed() {
            if case .element(let childElement) = child {
                stack.append((element: childElement, depth: depth))
            }
        }
        while let task = stack.popLast() {
            let childElement = task.element
            if childElement.name == "navpoint" {
                let label = childElement.firstDescendant(where: { $0.name == "text" })?.textContent ?? ""
                let src = childElement.elementChildren.first(where: { $0.name == "content" })?.attribute("src")
                if let src, !label.isEmpty {
                    let (file, fragment) = EpubBookPath.splitFragment(src)
                    collected.append((
                        order: collected.count,
                        playOrder: childElement.attribute("playOrder").flatMap(Int.init),
                        entry: RawTocEntry(
                            title: label,
                            resolvedHref: EpubBookPath.resolve(baseDir: baseDir, href: file),
                            fragment: fragment,
                            depth: task.depth)))
                }
                for child in childElement.children.reversed() {
                    if case .element(let nested) = child {
                        stack.append((element: nested, depth: task.depth + 1))
                    }
                }
            } else {
                for child in childElement.children.reversed() {
                    if case .element(let nested) = child {
                        stack.append((element: nested, depth: task.depth))
                    }
                }
            }
        }
    }
}
