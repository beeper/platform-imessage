import AppKit
@testable import IMessage
import Testing

private let sampleFile = URL(fileURLWithPath: "/tmp/Test document.pdf")

/// A rich text view can expose a file as one object with no trailing newline.
/// Use AppKit's actual accessibility value and count, but no Messages account.
@Test @MainActor func attachmentPasteImportsGeneratedPDF() async throws {
    let page = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
    page.string = "Attachment test"
    let pdf = page.dataWithPDF(inside: page.bounds)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
    try pdf.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("original", forType: .string)
    let view = NSTextView()
    view.isRichText = true
    view.importsGraphics = true
    var pastes = 0, returns = 0, polls = 0
    try await AttachmentPaste.send(file, board: board, field: {
        if pastes > 0 {
            polls += 1
            // Leave the field empty for more than the old two-second timeout.
            if polls == 23 { try #require(view.readSelection(from: board)) }
        }
        return (view.accessibilityNumberOfCharacters(), AttachmentPaste.string(view.accessibilityValue()))
    }, paste: { pastes += 1 }, submit: { returns += 1 })

    let storage = try #require(view.textStorage)
    let index = (storage.string as NSString).range(of: "\u{fffc}").location
    try #require(index != NSNotFound)
    let attachment = try #require(storage.attribute(.attachment, at: index, effectiveRange: nil) as? NSTextAttachment)
    #expect(attachment.fileWrapper?.regularFileContents == pdf)
    #expect(pastes == 1 && returns == 1)
    #expect(board.string(forType: .string) == "original")
}

@Test func attachmentPasteWaitsForSingleFileWithoutRepeatingKeys() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("original", forType: .string)
    for value in ["\u{fffc}", "\u{fffc}\n", "\n\u{fffc}"] {
        var ticks = 0, pastes = 0, returns = 0
        try await AttachmentPaste.send(sampleFile, board: board, field: {
            // Simulate a three-second import and separately arriving AX count.
            if ticks < 30 { return (0, "") }
            let count = ticks == 30 ? 0 : value.utf16.count
            return (count, AttachmentPaste.string(NSAttributedString(string: value)))
        }, paste: {
            pastes += 1
            #expect(board.string(forType: .fileURL) == sampleFile.absoluteString)
        }, submit: { returns += 1 }, pause: { ticks += 1 })
        #expect(ticks == 32 && pastes == 1 && returns == 1)
        #expect(board.string(forType: .string) == "original")
    }
}

@Test func attachmentPasteRequiresAnActualMarkerAndEmptyDraft() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    #expect(AttachmentPaste.string(2) == nil)
    for value in ["ok", "\u{fffc}\u{fffc}", "a\u{fffc}", nil] {
        var pasted = false
        await #expect(throws: AttachmentPaste.Failure.self) {
            try await AttachmentPaste.send(sampleFile, board: board, field: { pasted ? (2, value) : (0, "") },
                paste: { pasted = true }, submit: { Issue.record("Submitted unverified content") }, pause: {})
        }
    }
    for initial: (Int, String?) in [(0, nil), (5, "draft")] {
        await #expect(throws: AttachmentPaste.Failure.occupied) {
            try await AttachmentPaste.send(sampleFile, board: board, field: { initial },
                paste: { Issue.record("Replaced a draft") }, submit: { Issue.record("Sent a draft") })
        }
    }
}

@Test func attachmentPasteDoesNotStartOverIfTheMarkerDisappears() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    var ticks = 0
    await #expect(throws: AttachmentPaste.Failure.changedField) {
        try await AttachmentPaste.send(sampleFile, board: board, field: {
            ticks == 1 ? (1, "\u{fffc}") : (0, "")
        }, paste: { ticks += 1 }, submit: { Issue.record("Unexpected Return") }, pause: { ticks += 1 })
    }
    #expect(ticks == 2)
}

@Test func attachmentPastePreservesNewClipboardContents() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("original", forType: .string)
    var pasted = false
    await #expect(throws: AttachmentPaste.Failure.clipboardChanged) {
        try await AttachmentPaste.send(sampleFile, board: board, field: { pasted ? (1, "\u{fffc}") : (0, "") },
            paste: { pasted = true }, submit: { Issue.record("Submitted after clipboard changed") }, pause: {
                board.clearContents()
                board.setString("new copy", forType: .string)
            })
    }
    #expect(board.string(forType: .string) == "new copy")
}

@Test func attachmentPasteStopsOnCancelOrChangedComposer() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("original", forType: .string)
    for cancel in [true, false] {
        var pasted = false, changed = false
        do {
            try await AttachmentPaste.send(sampleFile, board: board, field: {
                if changed { throw AttachmentPaste.Failure.changedField }
                return pasted ? (1, "\u{fffc}") : (0, "")
            }, paste: { pasted = true }, submit: { Issue.record("Unexpected Return") }, pause: {
                if cancel { throw CancellationError() }
                changed = true
            })
            Issue.record("Expected the paste to stop")
        } catch {
            #expect(cancel ? error is CancellationError : error as? AttachmentPaste.Failure == .changedField)
        }
        #expect(board.string(forType: .string) == "original")
    }
}
