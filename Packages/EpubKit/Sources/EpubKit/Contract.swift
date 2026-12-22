import Foundation
@_exported import RsvpEngine

// Canonical token contract lives in RsvpEngine (SPEC §4.2, unified in
// workstream E). EpubKit previously carried a duplicate copy here, with
// `FootnoteRef` gaining an extra `tokenIndex` anchor field; that field now
// lives on the canonical `FootnoteRef` (additive, default 0). This file
// re-exports RsvpEngine so existing `import EpubKit` clients keep seeing
// `Token` / `PunctuationClass` / `FootnoteRef` / `BookPosition`.
