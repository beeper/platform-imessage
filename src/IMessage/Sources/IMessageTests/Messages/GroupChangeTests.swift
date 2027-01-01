import Testing
@testable import IMessage

struct GroupChangeTests {
    private let group = GroupSnapshot(
        guid: "any;+;chat123", groupID: "group", sender: "+12025550100",
        title: "Trip", members: ["+12025550101", "+12025550102", "+12025550103"],
        photoID: "old", departed: false
    )
    private let image = GroupChange.photo(emoji: "🧪", search: "test tube", background: .green)

    @Test func selectionUsesTheFullIdentifier() {
        #expect(group.matchesSelection("any;+;chat123"))
        #expect(group.matchesSelection("pinned-any;+;chat123"))
        #expect(!group.matchesSelection(nil))
        #expect(!group.matchesSelection("any;+;chat1234"))
        #expect(!group.matchesSelection("SMS;+;chat123"))
        #expect(!group.matchesSelection("Trip"))
    }

    @Test func rejectsDirectAndNonIMessageTargets() {
        for guid in ["any;-;chat123", "SMS;+;chat123", "RCS;+;chat123", "any;+;chat"] {
            let target = GroupSnapshot(
                guid: guid, groupID: group.groupID, sender: group.sender, title: group.title,
                members: group.members, photoID: nil, departed: false
            )
            #expect(throws: GroupEditError.self) { try target.validate(.rename("New")) }
        }
    }

    @Test func renameRequiresTheNewTitleAndSameGroup() throws {
        let change = GroupChange.rename("Ski Weekend")
        try group.validate(change)
        var after = group
        #expect(!group.confirms(change, after: after))
        after.title = "Ski Weekend"
        #expect(group.confirms(change, after: after))
        after.members.remove("+12025550101")
        #expect(!group.confirms(change, after: after))
        #expect(throws: GroupEditError.self) { try group.validate(.rename("Trip")) }
        #expect(throws: GroupEditError.self) { try group.validate(.rename("New\nName")) }
    }

    @Test func addAndRemoveVerifyEveryMember() throws {
        let number = "+12025550103"
        let add = GroupChange.addMember(number)
        let remove = GroupChange.removeMember(number)
        var smaller = group
        smaller.members.remove(number)
        try group.validate(remove)
        try smaller.validate(add)
        #expect(group.confirms(remove, after: smaller))
        #expect(smaller.confirms(add, after: group))
        var wrong = group
        wrong.members.remove("+12025550101")
        #expect(!group.confirms(remove, after: wrong))
        wrong.members.insert("+12025550104")
        #expect(!smaller.confirms(add, after: wrong))
        #expect(throws: GroupEditError.self) { try group.validate(add) }
        #expect(throws: GroupEditError.self) { try smaller.validate(.removeMember("+12025550102")) }
        #expect(throws: GroupEditError.self) { try group.validate(.addMember(group.sender)) }
        #expect(throws: GroupEditError.self) { try group.validate(.removeMember("+12025550105")) }
    }

    @Test func photoRequiresOneEmojiAndANewImageID() throws {
        try group.validate(image)
        #expect(!group.confirms(image, after: group))
        var after = group
        after.photoID = nil
        #expect(!group.confirms(image, after: after))
        after.photoID = "new"
        #expect(group.confirms(image, after: after))
        after.title = "Different"
        #expect(!group.confirms(image, after: after))
        for bad in ["", "1", "hello", "🧪🧪"] {
            #expect(throws: GroupEditError.self) {
                try group.validate(.photo(emoji: bad, search: "test", background: .red))
            }
        }
    }

    @Test func previewAndDepartureAreDistinct() throws {
        try group.validate(.leave)
        #expect(group.confirms(.previewLeave, after: group))
        #expect(!group.confirms(.leave, after: group))
        var departed = group
        departed.departed = true
        #expect(!group.confirms(.previewLeave, after: departed))
        #expect(group.confirms(.leave, after: departed))
        #expect(throws: GroupEditError.self) { try departed.validate(.rename("New")) }
        var small = group
        small.members.remove("+12025550103")
        #expect(throws: GroupEditError.self) { try small.validate(.leave) }
    }

    @Test func targetMustRemainTheSame() {
        for key in [\GroupSnapshot.guid, \.groupID, \.sender] {
            // Build a distinct identity even if the requested title matches.
            let other = GroupSnapshot(
                guid: key == \.guid ? "any;+;chat999" : group.guid,
                groupID: key == \.groupID ? "other" : group.groupID,
                sender: key == \.sender ? "+12025550107" : group.sender,
                title: "Weekend", members: group.members, photoID: group.photoID, departed: false
            )
            #expect(!group.confirms(.rename("Weekend"), after: other))
        }
    }

    @Test func concurrentChangeBlocksSubmission() async {
        var submissions = 0
        var updated = group
        updated.title = "Changed"
        await #expect(throws: GroupEditError.self) {
            try await group.apply(.rename("New"), read: { updated }) { submissions += 1 }
        }
        #expect(submissions == 0)
    }

    @Test func onlyReadsAreRetried() async throws {
        var submissions = 0
        var reads = 0
        try await group.apply(.rename("Weekend"), read: {
            reads += 1
            var result = group
            if reads > 2 { result.title = "Weekend" }
            return result
        }) { submissions += 1 }
        #expect(submissions == 1)
        #expect(reads == 3)
    }

    @Test func uncertainSubmissionIsNeverRepeated() async {
        var submissions = 0
        await #expect(throws: GroupEditError.self) {
            try await group.apply(.leave, read: { group }) {
                submissions += 1
                throw GroupEditError("Unexpected prompt")
            }
        }
        #expect(submissions == 1)
    }
}
