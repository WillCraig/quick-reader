import Foundation
import RsvpEngine

// MARK: - Position conflict resolution (SPEC §9)
//
// Pure value logic: Foundation only, no SwiftData / CloudKit dependencies, so
// it is fully unit-testable and can be reused wherever two copies of a book
// position meet (sync merge, crash-safe file vs store, future import).
//
// SPEC §9 rule, verbatim: "the further position wins only if it's newer *and*
// from a session that played ≥ 30 s; otherwise newest timestamp wins."
// "(Prevents an accidental open on the other device from wiping your place.)"
//
// How this implementation reads that sentence (pinned by tests):
//  a. Further + newer + session ≥ 30 s  -> further position wins (rule path).
//  b. Further + older (nearer is newer) -> newer timestamp wins, i.e. nearer,
//     regardless of either session length (fallback path).
//  c. Further + newer + session < 30 s  -> "otherwise newest timestamp wins",
//     and the newest entry *is* the further one, so further wins via the
//     fallback path. This is the literal reading of the sentence.
//
// Ambiguity flagged for the coordinator (see SYNC.md): under the literal
// reading (c) the ≥ 30 s clause never changes the outcome — whenever the
// further entry is newer it wins anyway as "newest", and whenever it is not
// newer it loses anyway. The alternative reading gives the clause teeth:
// "further wins only if newer AND ≥ 30 s; otherwise the nearer entry wins",
// which would flip case (c) to nearer (a short session that jumped far
// ahead is treated like the accidental open §9 wants to guard against).
// The code below keeps the two paths distinct (`reason`) so flipping (c)
// later is a one-line change in `resolve` plus its pinned test.

/// One side's copy of a book position, with the metadata §9 needs.
public struct PositionSnapshot: Codable, Equatable, Sendable {
    public var position: BookPosition
    public var updatedAt: Date
    /// Seconds played in the session that wrote this position
    /// (`PositionRecord.lastSessionSeconds` in the SwiftData model).
    public var lastSessionSeconds: Double

    public init(position: BookPosition, updatedAt: Date, lastSessionSeconds: Double) {
        self.position = position
        self.updatedAt = updatedAt
        self.lastSessionSeconds = lastSessionSeconds
    }
}

public enum PositionSide: String, Codable, Sendable {
    case local
    case remote

    public var other: PositionSide { self == .local ? .remote : .local }
}

/// Which branch of the §9 rule decided the outcome.
public enum PositionResolutionReason: String, Codable, Sendable {
    /// Further position, strictly newer timestamp, session ≥ 30 s (SPEC §9 main clause).
    case furtherNewerAndSessionAtLeast30Seconds
    /// "Otherwise newest timestamp wins" (§9 fallback). Covers equal-position
    /// metadata resolution and case (c) above, where the fallback winner is
    /// the further position despite a < 30 s session.
    case newestTimestampWins
    /// Positions and timestamps both equal: prefer the further position so a
    /// same-instant write does not move the reader backwards.
    case equalTimestampsPreferFurtherPosition
    /// Everything equal: keep the local copy (stable, arbitrary).
    case completeTiePrefersLocal
}

public struct PositionResolution: Sendable {
    public var winnerSide: PositionSide
    public var winningSnapshot: PositionSnapshot
    public var losingSnapshot: PositionSnapshot
    public var reason: PositionResolutionReason

    public init(
        winnerSide: PositionSide,
        winningSnapshot: PositionSnapshot,
        losingSnapshot: PositionSnapshot,
        reason: PositionResolutionReason
    ) {
        self.winnerSide = winnerSide
        self.winningSnapshot = winningSnapshot
        self.losingSnapshot = losingSnapshot
        self.reason = reason
    }
}

public enum PositionConflictResolver {
    /// SPEC §9 threshold: a further position only wins by the main clause
    /// when its session played at least this many seconds.
    public static let minimumSessionSecondsForFurtherPosition: TimeInterval = 30

    /// Resolve `local` vs `remote` per SPEC §9. Symmetric: swapping the
    /// arguments yields the same winning snapshot, except for a complete
    /// tie, which deterministically prefers the first (`local`) argument.
    public static func resolve(local: PositionSnapshot, remote: PositionSnapshot) -> PositionResolution {
        let bySide: [PositionSide: PositionSnapshot] = [.local: local, .remote: remote]

        func resolution(winner: PositionSide, reason: PositionResolutionReason) -> PositionResolution {
            PositionResolution(
                winnerSide: winner,
                winningSnapshot: bySide[winner]!,
                losingSnapshot: bySide[winner.other]!,
                reason: reason
            )
        }

        // Equal positions: the newer timestamp's metadata wins (position is
        // identical, so this only decides which copy's timestamp/session
        // metadata survives the merge). Ties: larger session length, then local.
        if local.position == remote.position {
            if local.updatedAt != remote.updatedAt {
                return resolution(
                    winner: local.updatedAt > remote.updatedAt ? .local : .remote,
                    reason: .newestTimestampWins
                )
            }
            if local.lastSessionSeconds != remote.lastSessionSeconds {
                // NaN compares unequal to everything; treat it as the smaller value.
                let localSeconds = local.lastSessionSeconds.isNaN ? -Double.infinity : local.lastSessionSeconds
                let remoteSeconds = remote.lastSessionSeconds.isNaN ? -Double.infinity : remote.lastSessionSeconds
                if localSeconds != remoteSeconds {
                    return resolution(
                        winner: localSeconds > remoteSeconds ? .local : .remote,
                        reason: .newestTimestampWins
                    )
                }
            }
            return resolution(winner: .local, reason: .completeTiePrefersLocal)
        }

        let furtherSide: PositionSide = local.position > remote.position ? .local : .remote
        let nearerSide = furtherSide.other
        let further = bySide[furtherSide]!
        let nearer = bySide[nearerSide]!

        // §9 main clause: further + strictly newer + session ≥ 30 s.
        // (NaN session length fails the ≥ comparison, as intended.)
        if further.updatedAt > nearer.updatedAt,
           further.lastSessionSeconds >= minimumSessionSecondsForFurtherPosition {
            return resolution(winner: furtherSide, reason: .furtherNewerAndSessionAtLeast30Seconds)
        }

        // §9 fallback: newest timestamp wins. Note case (c): further + newer
        // + < 30 s lands here and still returns the further entry, because
        // it is the newest. See the ambiguity note at the top of this file.
        if further.updatedAt != nearer.updatedAt {
            return resolution(
                winner: further.updatedAt > nearer.updatedAt ? furtherSide : nearerSide,
                reason: .newestTimestampWins
            )
        }

        // Equal timestamps, different positions: further wins the tie.
        return resolution(winner: furtherSide, reason: .equalTimestampsPreferFurtherPosition)
    }

    /// Convenience for callers that only need the winning snapshot.
    public static func winningSnapshot(local: PositionSnapshot, remote: PositionSnapshot) -> PositionSnapshot {
        resolve(local: local, remote: remote).winningSnapshot
    }
}
