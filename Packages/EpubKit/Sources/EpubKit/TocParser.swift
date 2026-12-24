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

    private static func collectNavLinks(in element: XMLElement, listDepth: Int, baseDir: String, into entries: inout [RawTocEntry]) {
        for child in element.children {
            guard case .element(let childElement) = child else { continue }
            if childElement.name == "ol" || childElement.name == "ul" {
                collectNavLinks(in: childElement, listDepth: listDepth + 1, baseDir: baseDir, into: &entries)
            } else if childElement.name == "a", let href = childElement.attribute("href") {
                let title = childElement.textContent
                let (file, fragment) = EpubBookPath.splitFragment(href)
                if !title.isEmpty {
                    entries.append(RawTocEntry(
                        title: title,
                        resolvedHref: EpubBookPath.resolve(baseDir: baseDir, href: file),
                        fragment: fragment,
                        depth: max(0, listDepth - 1)))
                }
                collectNavLinks(in: childElement, listDepth: listDepth, baseDir: baseDir, into: &entries)
            } else {
                collectNavLinks(in: childElement, listDepth: listDepth, baseDir: baseDir, into: &entries)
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

    private static func collectNavPoints(
        in element: XMLElement,
        depth: Int,
        baseDir: String,
        into collected: inout [(order: Int, playOrder: Int?, entry: RawTocEntry)]
    ) {
        for child in element.children {
            guard case .element(let childElement) = child else { continue }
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
                            depth: depth)))
                }
                collectNavPoints(in: childElement, depth: depth + 1, baseDir: baseDir, into: &collected)
            } else {
                collectNavPoints(in: childElement, depth: depth, baseDir: baseDir, into: &collected)
            }
        }
    }
}
