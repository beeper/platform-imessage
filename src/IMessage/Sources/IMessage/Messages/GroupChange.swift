import Foundation

/// One explicit edit to an existing iMessage group. The photo uses the native
/// Messages emoji picker. The search term depends on the system language.
public enum GroupChange: Sendable, Equatable {
    public enum Background: String, Sendable, CaseIterable {
        case green, pink, purple, red, orange, cyan
    }

    case rename(String)
    case addMember(String)
    case removeMember(String)
    case photo(emoji: String, search: String, background: Background)
    case previewLeave
    case leave
}

struct GroupEditError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The handle list in chat_handle_join excludes the local sender.
struct GroupSnapshot: Equatable, Sendable {
    let guid: String
    let groupID: String
    let sender: String
    var title: String
    var members: Set<String>
    var photoID: String?
    var departed: Bool

    func matchesSelection(_ selected: String?) -> Bool {
        guard let selected else { return false }
        return selected == guid || selected.hasSuffix("-" + guid)
    }

    func validate(_ change: GroupChange) throws {
        guard !departed, !groupID.isEmpty, !sender.isEmpty, !guid.contains(where: \.isNewline),
              guid.range(of: #"^(any|iMessage);\+;chat[0-9]+$"#, options: .regularExpression) != nil,
              members.count >= 2, !members.contains(sender), !members.contains("")
        else { throw GroupEditError("Expected a writable iMessage group") }

        switch change {
        case let .rename(name):
            guard name != title, !name.trimmingCharacters(in: .whitespaces).isEmpty,
                  name.range(of: #"^[A-Za-z0-9 &]{1,50}$"#, options: .regularExpression) != nil,
                  !name.contains(where: \.isNewline)
            else { throw GroupEditError("Use a new name with 1–50 letters, digits, spaces or &") }
        case let .addMember(member), let .removeMember(member):
            guard member != sender, member.count == 12, member.hasPrefix("+1"),
                  member.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber })
            else { throw GroupEditError("Expected another participant's +1 phone number") }
            if case .addMember = change {
                guard !members.contains(member) else { throw GroupEditError("Already a member") }
            } else {
                guard members.count >= 3, members.contains(member) else {
                    throw GroupEditError("Removal requires a current member and at least four participants")
                }
            }
        case let .photo(emoji, search, _):
            guard emoji.count == 1, emoji.unicodeScalars.contains(where: { $0.properties.isEmoji && $0.value > 127 }),
                  !search.trimmingCharacters(in: .whitespaces).isEmpty, search.count <= 32,
                  search.allSatisfy({ $0 == " " || ($0.isASCII && $0.isLowercase) })
            else { throw GroupEditError("Expected one emoji and a lowercase English search term") }
        case .previewLeave, .leave:
            guard members.count >= 3 else { throw GroupEditError("Leaving requires at least four participants") }
        }
    }

    /// A matching name or participant count alone cannot establish success.
    func confirms(_ change: GroupChange, after: Self) -> Bool {
        guard guid == after.guid, groupID == after.groupID, sender == after.sender else { return false }
        var expected = self
        switch change {
        case let .rename(name): expected.title = name
        case let .addMember(member): expected.members.insert(member)
        case let .removeMember(member): expected.members.remove(member)
        case .photo:
            guard let photo = after.photoID, !photo.isEmpty, photo != photoID else { return false }
            expected.photoID = photo
        case .previewLeave: break
        case .leave: return !departed && after.departed
        }
        return expected == after
    }

    /// Only repeat the read. A failed or cancelled submit can have taken effect.
    func apply(
        _ change: GroupChange,
        read: () async throws -> Self,
        submit: () async throws -> Void
    ) async throws {
        try validate(change)
        guard try await read() == self else { throw GroupEditError("Group changed before submission") }
        try Task.checkCancellation()
        try await submit()
        for attempt in 0..<32 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 300_000_000) }
            if confirms(change, after: try await read()) { return }
        }
        throw GroupEditError("Group change unconfirmed. Inspect Messages before retrying.")
    }
}
