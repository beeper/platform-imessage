import OSAKit
import IMessageCore

enum OSA {
    private static func run(_ source: String, language: OSALanguage? = .init(forName: "JavaScript")) throws {
        let script = OSAScript(source: source, language: language)
        var scriptError: NSDictionary?
        _ = script.executeAndReturnError(&scriptError)
        if let scriptError { throw ErrorMessage(String(describing: scriptError)) }
    }

    private static func chatIDs(for threadID: String) -> [String] {
        guard isTahoeOrUp, let (service, type, id) = splitThreadID(threadID), service != "any" else {
            return [threadID]
        }
        return [threadID, "any;\(type);\(id)"]
    }

    static func send(threadID: String, text: String) throws {
        try run("""
        const [txt, ...tids] = \(try jsonStringify([text] + chatIDs(for: threadID)))
        const Messages = Application('/System/Applications/Messages.app')
        let to
        for (const tid of tids) {
            try {
                to = Messages.chats.byId(tid)()
                break
            } catch (e) {
                if (!e || e.errorNumber !== -1728 || tid === tids[tids.length - 1]) throw e
            }
        }
        Messages.send(txt, { to })
        """)
    }

    static func send(threadID: String, filePath: String) throws {
        try run("""
        const [tid, fp] = \(try jsonStringify([threadID, filePath]))
        const Messages = Application('/System/Applications/Messages.app')
        const to = Messages.chats.byId(tid)()
        Messages.send(Path(fp), { to })
        """)
    }

    static func promptAutomationAccess() throws {
        try run("""
        tell application "Messages" to set a to accounts
        """, language: .init(forName: "AppleScript"))
    }
}
