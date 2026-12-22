import Foundation

/// Decoded shape of `fixtures/manifest.json` (SPEC §13 test corpus).
/// The JSON file is the source of truth pinned by `ManifestTests`; this
/// model exists so tests (and future tooling) read it typed instead of
/// re-deriving the schema per call site.
public struct FixtureManifest: Codable, Equatable, Sendable {
    public var fixtures: [FixtureEntry]

    public init(fixtures: [FixtureEntry]) {
        self.fixtures = fixtures
    }

    public func fixture(id: String) -> FixtureEntry? {
        fixtures.first { $0.id == id }
    }
}

/// One §13 fixture. `expectedChapters` / `expectedWordCountRange` /
/// `knownSentence` are nil where the real file has not been measured yet
/// (honest unknown beats a fabricated number — see `status`/`notes`);
/// generated stand-ins always carry exact values.
public struct FixtureEntry: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// "gutenberg" | "public" | "generated" (SPEC §13 sourcing rules).
    public var source: String
    public var licenseBasis: String
    public var expectedChapters: Int?
    /// Inclusive [min, max] expected total token count, nil if unmeasured.
    public var expectedWordCountRange: [Int]?
    public var knownSentence: KnownSentence?
    public var importTimeBudgetSec: Double
    /// What generates this fixture at test time, nil for real files that
    /// are fetched/supplied locally and never committed.
    public var generatedBy: String?
    public var generatedAtTestTime: Bool
    /// Generated stand-in used by the acceptance suite when the real file
    /// cannot be committed or supplied, nil when the real file is used.
    public var standIn: String?
    /// "automated" | "manual" | "blocked" | "measured" — see ACCEPTANCE.md.
    public var status: String
    public var notes: String

    public init(
        id: String,
        name: String,
        source: String,
        licenseBasis: String,
        expectedChapters: Int?,
        expectedWordCountRange: [Int]?,
        knownSentence: KnownSentence?,
        importTimeBudgetSec: Double,
        generatedBy: String?,
        generatedAtTestTime: Bool,
        standIn: String?,
        status: String,
        notes: String
    ) {
        self.id = id
        self.name = name
        self.source = source
        self.licenseBasis = licenseBasis
        self.expectedChapters = expectedChapters
        self.expectedWordCountRange = expectedWordCountRange
        self.knownSentence = knownSentence
        self.importTimeBudgetSec = importTimeBudgetSec
        self.generatedBy = generatedBy
        self.generatedAtTestTime = generatedAtTestTime
        self.standIn = standIn
        self.status = status
        self.notes = notes
    }
}

/// A sentence whose exact position is known, for the position-sync test
/// (SPEC §13/§17): the tokens at `(chapterIndex, tokenIndex…)` must join
/// to `text`.
public struct KnownSentence: Codable, Equatable, Sendable {
    public var text: String
    public var chapterIndex: Int
    /// tokenIndex of the sentence's first token within its chapter.
    public var tokenIndex: Int

    public init(text: String, chapterIndex: Int, tokenIndex: Int) {
        self.text = text
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
    }
}
