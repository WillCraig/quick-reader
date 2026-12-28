# EpubKit — EPUB ingestion for Quick Reader

Purpose-built EPUB parser (SPEC §15: *"no third-party EPUB dependency in
v1 — it's zip + XML + XHTML"*). Foundation + Compression only, no UI, no
third-party dependencies. Apple platforms only (`XMLParser` and the
Compression framework are not available on Linux).

- **Platforms:** iOS 26+, macOS 15+ (deployment targets in `Package.swift`)
- **Tools:** `swift-tools-version: 6.0`. The iOS floor is written
  `.iOS("26.0")` because the `.v26` enum case only exists in
  PackageDescription 6.2+; the string form expresses the same floor
  under tools 6.0.
- **Spec:** [SPEC.md](../../SPEC.md) §7.1 (pipeline), §4.2 (token stream),
  §5 (tables/images/footnotes in Full Page), §12 (broken files), §13
  fixture 6 (500-page novel: footnote exclusion, performance shape).

## Usage

```swift
import EpubKit

let book = try EpubParser.parse(data: epubData, fileName: "novel.epub")
// or: try EpubParser.parse(url: fileURL)

book.metadata.title                 // "The Quiet Comet"
book.chapters[0].tokens[16].text    // token stream (§4.2)
book.footnotes.first?.text          // popover data, excluded from stream
book.tableRefs                      // [TableRef] "Table — view" markers (§5)
book.coverData                      // Data? cover bytes (§7.1 step 5)
book.search("harbor")               // [BookPosition] full-text search (§7.1 step 6)
book.warnings                       // partial-import notes (§12); [] when clean
```

On failure, `parse` throws an ``EpubError`` — plain language, naming the
file and the problem (§12), safe to show verbatim (`error.message` /
`LocalizedError`).

## API

| Type | What it is |
|---|---|
| `EpubParser.parse(data:fileName:)` / `parse(url:)` | Entry points. Partial import: see below. |
| `TextBookParser.parse(data:format:fileName:)` / `parse(data:fileName:)` / `parse(url:format:)` | TXT/Markdown/HTML entry points (SPEC §7.3, issue #48) producing the same `EpubBook` shape. Throws `TextBookError`. |
| `TextBookParser.sniffFormat(data:)` / `TextBookFormat.fromExtension(_:)` | Content sniff (HTML/Markdown/TXT) and extension mapping for renamed files. |
| `EpubBook` | Metadata, chapters, footnotes, tableRefs, images, coverData, toc, warnings, fullTextIndex. `init` builds the index from its chapters. |
| `EpubMetadata` | `title`, `authors` (+ `author` joined), `language`, `series`, `seriesIndex`, `identifier`. Missing fields are nil/empty, never fatal. |
| `EpubChapter` | `index`, `title`, `href`, `tokens`, `text`, `imageHrefs`. |
| `Token`, `PunctuationClass`, `FootnoteRef`, `BookPosition` | Shared contract types (see “Coordinator contract” below). |
| `FootnoteRef` | `id`, `chapterIndex`, `tokenIndex` (anchor), `text`. |
| `TableRef` | `chapterIndex`, `tokenIndex` (insertion point). |
| `TocEntry` | `title`, `href`, `fragment`, `chapterIndex?`, `depth`. |
| `EpubImageRef` | Manifest image `id`/`href`/`mediaType` (metadata only). |
| `FullTextIndex` | `entries`, `positions(ofTerm:)`, `search(_:)`, `contains(term:)`. |
| `EpubError` | Equatable, `Sendable`; every case carries the file name. |

## TXT / Markdown / HTML (SPEC §7.3, issue #48)

`TextBookParser.swift` is additive: it feeds the same
`ChapterTokenizer` and returns the same `EpubBook`, so books from
these formats behave identically downstream (PreparedBook, token
cache, index).

- **TXT:** decode UTF-8 → UTF-16 (BOM, or a strong NUL-pattern
  heuristic) → Windows-1252/Latin-1. Project Gutenberg header/footer
  stripped between the `START/END OF THE PROJECT GUTENBERG` markers
  (`Title:`/`Author:` header lines become metadata). Hard-wrapped
  lines rejoin (blank line = paragraph break, single newline =
  space; runs of ≥3 short lines stay verse lines and are recorded
  as a `VerseBlockRef`). Chapters split on `Chapter/Part/Book/
  Section X`, standalone structural words (Preface, Epilogue, …),
  and ALL-CAPS short lines between blank lines; otherwise one
  chapter. A standalone `THE END` line ends the book proper.
- **Markdown:** ATX/setext headings — levels 1–2 start chapters
  (or the shallowest level present when neither exists), deeper
  headings stay in-chapter. Lists/blockquotes become paragraphs,
  links reduce to link text, emphasis/code markers are stripped,
  pipe tables become `TableRef` markers (excluded from tokens),
  fenced code becomes a code `VerseBlockRef`. Title: first level-1
  heading unless it is itself a chapter heading.
- **HTML:** tolerant tag scanner for loose article HTML (not
  well-formed XML). Block tags, headings (h1/h2 start chapters),
  `<pre>` → code verse blocks, tables → `TableRef`s with captions,
  entities decoded, `script/style/head/nav/…`/hidden subtrees
  skipped, `<img>` is a word boundary only. Hard breaks (§13
  Vinge fixture): single `<br>` joins with a space, double
  `<br><br>` is a paragraph break. Title from `<title>`, else the
  first `<h1>`; `<meta name="author">` becomes the author.

Failures are `TextBookError` (`emptyFile`, `noReadableText`),
plain-language and file-naming like `EpubError`.

## Spec mapping — §7.1 pipeline

1. **Unzip + OPF.**
   `META-INF/container.xml` rootfile → OPF parsed with `XMLParser`
   (via one small DOM shared by every stage): `dc:title`, `dc:creator`
   (role `aut` or unspecified only — editors/illustrators excluded),
   `dc:language`, `dc:identifier`; series from EPUB 3
   `belongs-to-collection` + refining `group-position`, or EPUB 2
   `calibre:series` / `calibre:series_index`; manifest and spine order.
   Cover: `properties="cover-image"` → EPUB 2 `<meta name="cover">` →
   manifest item id `cover`.
2. **Chapters.** One chapter per linear spine XHTML document that yields at
   least one token (`linear="no"` spine items — cover and other auxiliary
   pages — are excluded outright, even when they carry text; cover pages,
   TOC pages and pure endnote files yield no tokens and drop out, with all
   indices remapped). Titles resolve
   **EPUB 3 nav → EPUB 2 NCX → first heading → `"Chapter N"`**; spine
   boundaries define the chapters themselves. Nav/NCX entries are kept
   flattened in document order as `book.toc` (NCX `playOrder` honoured
   when every point declares one; nesting becomes `depth`).
3. **XHTML → tokens** in one walk; publisher CSS discarded except
   italics/bold (below), headings, lists, images, footnotes.
4. **Footnotes** excluded from the stream → `FootnoteRef` popovers.
5. **Cover** bytes loaded as `coverData`; other manifest images are
   collected as references (bytes stay in the original file for the
   Full Page renderer — a 500-page novel's illustrations are not all
   held in memory). `<img>`s encountered in a chapter are listed in
   `EpubChapter.imageHrefs`.
6. **Index** built at parse time from the tokens.
7. **Time budget:** the walk is linear per chapter over a per-chapter
   DOM (freed after tokenisation) — the shape the < 3 s budget for a
   normal novel (§7.1/§13 fixture 6) assumes. No full-book DOM is kept
   after `parse` returns… except transiently during it: all spine DOMs
   are parsed first so footnote markers in chapter 1 can be matched
   against definitions in a final endnotes file.

## Tokenisation (§4.2, as implemented here)

The chapter DOM is flattened to styled characters, then grouped on
whitespace. Position is `(chapterIndex, tokenIndex)` with `tokenIndex`
0-based **within the chapter**; `characterOffset` counts `Character`s
into `EpubChapter.text` (tokens space-joined, paragraph breaks `"\n\n"`).

- **Never split:** `1,000.50`, URLs, e-mail addresses and hyphenated
  compounds contain no whitespace, so they stay single tokens.
- **Hyphenated line breaks rejoined:** `exam-\nple` → `example`
  (letter, hyphen, whitespace, lowercase letter). Soft hyphens
  (U+00AD) are removed.
- **No orphan punctuation:** a token with no letters/numbers (`—`,
  `...`, `"`) merges into the previous token; a leading one prepends
  to the following token.
- **Punctuation classes:** trailing closers (`" ” ’ ) ] } »`) are
  ignored when judging the terminator. `,` → `.comma`; `;`/`:` →
  `.semicolonColon`; `. ! ?` and ellipses (`…`, `...`) → `.sentenceEnd`;
  other terminal punctuation (dash, slash, URL/e-mail tokens) →
  `.other`; otherwise `.none`. **Abbreviations never pause:** a built-in
  list (Dr., Mr., Mrs., Ms., Prof., Sr., Jr., St., vs., etc., e.g.,
  i.e., U.S., U.K., U.S.A., a.m., p.m., Fig., No., approx., dept.,
  inc., ltd., months, …) plus single-letter initials (`J.`, `J.R.R.`)
  classify as `.none`. Finally, the last non-heading token of a
  paragraph overrides to `.paragraphEnd` (the §4.3 paragraph pause).
- **Paragraph starts:** first token of a block (`p`, `h1–h6`, `li`,
  `blockquote`, `div`, `section`, `article`, `pre`, `figcaption`,
  `dt/dd`, …), after `<br>`/`<hr>`, and the chapter's first token.
- **Styles:** `isHeading` inside `h1–h6`; `isItalic` from `<em>`/`<i>`
  or inline `font-style: italic|oblique`; `isBold` from `<strong>`/`<b>`
  or inline `font-weight: bold|bolder|≥600`. A token takes the style of
  its first character (a word split by inline markup is one token).
- **Skipped subtrees:** `script`, `style`, `head`, `svg`, `iframe`,
  `object`, `embed`, `form` controls, `noscript`, `template`, `<nav>`
  (TOC lists are not body text), hidden elements (`hidden` attr,
  `display:none`, `visibility:hidden`), footnote definitions, reference
  markers, backlinks, and `<table>` (recorded as a `TableRef` instead).
  `<img>` contributes a word boundary only — alt text is not tokenised.

## Footnotes

Definitions are recognised in layers, strongest first (see
`FootnoteHeuristics` in `ChapterParser.swift`):

1. Singular `epub:type="footnote"|"endnote"`,
   `role="doc-footnote"|"doc-endnote"|"footnote"|"endnote"`, or a
   footnote-ish class (`footnote`, `endnote`, `my-footnote`, …) on a
   content element (`aside`, `div`, `section`, `p`, `li`, `span`, `td`).
   Plural containers (`epub:type="endnotes"`, `class="footnotes"`, …)
   are *not* definitions themselves — they set a “notes section” flag
   for their children.
2. Inside a notes section: `<li>` items, footnote-shaped ids, or
   blocks containing a backlink.
3. A footnote-shaped id on a block element — `fn1`, `fn-2`, `en3`,
   `footnote-1`, `endnote7` (the part after the prefix must be empty,
   start with a digit, or be separator+digit, so `english`/`fnord`
   don't match).
4. An `<aside>` with a footnote-shaped id / note-ish class containing
   a backlink.

A bare `<aside>` with none of these hints is body text (sidebars stay
readable).

**Reference markers** suppressed from the stream (and recorded as
anchors): `epub:type="noteref"`, `role="doc-noteref"`, `noteref`-ish
class, any anchor whose fragment matches a known definition id, and
`<sup>` elements whose entire content is a digit marker (`<sup>1</sup>`,
`<sup>[2]</sup>`).

**Backlinks stripped** from footnote text (and never tokenised):
`epub:type="backlink"`, `role="doc-backlink"`, backlink/backref-ish
classes, or an anchor whose whole text is a return symbol
(`↩ ← ↑ ↥ ⬆`).

**Anchoring**, in order: the noteref pointing at the definition →
the definition's backlink target in the body → the definition's own
position. Anchors in dropped (tokenless) chapters fall back to the end
of the previous retained chapter, or the start of the next. Definitions
without an id get a generated `footnote-N` id; duplicates keep the
first and warn. `tokenIndex` is the insertion point (index of the next
token after the marker); table refs use the same convention.

## ZIP format notes

Custom central-directory reader (`ZipReader.swift`):

- **STORE (0)** and **DEFLATE (8)**. DEFLATE payloads are raw RFC 1951
  streams; they are inflated with the Compression framework's
  `COMPRESSION_ZLIB`, which Apple defines as raw DEFLATE
  (`deflateInit2(..., -15, ...)` in zlib terms) — exactly ZIP method 8.
  Test fixtures exercise both (the DEFLATE fixture is written with
  `compression_encode_buffer`).
- Sizes/offsets come from the **central directory**, so data-descriptor
  entries (streamed zips) read correctly; the local header only locates
  each payload. Every entry's **CRC-32 is verified** after inflation.
- Entry names are UTF-8 with Latin-1 fallback; `\` is normalised to
  `/`. Book paths are resolved lexically (`..`, `.`, fragments stripped,
  `%`-encoding decoded) and looked up under exact, decoded and encoded
  spellings.
- **Rejected with named errors** (never a crash): non-zip/truncated
  data, CRC mismatch, implausible expanded sizes, **ZIP64** (> 4 GiB
  envelope), **multi-disk** archives, and compression methods other
  than STORE/DEFLATE (bzip2, LZMA, …). A book EPUB needs none of these.
- The `mimetype` entry is not required to be first or stored — the
  parser ignores it and goes straight to `container.xml`.

## Errors & partial import (§12)

`EpubError` cases: `emptyFile`, `unreadableFile`, `corruptZip`,
`unsupportedZipFeature`, `missingContainerXML`, `invalidContainerXML`,
`missingOPF`, `invalidOPF`, `missingFile`, `noChaptersParsed`,
`drmProtected` — each with `message` naming file + problem.
`drmProtected` is thrown before any parsing when
`META-INF/encryption.xml` encrypts a content document/OPF with a
content cipher (SPEC §1: DRM books cannot be imported). IDPF/Adobe
font-obfuscation entries in that file do not trigger it (issue #89);
an unreadable/malformed `encryption.xml` fails closed as DRM.

**Partial import:** a missing or malformed spine chapter is skipped
with a plain-language entry in `book.warnings`, and the chapters that
did parse are returned (indices remapped, anchors re-based). The same
applies to a missing cover or unreadable nav/NCX (falling back to the
next title source). An error is thrown only when *no* chapter survives
or the container/OPF structure itself is unusable.

## Full-text index

`[normalised term → [BookPosition]]`, built from the tokens.
Normalisation: lower-cased, leading/trailing non-alphanumerics trimmed
(`Harbor.` → `harbor`); interior punctuation kept (`1,000.50`,
`don't`). `search("term")` returns all positions; a multi-word query
is a **phrase** search (consecutive tokens, same chapter). Footnote
and table text is not indexed (§5/§7.1 step 4).

Since #24 the index is also **persisted**: `FullTextIndexStore` writes
a versioned `FullTextIndexFile` (`currentVersion` 1) beside the
per-book token cache (`<id>.tokens.json` → `<id>.searchindex.json`),
regenerable and excluded from sync like the cache (§9) — a missing,
corrupt, or future-version file loads as nil and is rebuilt from the
tokens. Generic builders `init(tokenChapters:)` (a `[[Token]]` cache,
array coordinates are truth) and `init(tokens:)` (a flat stamped
stream, e.g. PDF reflow) feed any ingest path, and
`rankedSearch(_:limit:)` ranks phrase hits before scattered
all-terms-in-chapter hits for search-in-book (§5).

## Limitations (deliberate, v1)

- Chapters must be **well-formed XML**. A malformed chapter is skipped
  with a warning (partial import) rather than recovered with lenient
  HTML-soup parsing. Common named HTML entities (`&mdash;`, `&nbsp;`,
  …) are rewritten to numeric references before parsing, since a
  non-validating parser without the XHTML DTD would otherwise abort
  the whole chapter on one unknown entity.
- **Tables** are skipped with a `TableRef` marker only; rendering them
  as tables in Full Page is the reader workstream's job (§5).
- **Images** other than the cover are references, not bytes (§7.1
  step 5 + §14 memory). Fixed-layout spine image items are not
  chapters.
- Whitespace tokenisation is **LTR-oriented** (§12): CJK text tokenises
  as long runs (character-chunk mode is v2 per spec), RTL books open
  but RSVP behaviour for them is out of scope here.
- Poetry/verse detection (§5) is not attempted; `<br>` starts a new
  paragraph line.

## Coordinator contract notes

- `Token`, `PunctuationClass`, `BookPosition` use exactly the shared
  field names/order from the workstream brief. `FootnoteRef` adds the
  brief's required anchor field `tokenIndex` (between `chapterIndex`
  and `text`), and `BookPosition` additionally conforms to `Hashable`
  (additive; the index's phrase search needs it).

## Tests

```sh
cd Packages/EpubKit && swift test
```

11 XCTest cases. Fixtures are built **in code at test time** — a
hand-written zip writer (STORE, or DEFLATE via Compression) assembles:
mimetype, container.xml, OPF (series + editor-role creator + cover),
EPUB 3 nav (nested entries), two XHTML chapters (heading, paragraphs,
`<em>`/`<strong>`, abbreviation/number tokens, hyphenated line break,
`<aside epub:type="footnote">` with backlink, table, `<img>`), cover
bytes; plus an EPUB 2 fixture (NCX nested navPoints, `calibre:series`,
meta cover) and a cross-chapter footnote fixture (reference in
chapter 1, definition in a tokenless endnotes file, heading-fallback
title). Assertions cover metadata, chapter count/titles, token
counts/flags/punctuation/offsets, footnote exclusion + anchor, cover
bytes, index term & phrase search at known positions, DEFLATE parity,
corrupt/truncated zip errors, missing container/OPF errors,
partial import around a missing spine file, DRM rejection (content-
cipher `META-INF/encryption.xml` on an otherwise-valid EPUB; font
obfuscation alone opens, mixed/malformed declarations fail closed),
and exclusion
of a `linear="no"` spine item that carries text. No real or copyrighted
`.epub` is committed anywhere (parser behaviour was additionally
spot-checked against public-domain Project Gutenberg EPUBs during
development, scratch only).
