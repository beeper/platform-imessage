import Foundation
@testable import IMDatabase
import Testing

@Test private func closestSelectablePartOffsetIsRelativeToTarget() throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let attributed = NSMutableAttributedString(string: "")
    for (index, text) in ["hello", "😀", "world"].enumerated() {
        attributed.append(NSAttributedString(string: text, attributes: [
            .imPart: NSNumber(value: index),
        ]))
    }
    try fixture.insertMessage(rowID: 1, text: attributed.string, attributedBody: NSArchiver.archivedData(withRootObject: attributed))
    try fixture.insertChatJoin(messageRowID: 1)

    let db = fixture.imDatabase
    let (message, chatGUID) = try #require(try db.message(with: GUID("message-1")))
    try #require(message.parts.count == 3)
    let closest = try #require(try db.findClosestSelectablePart(from: message.parts[1], parentMessage: message, in: chatGUID))
    #expect(closest.closestSelectable.index.rawValue == 0)
    #expect(closest.offsetFromTarget == -1)
}
