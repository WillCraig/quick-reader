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

/// SPEC §13 sourcing rules. JSON stays the lowercase raw value so the
/// manifest remains readable.
public enum FixtureSource: String, Codable, Equatable, Sendable, CaseIterable {
    /// Project Gutenberg public-domain text, fetched locally and never committed.
    case gutenberg
    /// Other publicly reachable files supplied locally or by URL, never vendored.
    case `public`
    /// Original or synthetic material produced for the suite, never a real book.
    case generated
}

/// Closed vocabulary for a fixture's acceptance-leg status. These mix
/// measurement state (`measured`) with remaining work (`manual`,
/// `automated`, `blocked`); the allowed strings are documented in
/// ACCEPTANCE.md so the JSON cannot drift into free-form labels.
public enum FixtureStatus: String, Codable, Equatable, Sendable, CaseIterable {
    /// Counts were recorded from a local measurement of the real or generated file.
    case measured
    /// Remaining verification is a human/local step (real bytes stay uncommitted).
    case manual
    /// The suite generates the fixture in-process and checks it exactly.
    case automated
    /// The leg cannot be verified yet (for example degraded real-world scans).
    case blocked
}

/// One §13 fixture. `expectedChapters` / `expectedWordCountRange` /
/// `knownSentence` are nil where the real file has not been measured yet
/// (honest unknown beats a fabricated number — see `status`/`notes`);
/// generated stand-ins always carry exact values.
public struct FixtureEntry: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var source: FixtureSource
    public var licenseBasis: String
    public var expectedChapters: Int?
    /// Inclusive expected total token count, nil if unmeasured.
    /// JSON is a two-element `[min, max]` array; decode rejects a missing
    /// key, any other length, or an inverted pair.
    public var expectedWordCountRange: ClosedRange<Int>?
    public var knownSentence: KnownSentence?
    public var importTimeBudgetSec: Double
    /// What produces this fixture, nil for real files that are
    /// fetched/supplied locally and never committed.
    public var generatedBy: String?
    /// True when the fixture bytes are generated for the suite and never
    /// committed. This is not a claim that generation happens inside
    /// `swift test`: fixture 5 is produced by a manually run script.
    public var generatedNotCommitted: Bool
    /// Generated stand-in used by the acceptance suite when the real file
    /// cannot be committed or supplied, nil when the real file is used.
    public var standIn: String?
    public var status: FixtureStatus
    public var notes: String

    public init(
        id: String,
        name: String,
        source: FixtureSource,
        licenseBasis: String,
        expectedChapters: Int?,
        expectedWordCountRange: ClosedRange<Int>?,
        knownSentence: KnownSentence?,
        importTimeBudgetSec: Double,
        generatedBy: String?,
        generatedNotCommitted: Bool,
        standIn: String?,
        status: FixtureStatus,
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
        self.generatedNotCommitted = generatedNotCommitted
        self.standIn = standIn
        self.status = status
        self.notes = notes
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case source
        case licenseBasis
        case expectedChapters
        case expectedWordCountRange
        case knownSentence
        case importTimeBudgetSec
        case generatedBy
        case generatedNotCommitted
        case standIn
        case status
        case notes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        source = try container.decode(FixtureSource.self, forKey: .source)
        licenseBasis = try container.decode(String.self, forKey: .licenseBasis)
        expectedChapters = try container.decodeIfPresent(Int.self, forKey: .expectedChapters)
        expectedWordCountRange = try Self.decodeWordCountRange(from: container)
        knownSentence = try container.decodeIfPresent(KnownSentence.self, forKey: .knownSentence)
        importTimeBudgetSec = try container.decode(Double.self, forKey: .importTimeBudgetSec)
        generatedBy = try container.decodeIfPresent(String.self, forKey: .generatedBy)
        generatedNotCommitted = try container.decode(Bool.self, forKey: .generatedNotCommitted)
        standIn = try container.decodeIfPresent(String.self, forKey: .standIn)
        status = try container.decode(FixtureStatus.self, forKey: .status)
        notes = try container.decode(String.self, forKey: .notes)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(source, forKey: .source)
        try container.encode(licenseBasis, forKey: .licenseBasis)
        try container.encodeIfPresent(expectedChapters, forKey: .expectedChapters)
        if let expectedWordCountRange {
            try container.encode(
                [expectedWordCountRange.lowerBound, expectedWordCountRange.upperBound],
                forKey: .expectedWordCountRange
            )
        } else {
            try container.encodeNil(forKey: .expectedWordCountRange)
        }
        try container.encodeIfPresent(knownSentence, forKey: .knownSentence)
        try container.encode(importTimeBudgetSec, forKey: .importTimeBudgetSec)
        try container.encodeIfPresent(generatedBy, forKey: .generatedBy)
        try container.encode(generatedNotCommitted, forKey: .generatedNotCommitted)
        try container.encodeIfPresent(standIn, forKey: .standIn)
        try container.encode(status, forKey: .status)
        try container.encode(notes, forKey: .notes)
    }

    /// Decode `[min, max]` into `ClosedRange<Int>`. A missing key, empty
    /// array, 1-element array, extra values, or inverted bounds fail here
    /// instead of at a later `[0]`/`[1]` index.
    private static func decodeWordCountRange(
        from container: KeyedDecodingContainer<CodingKeys>
    ) throws -> ClosedRange<Int>? {
        guard container.contains(.expectedWordCountRange) else {
            throw DecodingError.keyNotFound(
                CodingKeys.expectedWordCountRange,
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "expectedWordCountRange is required; use null when unmeasured"
                )
            )
        }
        if try container.decodeNil(forKey: .expectedWordCountRange) {
            return nil
        }
        let values = try container.decode([Int].self, forKey: .expectedWordCountRange)
        guard values.count == 2 else {
            throw DecodingError.dataCorruptedError(
                forKey: .expectedWordCountRange,
                in: container,
                debugDescription: "expectedWordCountRange must be a two-element [min, max] array, got \(values.count) value(s)"
            )
        }
        let lower = values[0]
        let upper = values[1]
        guard lower <= upper else {
            throw DecodingError.dataCorruptedError(
                forKey: .expectedWordCountRange,
                in: container,
                debugDescription: "expectedWordCountRange min \(lower) exceeds max \(upper)"
            )
        }
        return lower...upper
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
