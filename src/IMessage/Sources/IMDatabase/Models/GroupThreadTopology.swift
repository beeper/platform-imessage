import Foundation

/// Metadata for an active group chat (`style == 43`) used to cluster sibling
/// `chat.db` rows that Apple Messages presents as one conversation.
package struct GroupThreadRow: Sendable {
    package let rowID: Int
    package let guid: String
    package let displayName: String
    package let groupID: String?
    package let lastMessageDate: Int
    package let lastMessageRowID: Int
    package let lastReadMessageTimestamp: Int
    package let participants: Set<String>
    package let handleIDByPersonCentricID: [String: String]

    package init(
        rowID: Int,
        guid: String,
        displayName: String,
        groupID: String?,
        lastMessageDate: Int,
        lastMessageRowID: Int,
        lastReadMessageTimestamp: Int,
        participants: Set<String>,
        handleIDByPersonCentricID: [String: String] = [:]
    ) {
        self.rowID = rowID
        self.guid = guid
        self.displayName = displayName
        self.groupID = groupID
        self.lastMessageDate = lastMessageDate
        self.lastMessageRowID = lastMessageRowID
        self.lastReadMessageTimestamp = lastReadMessageTimestamp
        self.participants = participants
        self.handleIDByPersonCentricID = handleIDByPersonCentricID
    }
}

/// Two or more `chat` rows representing the same Apple Messages group conversation.
///
/// Identity (`canonicalGUID`) is anchored to the lowest `chat.ROWID` so it stays
/// stable across new messages and newly spawned sibling rows (`chat.ROWID` is
/// `AUTOINCREMENT`). Operations that talk to Messages.app target `activeGUID`,
/// the member with the newest message.
package struct GroupThreadCluster: Equatable, Sendable {
    package let canonicalRowID: Int
    package let canonicalGUID: String
    package let activeRowID: Int
    package let activeGUID: String
    package let displayName: String
    package let participants: Set<String>
    /// Cluster member row IDs ordered newest-first (active row first).
    package let memberRowIDs: [Int]
    /// Cluster member GUIDs ordered newest-first (active row first).
    package let memberGUIDs: [String]
    /// Maximum `last_read_message_timestamp` across all members.
    package let maxLastReadMessageTimestamp: Int
    /// Maps each `person_centric_id` to the active sibling's raw `handle.id` so
    /// messages and reactions across siblings share one consistent sender ID.
    package let canonicalHandleIDByPersonCentricID: [String: String]

    package var nonActiveMemberRowIDs: [Int] {
        memberRowIDs.filter { $0 != activeRowID }
    }

    package func canonicalHandleID(
        forPersonCentricID personCentricID: String?,
        fallbackHandleID: String?
    ) -> String? {
        if let personCentricID, !personCentricID.isEmpty,
           let canonical = canonicalHandleIDByPersonCentricID[personCentricID] {
            return canonical
        }
        return fallbackHandleID
    }
}

/// Immutable snapshot of multi-row group chat clusters in `chat.db`.
///
/// Single-row chats are omitted so unsplit groups and 1:1 DMs remain identity
/// passthroughs on their existing SQL paths.
package struct GroupThreadTopology: Equatable, Sendable {
    package static let empty = GroupThreadTopology(clusters: [])
    package static let minimumParticipantsForMerge = 2

    private struct IdentityKey: Hashable {
        let displayName: String
        let participants: Set<String>
    }

    package let clusters: [GroupThreadCluster]
    package let clusterByRowID: [Int: GroupThreadCluster]
    package let clusterByGUID: [String: GroupThreadCluster]
    package let nonActiveMemberRowIDs: [Int]
    package let absorbedToCanonicalGUID: [String: String]

    package var isEmpty: Bool {
        clusters.isEmpty
    }

    package init(clusters: [GroupThreadCluster]) {
        self.clusters = clusters
        var byRowID = [Int: GroupThreadCluster]()
        var byGUID = [String: GroupThreadCluster]()
        var hiddenRowIDs = [Int]()
        var aliases = [String: String]()

        for cluster in clusters {
            for rowID in cluster.memberRowIDs {
                byRowID[rowID] = cluster
                if rowID != cluster.activeRowID {
                    hiddenRowIDs.append(rowID)
                }
            }
            for guid in cluster.memberGUIDs {
                byGUID[guid] = cluster
                if guid != cluster.canonicalGUID {
                    aliases[guid] = cluster.canonicalGUID
                }
            }
        }

        clusterByRowID = byRowID
        clusterByGUID = byGUID
        nonActiveMemberRowIDs = hiddenRowIDs.sorted()
        absorbedToCanonicalGUID = aliases
    }

    /// Clusters active group rows using the same identity key Apple's
    /// `IMChatIdentifierUtilities` uses in `IMDChatRegistry`: exact
    /// `display_name` (empty when unnamed) plus the set of normalized
    /// participant identifiers, requiring at least two participants.
    package static func build(from rows: [GroupThreadRow]) -> GroupThreadTopology {
        var buckets = [IdentityKey: [GroupThreadRow]]()
        for row in rows where row.participants.count >= minimumParticipantsForMerge {
            let key = IdentityKey(displayName: row.displayName, participants: row.participants)
            buckets[key, default: []].append(row)
        }

        var clusters = [GroupThreadCluster]()
        for members in buckets.values where members.count > 1 {
            guard let canonical = members.min(by: { ($0.rowID, $0.guid) < ($1.rowID, $1.guid) }) else {
                continue
            }
            let sortedNewestFirst = members.sorted { lhs, rhs in
                (lhs.lastMessageDate, lhs.lastMessageRowID, lhs.rowID)
                    > (rhs.lastMessageDate, rhs.lastMessageRowID, rhs.rowID)
            }
            guard let active = sortedNewestFirst.first else { continue }

            var handleIDByPersonCentricID = [String: String]()
            // Prefer the active sibling's handle.id for each person_centric_id,
            // falling back to older siblings only if missing.
            for member in sortedNewestFirst {
                for (personCentricID, handleID) in member.handleIDByPersonCentricID where handleIDByPersonCentricID[personCentricID] == nil {
                    handleIDByPersonCentricID[personCentricID] = handleID
                }
            }

            let maxLastRead = sortedNewestFirst.map(\.lastReadMessageTimestamp).max() ?? 0
            clusters.append(GroupThreadCluster(
                canonicalRowID: canonical.rowID,
                canonicalGUID: canonical.guid,
                activeRowID: active.rowID,
                activeGUID: active.guid,
                displayName: active.displayName,
                participants: active.participants,
                memberRowIDs: sortedNewestFirst.map(\.rowID),
                memberGUIDs: sortedNewestFirst.map(\.guid),
                maxLastReadMessageTimestamp: maxLastRead,
                canonicalHandleIDByPersonCentricID: handleIDByPersonCentricID
            ))
        }

        clusters.sort { $0.canonicalRowID < $1.canonicalRowID }
        return GroupThreadTopology(clusters: clusters)
    }

    package func canonicalGUID(for guid: String) -> String {
        clusterByGUID[guid]?.canonicalGUID ?? guid
    }

    package func activeGUID(for guid: String) -> String {
        clusterByGUID[guid]?.activeGUID ?? guid
    }

    package func memberGUIDs(for guid: String) -> [String] {
        clusterByGUID[guid]?.memberGUIDs ?? [guid]
    }

    package func memberRowIDs(for rowID: Int) -> [Int] {
        clusterByRowID[rowID]?.memberRowIDs ?? [rowID]
    }

    package func isSameCluster(_ lhs: String, _ rhs: String) -> Bool {
        canonicalGUID(for: lhs) == canonicalGUID(for: rhs)
    }
}
