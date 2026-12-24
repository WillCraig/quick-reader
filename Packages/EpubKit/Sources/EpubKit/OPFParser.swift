import Foundation

struct ManifestItemParsed: Equatable, Sendable {
    var id: String
    /// Href exactly as written in the manifest.
    var href: String
    /// Book-internal path resolved against the OPF directory.
    var resolvedHref: String
    var mediaType: String
    var properties: [String]
}

struct SpineItemParsed: Equatable, Sendable {
    var idref: String
    var linear: Bool
}

struct OPFDocument: Sendable {
    var metadata: EpubMetadata
    var manifestById: [String: ManifestItemParsed]
    var manifest: [ManifestItemParsed]
    var spine: [SpineItemParsed]
    /// Manifest id named by EPUB 2 `<meta name="cover">`, if any.
    var metaCoverId: String?
    /// NCX manifest id from the spine `toc` attribute (EPUB 2), if any.
    var ncxId: String?

    /// Cover manifest item: EPUB 3 `properties="cover-image"` wins,
    /// then the EPUB 2 meta-cover pointer, then an item literally
    /// id'd `cover` (a common producer habit).
    ///
    /// Only items whose mediaType starts with "image/" are accepted;
    /// non-image items (e.g. cover.xhtml) fall through to the next
    /// candidate, so that coverData never holds XHTML bytes.
    var coverItem: ManifestItemParsed? {
        if let item = manifest.first(where: { $0.properties.contains("cover-image") && $0.mediaType.lowercased().hasPrefix("image/") }) {
            return item
        }
        if let metaCoverId, let item = manifestById[metaCoverId], item.mediaType.lowercased().hasPrefix("image/") {
            return item
        }
        if let item = manifestById["cover"], item.mediaType.lowercased().hasPrefix("image/") {
            return item
        }
        return nil
    }
}

/// Parses `container.xml` and the OPF package document (SPEC §7.1 step 1).
/// Both go through the same XMLParser-backed DOM as the chapters.
enum OPFParser {
    /// Returns the OPF's book-internal path from `META-INF/container.xml`.
    static func rootfilePath(in archive: ZipArchive, epubFileName: String) throws -> String {
        let containerPath = "META-INF/container.xml"
        guard archive.containsBookPath(containerPath) else {
            throw EpubError.missingContainerXML(file: epubFileName)
        }
        let data: Data
        do {
            data = try archive.data(forBookPath: containerPath)
        } catch let error as EpubError {
            throw error
        }
        let root: XMLElement
        do {
            root = try XMLDOMParser.parse(data)
        } catch {
            let detail = (error as? XMLParseFailure)?.detail ?? "malformed XML"
            throw EpubError.invalidContainerXML(file: epubFileName, detail: detail)
        }
        guard let rootfile = root.firstDescendant(where: { $0.name == "rootfile" }),
              let fullPath = rootfile.attribute("full-path"), !fullPath.isEmpty else {
            throw EpubError.invalidContainerXML(
                file: epubFileName,
                detail: "no rootfile (book index) is declared")
        }
        let resolved = EpubBookPath.resolve(baseDir: "", href: fullPath)
        return resolved.isEmpty ? fullPath : resolved
    }

    static func parse(data: Data, opfPath: String, epubFileName: String) throws -> OPFDocument {
        let root: XMLElement
        do {
            root = try XMLDOMParser.parse(data)
        } catch {
            let detail = (error as? XMLParseFailure)?.detail ?? "malformed XML"
            throw EpubError.invalidOPF(file: epubFileName, path: opfPath, detail: detail)
        }

        let baseDir = EpubBookPath.directory(of: opfPath)
        let metadataElement = root.firstDescendant(where: { $0.name == "metadata" })
        let manifestElement = root.firstDescendant(where: { $0.name == "manifest" })
        let spineElement = root.firstDescendant(where: { $0.name == "spine" })

        // --- metadata -------------------------------------------------
        var title = ""
        var authors: [String] = []
        var language: String?
        var identifier: String?
        var series: String?
        var seriesIndex: String?
        var metaCoverId: String?
        var seriesCollectionId: String?

        if let metadataElement {
            for child in metadataElement.elementChildren {
                switch child.name {
                case "title" where title.isEmpty:
                    title = child.textContent
                case "creator":
                    let role = child.attribute(localName: "role")
                    if role == nil || role == "aut" {
                        let name = child.textContent
                        if !name.isEmpty { authors.append(name) }
                    }
                case "language" where language == nil:
                    language = child.textContent
                case "identifier" where identifier == nil:
                    identifier = child.textContent
                case "meta":
                    let name = child.attribute("name")?.lowercased()
                    let property = child.attribute("property")?.lowercased()
                    let content = child.attribute("content") ?? child.textContent
                    switch (name, property) {
                    case ("cover", _):
                        if metaCoverId == nil { metaCoverId = content }
                    case ("calibre:series", _):
                        if series == nil && !content.isEmpty { series = content }
                    case ("calibre:series_index", _):
                        if seriesIndex == nil && !content.isEmpty { seriesIndex = content }
                    case (_, "belongs-to-collection"):
                        if series == nil && !content.isEmpty { series = content }
                        seriesCollectionId = child.attribute("id")
                    case (_, "group-position"):
                        // Resolved after the loop, once the collection
                        // element (and thus its id) is known.
                        break
                    default:
                        break
                    }
                default:
                    break
                }
            }
            // EPUB 3 series position refines the collection element.
            if let seriesCollectionId {
                for child in metadataElement.elementChildren where child.name == "meta" {
                    if child.attribute("refines") == "#\(seriesCollectionId)",
                       child.attribute("property")?.lowercased() == "group-position" {
                        let value = child.textContent
                        if !value.isEmpty { seriesIndex = value }
                    }
                }
            }
        }

        // --- manifest ---------------------------------------------------
        var manifest: [ManifestItemParsed] = []
        var manifestById: [String: ManifestItemParsed] = [:]
        if let manifestElement {
            for item in manifestElement.elementChildren where item.name == "item" {
                guard let id = item.attribute("id"), !id.isEmpty,
                      let href = item.attribute("href"), !href.isEmpty else { continue }
                let parsed = ManifestItemParsed(
                    id: id,
                    href: href,
                    resolvedHref: EpubBookPath.resolve(baseDir: baseDir, href: href),
                    mediaType: item.attribute("media-type") ?? "",
                    properties: item.tokens(attribute: "properties"))
                manifest.append(parsed)
                if manifestById[id] == nil { manifestById[id] = parsed }
            }
        }

        // --- spine --------------------------------------------------------
        var spine: [SpineItemParsed] = []
        var ncxId: String?
        if let spineElement {
            ncxId = spineElement.attribute("toc")
            for ref in spineElement.elementChildren where ref.name == "itemref" {
                guard let idref = ref.attribute("idref"), !idref.isEmpty else { continue }
                let linear = ref.attribute("linear")?.lowercased() != "no"
                spine.append(SpineItemParsed(idref: idref, linear: linear))
            }
        }

        guard !manifest.isEmpty else {
            throw EpubError.invalidOPF(file: epubFileName, path: opfPath, detail: "the manifest is empty or missing")
        }
        guard !spine.isEmpty else {
            throw EpubError.invalidOPF(file: epubFileName, path: opfPath, detail: "the spine is empty or missing")
        }

        let metadata = EpubMetadata(
            title: title.isEmpty ? "Untitled" : title,
            authors: authors,
            language: language,
            series: series,
            seriesIndex: seriesIndex,
            identifier: identifier)
        return OPFDocument(
            metadata: metadata,
            manifestById: manifestById,
            manifest: manifest,
            spine: spine,
            metaCoverId: metaCoverId,
            ncxId: ncxId)
    }
}
