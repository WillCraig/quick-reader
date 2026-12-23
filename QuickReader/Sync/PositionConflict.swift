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
//  c'. Further + newer + session < 30 s -> nearer (existing) position wins,
//     even though the further entry has the newest timestamp. This is the
//     decided reading (SPEC §9 case (c′), issue #16): it gives the ≥ 30 s
//     clause teeth — a short session that jumped far ahead is treated like
//     the accidental open §9 wants to guard against — whereas the former
//     literal reading (c) let the further entry win via the fallback anyway,
//     so the clause never changed the outcome.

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
    /// Case (c′) (SPEC §9 clarified, issue #16): further position is strictly
    /// newer but its session played < 30 s, so the nearer (existing) position
    /// wins despite the further entry's newer timestamp.
    case nearerWinsFurtherNewerButSessionUnder30Seconds
    /// "Otherwise newest timestamp wins" (§9 fallback). Covers equal-position
    /// metadata resolution and case (b) above, where the further entry is older.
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

        // Case (c′) (SPEC §9 clarified, issue #16): further + strictly newer
        // but session < 30 s (the main clause above failed) -> nearer wins,
        // even though the further entry has the newest timestamp.
        if further.updatedAt > nearer.updatedAt {
            return resolution(
                winner: nearerSide,
                reason: .nearerWinsFurtherNewerButSessionUnder30Seconds
            )
        }

        // §9 fallback: newest timestamp wins (case (b): further is older,
        // so this returns the nearer entry).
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
