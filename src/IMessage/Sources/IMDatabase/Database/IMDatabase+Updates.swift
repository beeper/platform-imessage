import Foundation
import Logging

private let log = Logger(label: "imdb.updates")

// One range search per cursor component: a single OR predicate makes SQLite
// scan the whole message table instead of using the indexes.
private func updatedMessagesSinceQuery(hasDateEdited: Bool) -> String {
    """
    SELECT
        m.ROWID,
        m.date_read,
        \(hasDateEdited ? "m.date_edited" : "NULL"),
        c.guid
    FROM
        message m
    LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
    LEFT JOIN chat c ON cmj.chat_id = c.ROWID
    WHERE
        m.ROWID IN (
            SELECT ROWID FROM message WHERE ROWID > ?
            UNION ALL
            SELECT ROWID FROM message WHERE date_read > ?
            \(hasDateEdited ? "UNION ALL SELECT ROWID FROM message WHERE date_edited > ?" : "")
        )
    ORDER BY
        m.ROWID ASC
    """
}

package struct UpdatedMessageChange {
    package let rowID: Int
    package let chatGUID: String
    package let isNew: Bool
    package let wasRead: Bool
    package let wasEdited: Bool
    /// A late-hydration update (link preview, attachment load or send status
    /// change surfacing after the row was first emitted). Consumers treat it
    /// identically to an edit: it forces a full repatch rather than a
    /// read-receipt patch.
    package let isHydrationUpdate: Bool

    package init(
        rowID: Int,
        chatGUID: String,
        isNew: Bool,
        wasRead: Bool,
        wasEdited: Bool,
        isHydrationUpdate: Bool = false
    ) {
        self.rowID = rowID
        self.chatGUID = chatGUID
        self.isNew = isNew
        self.wasRead = wasRead
        self.wasEdited = wasEdited
        self.isHydrationUpdate = isHydrationUpdate
    }

    package func merging(_ other: UpdatedMessageChange) -> UpdatedMessageChange {
        UpdatedMessageChange(
            rowID: rowID,
            chatGUID: chatGUID,
            isNew: isNew || other.isNew,
            wasRead: wasRead || other.wasRead,
            wasEdited: wasEdited || other.wasEdited,
            isHydrationUpdate: isHydrationUpdate || other.isHydrationUpdate
        )
    }
}

package struct UpdatedMessagesQueryResult {
    package let updatedMessages: [UpdatedMessageChange]
    package let unresolvedNewMessageRowIDs: [Int]
    package let nextCursor: MessageUpdatesCursor

    package init(
        updatedMessages: [UpdatedMessageChange],
        unresolvedNewMessageRowIDs: [Int] = [],
        nextCursor: MessageUpdatesCursor
    ) {
        self.updatedMessages = updatedMessages
        self.unresolvedNewMessageRowIDs = unresolvedNewMessageRowIDs
        self.nextCursor = nextCursor
    }
}

extension IMDatabase {
    package
    func messages(since cursor: MessageUpdatesCursor) throws -> UpdatedMessagesQueryResult {
        let hasDateEdited = try tableColumns("message").contains("date_edited")
        let statement = try cachedStatement(forEscapedSQL: updatedMessagesSinceQuery(hasDateEdited: hasDateEdited))

        try statement.reset()
        if hasDateEdited {
            try statement.bind(
                cursor.lastRowID,
                cursor.lastDateReadNanoseconds,
                cursor.lastDateEditedNanoseconds
            )
        } else {
            try statement.bind(cursor.lastRowID, cursor.lastDateReadNanoseconds)
        }

        var nextLastRowID = cursor.lastRowID
        var nextLastDateReadNanoseconds = cursor.lastDateReadNanoseconds
        var nextLastDateEditedNanoseconds = cursor.lastDateEditedNanoseconds

        let rows = try statement.mapRowsUntilDone { row in
            let messageRowID = try row[0].expect(Int.self)
            let isNew = messageRowID > cursor.lastRowID
            if isNew {
                nextLastRowID = max(messageRowID, nextLastRowID)
            }

            var wasRead = false
            var wasEdited = false

            if let dateReadNanoseconds = try row[1].imCoreDateNanoseconds() {
                wasRead = dateReadNanoseconds > cursor.lastDateReadNanoseconds
                if wasRead {
                    nextLastDateReadNanoseconds = max(dateReadNanoseconds, nextLastDateReadNanoseconds)
                }
            }

            if let dateEditedNanoseconds = try row[2].imCoreDateNanoseconds() {
                wasEdited = dateEditedNanoseconds > cursor.lastDateEditedNanoseconds
                if wasEdited {
                    nextLastDateEditedNanoseconds = max(dateEditedNanoseconds, nextLastDateEditedNanoseconds)
                }
            }

            return (
                rowID: messageRowID,
                chatGUID: try row[3].optional(String.self),
                isNew: isNew,
                wasRead: wasRead,
                wasEdited: wasEdited
            )
        }

        let topology = try groupThreadTopology()
        var updatedMessages: [UpdatedMessageChange] = []
        var unresolvedNewMessageRowIDs: [Int] = []
        var seenClusteredRowIDs = Set<Int>()
        var timesWarnedAboutOrphanedMessage = 0
        updatedMessages.reserveCapacity(rows.count)
        for row in rows {
            guard let rawGUID = row.chatGUID else {
                // For whatever reason it's possible for messages to not be
                // joinable with chats. Right now I have one of these for a SMS
                // TOTP verification code, which might've been automatically
                // deleted in a weird way due to the autofill feature.
                //
                // New message rows can also briefly appear before their
                // chat_message_join row is visible to our connection. Return
                // those row IDs separately so EventWatcher can retry only on
                // later filesystem-change ticks.
                if row.isNew {
                    unresolvedNewMessageRowIDs.append(row.rowID)
                    continue
                }

                // Existing rows without a chat join are orphaned. Skip them so
                // the event watcher can keep moving.
                //
                // In case there are tons of orphaned messages, don't spam the
                // logs with this message.
                if timesWarnedAboutOrphanedMessage < 10 {
                    log.error("couldn't join message \(row.rowID) to chat, dropping")
                    timesWarnedAboutOrphanedMessage += 1
                }
                continue
            }

            let guid: String
            if let cluster = topology.clusterByGUID[rawGUID] {
                guard seenClusteredRowIDs.insert(row.rowID).inserted else { continue }
                guid = cluster.canonicalGUID
            } else {
                guid = rawGUID
            }

            updatedMessages.append(UpdatedMessageChange(
                rowID: row.rowID,
                chatGUID: guid,
                isNew: row.isNew,
                wasRead: row.wasRead,
                wasEdited: row.wasEdited
            ))
        }

        return UpdatedMessagesQueryResult(
            updatedMessages: updatedMessages,
            unresolvedNewMessageRowIDs: unresolvedNewMessageRowIDs,
            nextCursor: MessageUpdatesCursor(
                lastRowID: nextLastRowID,
                lastDateReadNanoseconds: nextLastDateReadNanoseconds,
                lastDateEditedNanoseconds: nextLastDateEditedNanoseconds
            )
        )
    }
}
