import Foundation

/// Plain-language import errors (SPEC §12: "corrupt EPUB → plain-language
/// error naming the file and the problem"). Every case carries the file
/// name; `message` is safe to show to the user verbatim.
public enum EpubError: Error, Equatable, Sendable {
    /// The input data was empty.
    case emptyFile(file: String)
    /// The file the parser was asked to read could not be opened.
    case unreadableFile(path: String, detail: String)
    /// The archive is not a readable zip (bad/truncated central directory,
    /// CRC mismatch, truncated entry data, …).
    case corruptZip(file: String, detail: String)
    /// A zip feature this reader deliberately does not support
    /// (ZIP64, multi-disk archives, exotic compression methods).
    case unsupportedZipFeature(file: String, feature: String)
    /// `META-INF/container.xml` is absent from the archive.
    case missingContainerXML(file: String)
    /// `container.xml` exists but does not name a usable OPF rootfile.
    case invalidContainerXML(file: String, detail: String)
    /// The OPF package document named by the container is absent.
    case missingOPF(file: String, path: String)
    /// The OPF exists but has no usable manifest/spine.
    case invalidOPF(file: String, path: String, detail: String)
    /// A manifest item references a file that is not in the archive.
    /// (Non-fatal when raised per-chapter during a partial import — see
    /// `EpubBook.warnings`.)
    case missingFile(file: String, path: String)
    /// Every spine chapter failed to parse, so no partial book exists.
    case noChaptersParsed(file: String)
    /// `META-INF/encryption.xml` encrypts content documents/OPF with a
    /// content cipher: the book is DRM-protected (copy-protected),
    /// which Quick Reader does not open (SPEC §1 non-goal: DRM books
    /// cannot be imported, stated plainly). Font obfuscation alone
    /// (IDPF/Adobe entries in that file) does not raise this (issue #89).
    case drmProtected(file: String)

    /// User-facing sentence naming file and problem.
    public var message: String {
        switch self {
        case .emptyFile(let file):
            return "\(file) is empty, so it cannot be opened as a book."
        case .unreadableFile(let path, let detail):
            return "\(path) could not be read: \(detail)"
        case .corruptZip(let file, let detail):
            return "\(file) looks like a damaged EPUB file: \(detail)"
        case .unsupportedZipFeature(let file, let feature):
            return "\(file) uses a ZIP feature Quick Reader does not support: \(feature)."
        case .missingContainerXML(let file):
            return "\(file) is missing its container file (META-INF/container.xml), so it is not a complete EPUB."
        case .invalidContainerXML(let file, let detail):
            return "\(file) has a damaged container file: \(detail)"
        case .missingOPF(let file, let path):
            return "\(file) is missing its book index (\(path))."
        case .invalidOPF(let file, let path, let detail):
            return "\(file) has a damaged book index (\(path)): \(detail)"
        case .missingFile(let file, let path):
            return "\(file) is missing a file it references: \(path)."
        case .noChaptersParsed(let file):
            return "No chapters could be read from \(file). The file may be damaged."
        case .drmProtected(let file):
            return "\(file) is DRM-protected (copy-protected), so it can't be opened. Quick Reader can only open DRM-free books — please use a DRM-free copy of this book."
        }
    }
}

extension EpubError: LocalizedError {
    public var errorDescription: String? { message }
}

/// Internal failure while building the lightweight XML DOM. Mapped to a
/// public `EpubError` case at the ingestion boundary.
struct XMLParseFailure: Error, Equatable, Sendable {
    var detail: String
}
