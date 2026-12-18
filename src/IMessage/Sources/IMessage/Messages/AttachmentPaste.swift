import AppKit

/// Paste once and poll only the original composer while Messages imports
/// the file. An unchanged character count alone could be ordinary text.
enum AttachmentPaste {
    enum Failure: Error { case occupied, changedField, clipboardChanged, timedOut }

    static func string(_ value: Any?) -> String? {
        (value as? NSAttributedString)?.string ?? (value as? String)
    }

    static func send(
        _ file: URL, board: NSPasteboard,
        field: () async throws -> (count: Int, text: String?),
        paste: () throws -> Void, submit: () throws -> Void,
        pause: () async throws -> Void = { try await Task.sleep(nanoseconds: 100_000_000) }
    ) async throws {
        try Task.checkCancellation()
        let before = board.changeCount
        let backup = board.backup()
        guard before == board.changeCount else { throw Failure.clipboardChanged }
        let ownership = board.prepareForNewContents(with: .currentHostOnly)
        defer {
            // Do not overwrite a newer copy by the user.
            if board.changeCount == ownership {
                board.prepareForNewContents(with: .currentHostOnly)
                if let backup { board.writeObjects(backup) }
            }
        }
        guard board.changeCount == ownership, board.writeObjects([file as NSURL]) else {
            throw Failure.clipboardChanged
        }
        func sample() async throws -> (count: Int, text: String?) {
            let result = try await field()
            guard let items = board.pasteboardItems, items.count == 1,
                  items[0].string(forType: .fileURL) == file.absoluteString, board.changeCount == ownership
            else { throw Failure.clipboardChanged }
            try Task.checkCancellation()
            return result
        }
        let initial = try await sample()
        guard initial.count == 0, initial.text == "" else { throw Failure.occupied }
        try paste()
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        var previous: String?
        for _ in 0..<100 {
            let (count, value) = try await sample()
            guard ProcessInfo.processInfo.systemUptime <= deadline else { break }
            if let value, !value.isEmpty {
                guard ["\u{fffc}", "\u{fffc}\n", "\n\u{fffc}"].contains(value) else {
                    throw Failure.changedField
                }
                // AX value and count can change on different ticks.
                if count == value.utf16.count, previous == value {
                    try submit()
                    return
                }
                previous = count == value.utf16.count ? value : nil
            } else if previous != nil {
                throw Failure.changedField
            }
            try await pause()
        }
        throw Failure.timedOut
    }
}
