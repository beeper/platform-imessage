import Foundation
import IMDatabase
import IMessageCore

struct GroupAudienceChangedError: LocalizedError, Sendable {
    let message: String

    var errorDescription: String? {
        message
    }
}

struct GroupRouteAudience: Equatable, Sendable {
    let displayName: String
    let participants: Set<String>
}

struct ResolvedWriteTarget: Equatable, Sendable {
    let canonical: String
    let active: String
    let audience: GroupRouteAudience?
}

/// Tracks the last observed active sibling and audience for each unified group
/// chat so writes never silently reach a stale or changed audience after a
/// group membership or name change splits a cluster.
struct GroupRouteTracker: Sendable {
    private struct TrackedCluster: Equatable, Sendable {
        let activeGUID: String
        let audience: GroupRouteAudience
    }

    private var trackedByCanonical = [String: TrackedCluster]()

    /// Seeds initial cluster routes without overwriting existing tracked routes
    /// (used at startup so an existing split guard is never silently cleared).
    mutating func seedIfAbsent(topology: GroupThreadTopology) {
        for cluster in topology.clusters where trackedByCanonical[cluster.canonicalGUID] == nil {
            trackedByCanonical[cluster.canonicalGUID] = TrackedCluster(
                activeGUID: cluster.activeGUID,
                audience: GroupRouteAudience(
                    displayName: cluster.displayName,
                    participants: cluster.participants
                )
            )
        }
    }

    /// Updates tracked routes for threads whose refreshed metadata was just
    /// returned to the client (`getThreads` / `getThread`), clearing any prior
    /// split guard for those threads now that the UI has updated participants.
    mutating func acknowledge(canonicalGUIDs: some Sequence<String>, topology: GroupThreadTopology) {
        for canonicalGUID in canonicalGUIDs {
            if let cluster = topology.clusterByGUID[canonicalGUID], cluster.canonicalGUID == canonicalGUID {
                trackedByCanonical[canonicalGUID] = TrackedCluster(
                    activeGUID: cluster.activeGUID,
                    audience: GroupRouteAudience(
                        displayName: cluster.displayName,
                        participants: cluster.participants
                    )
                )
            } else {
                trackedByCanonical.removeValue(forKey: canonicalGUID)
            }
        }
    }

    mutating func clear(canonicalGUID: String) {
        trackedByCanonical.removeValue(forKey: canonicalGUID)
    }

    mutating func clearAll() {
        trackedByCanonical.removeAll()
    }

    mutating func resolveWriteTarget(
        rawGUID: String,
        topology: GroupThreadTopology,
        expectedAudience: GroupRouteAudience?,
        loadAudience: (String) throws -> (displayName: String, participants: Set<String>)?
    ) throws -> ResolvedWriteTarget {
        let canonical = topology.canonicalGUID(for: rawGUID)
        let currentCluster = topology.clusterByGUID[rawGUID]
        let active = currentCluster?.activeGUID ?? canonical

        let currentAudience: GroupRouteAudience?
        if let currentCluster {
            currentAudience = GroupRouteAudience(
                displayName: currentCluster.displayName,
                participants: currentCluster.participants
            )
        } else if let loaded = try loadAudience(active) {
            currentAudience = GroupRouteAudience(
                displayName: loaded.displayName,
                participants: loaded.participants
            )
        } else {
            currentAudience = nil
        }

        if let expectedAudience, currentAudience != expectedAudience {
            throw GroupAudienceChangedError(
                message: "This group conversation changed participants or name while sending; refresh threads and try again."
            )
        }

        if let tracked = trackedByCanonical[canonical] {
            // If the resolved target itself changed audience/name (for example,
            // canonical A gained/lost a participant), refuse to write silently.
            if let currentAudience, currentAudience != tracked.audience {
                throw GroupAudienceChangedError(
                    message: "This group conversation changed participants or name; refresh threads before sending."
                )
            }

            if let currentCluster {
                if !currentCluster.memberGUIDs.contains(tracked.activeGUID),
                   let previousStillPresent = try loadAudience(tracked.activeGUID),
                   GroupRouteAudience(
                       displayName: previousStillPresent.displayName,
                       participants: previousStillPresent.participants
                   ) != tracked.audience {
                    throw GroupAudienceChangedError(
                        message: "This group conversation changed participants or name and split into a separate chat; refresh threads before sending."
                    )
                }
                trackedByCanonical[canonical] = TrackedCluster(
                    activeGUID: currentCluster.activeGUID,
                    audience: GroupRouteAudience(
                        displayName: currentCluster.displayName,
                        participants: currentCluster.participants
                    )
                )
            } else if tracked.activeGUID != canonical {
                // Cluster dissolved: if the previously active sibling still exists with a
                // changed audience/name, refuse to fall back silently to the stale canonical row.
                if let previousStillPresent = try loadAudience(tracked.activeGUID) {
                    let previousAudience = GroupRouteAudience(
                        displayName: previousStillPresent.displayName,
                        participants: previousStillPresent.participants
                    )
                    if previousAudience != tracked.audience {
                        throw GroupAudienceChangedError(
                            message: "This group conversation changed participants or name and split into a separate chat; refresh threads before sending."
                        )
                    }
                } else {
                    // The previous active sibling was deleted; safe to clear the stale route.
                    trackedByCanonical.removeValue(forKey: canonical)
                }
            }
        } else if let currentCluster {
            trackedByCanonical[canonical] = TrackedCluster(
                activeGUID: currentCluster.activeGUID,
                audience: GroupRouteAudience(
                    displayName: currentCluster.displayName,
                    participants: currentCluster.participants
                )
            )
        }

        return ResolvedWriteTarget(
            canonical: canonical,
            active: active,
            audience: currentAudience
        )
    }
}
