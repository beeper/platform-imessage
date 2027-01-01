import AppKit
import Foundation
import IMDatabase

extension PlatformAPI {
    /// Apply one user-requested change through Messages and verify it in the local database.
    public func changeGroup(threadID: String, change: GroupChange) async throws {
        guard #available(macOS 26, *) else { throw GroupEditError("Group editing requires macOS Tahoe") }
        let before = try await groupSnapshot(threadID)
        try before.validate(change)

        // Keep the target check, UI operation and readback on the same automation lane.
        try await Self.runOnMessagesControllerLane {
            guard !self.hasBeenDisposed.read() else { throw GroupEditError("PlatformAPI has been disposed") }
            try await before.apply(change, read: { try await self.groupSnapshot(before.guid) }) {
                // Use a new instance so a draft, popover or modal in a user's window
                // cannot become the target. Only terminate the instance we launched.
                let app = try await MessagesInstanceTarget.launchSecondaryInstance(activating: true)
                defer { app.terminate() }
                try MessagesInstanceTarget.sendDeepLink(MessagesDeepLink.compose.url(), to: app)
                try await Task.sleep(nanoseconds: 1_200_000_000)
                let link = try MessagesDeepLink(existingThreadID: before.guid)
                try MessagesInstanceTarget.sendDeepLink(link.url(), to: app)
                let editor = GroupEditor(app: app, group: before, selection: Defaults.lastSelectedItemIdentifier)
                try await editor.perform(change) {
                    guard try await self.groupSnapshot(before.guid) == before else {
                        throw GroupEditError("Group changed while the editor was open")
                    }
                }
            }
        }
    }

    private func groupSnapshot(_ threadID: String) async throws -> GroupSnapshot {
        try await runDBQuery { db, _, _ in
            let guid = try Self.originalThreadID(db: db, threadID)
            guard let chat = try db.mappedThreadRow(guid: guid),
                  chat.roomName?.isEmpty == false, chat.serviceName == "iMessage",
                  let groupID = chat.groupID, let sender = chat.lastAddressedHandle
            else { throw GroupEditError("Expected an existing iMessage group") }

            let latest = try db.mappedLatestMessageRows(chatRowIDs: [chat.rowID])[guid]?.service
            guard latest == nil || latest == "iMessage" else { throw GroupEditError("Mixed-service group") }
            let rows = try db.mappedThreadParticipantRows(chatRowIDs: [chat.rowID])[chat.rowID] ?? []
            let members = Set(rows.compactMap(\.participantID))
            guard members.count == rows.count else { throw GroupEditError("Ambiguous group membership") }

            var photoID: String?
            if let data = chat.properties {
                let properties = try PropertyListSerialization.propertyList(from: data, format: nil)
                photoID = (properties as? [String: Any])?["groupPhotoGuid"] as? String
            }
            return GroupSnapshot(
                guid: guid, groupID: groupID, sender: sender, title: chat.displayName ?? "",
                members: members, photoID: photoID, departed: chat.state == 0 && chat.properties != nil
            )
        }
    }
}
