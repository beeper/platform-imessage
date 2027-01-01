import AppKit
import ApplicationServices

/// English Messages on Tahoe. Only inspect the isolated app's controls, never
/// the conversation list or transcript. The caller owns this app's lifetime.
@available(macOS 26, *)
struct GroupEditor {
    private typealias Node = AXUIElement
    private let app: NSRunningApplication
    private let group: GroupSnapshot
    private let root: Node
    private let selection: () -> String?
    private let deadline = Date().addingTimeInterval(60)

    init(app: NSRunningApplication, group: GroupSnapshot, selection: @escaping () -> String?) {
        self.app = app
        self.group = group
        self.selection = selection
        root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1)
    }

    private func get(_ node: Node, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, attribute as CFString, &result) == .success else { return nil }
        return result
    }

    private func text(_ node: Node, _ key: String) -> String { get(node, key) as? String ?? "" }

    private func parent(_ node: Node) -> Node? {
        guard let value = get(node, "AXParent"), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! Node)
    }

    private func labels(_ node: Node) -> [String] {
        ["AXTitle", "AXDescription", "AXPlaceholderValue", "AXHelp"].map { text(node, $0).lowercased() }
    }

    private func nodes(in container: Node? = nil) throws -> [Node] {
        var queue = container.map { [$0] } ?? (get(root, "AXWindows") as? [Node] ?? [])
        var index = 0
        while index < queue.count {
            guard queue.count < 1500 else { throw GroupEditError("Unexpected Messages layout") }
            let node = queue[index]
            index += 1
            if ["TranscriptCollectionView", "CKConversationListCollectionView", "messageBodyField"]
                .contains(text(node, "AXIdentifier")) { continue }
            if ["AXOutline", "AXWebArea", "AXBrowser", "AXStaticText", "AXTextArea", "AXTextField"]
                .contains(text(node, "AXRole")) { continue }
            if container == nil && ["AXList", "AXTable"].contains(text(node, "AXRole")) { continue }
            queue += get(node, "AXChildren") as? [Node] ?? []
        }
        return queue
    }

    private func find(_ role: String, _ label: String? = nil, in scope: Node? = nil) throws -> [Node] {
        try nodes(in: scope).filter { node in
            text(node, "AXRole") == role && (label.map { labels(node).contains($0) } ?? true)
        }
    }

    private func one(_ matches: [Node], _ name: String) throws -> Node {
        guard matches.count == 1 else { throw GroupEditError("Missing or ambiguous Messages control: " + name) }
        return matches[0]
    }

    private func check() throws {
        try Task.checkCancellation()
        guard !app.isTerminated, Date() < deadline, group.matchesSelection(selection()),
              let windows = get(root, "AXWindows") as? [Node],
              windows.filter({ text($0, "AXTitle") == group.title }).count == 1 ||
                (group.title.isEmpty && windows.count == 1)
        else { throw GroupEditError("Cannot verify selected group") }
    }

    private func wait(_ milliseconds: UInt64 = 500) async throws {
        try await Task.sleep(nanoseconds: milliseconds * 1_000_000)
    }

    private func press(_ node: Node, action: String = "AXPress") async throws {
        try check()
        guard (action != "AXPress" || get(node, "AXEnabled") as? Bool == true),
              AXUIElementPerformAction(node, action as CFString) == .success
        else { throw GroupEditError("Messages refused a control action") }
        try await wait()
    }

    private func focused(_ node: Node, attribute: String = "AXFocusedUIElement") -> Bool {
        guard let current = get(root, attribute) else { return false }
        return CFEqual(current, node)
    }

    // On Tahoe setting AXValue alone does not update the editor's backing model.
    // Send physical keys to this PID only and verify what the layout produced.
    private func key(_ code: CGKeyCode, _ flags: CGEventFlags, in field: Node) async throws {
        try check()
        guard focused(field) else { throw GroupEditError("Input focus changed") }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            else { throw GroupEditError("Cannot create key event") }
            event.flags = flags
            event.postToPid(app.processIdentifier)
        }
        try await wait(140)
    }

    private func type(_ value: String, in field: Node, replacing: Bool = false) async throws {
        try check()
        guard focused(field) || AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        else { throw GroupEditError("Cannot focus input") }
        try await wait(300)
        if replacing && !text(field, "AXValue").isEmpty {
            try await key(0, .maskCommand, in: field)
            guard text(field, "AXSelectedText") == text(field, "AXValue") else {
                throw GroupEditError("Unable to select current group name")
            }
        } else if !text(field, "AXValue").isEmpty {
            throw GroupEditError("Expected an empty input")
        }
        var prefix = ""
        for character in value {
            let keys = "abcdefghijklmnopqrstuvwxyz0123456789 &+"
            let codes: [CGKeyCode] = [
                0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
                29, 18, 19, 20, 21, 23, 22, 26, 28, 25, 49, 26, 24
            ]
            guard let i = keys.firstIndex(of: Character(character.lowercased())) else {
                throw GroupEditError("Unsupported character")
            }
            let shifted = character.isUppercase || character == "&" || character == "+"
            try await key(codes[keys.distance(from: keys.startIndex, to: i)], shifted ? .maskShift : [], in: field)
            prefix.append(character)
            for _ in 0..<6 where text(field, "AXValue") != prefix { try await wait(100) }
            guard text(field, "AXValue") == prefix else { throw GroupEditError("Unexpected input or keyboard layout") }
        }
    }

    func perform(_ change: GroupChange, recheck: () async throws -> Void) async throws {
        for _ in 0..<20 {
            try await wait(250)
            if group.matchesSelection(selection()) { break }
        }
        try await wait(700)
        try check()
        guard try find("AXSheet").isEmpty else { throw GroupEditError("An existing sheet is open") }
        let header = try nodes().filter { node in
            if group.title.isEmpty { return text(node, "AXIdentifier") == "ConversationTitle" }
            return text(node, "AXRole") == "AXButton" && labels(node).contains(group.title.lowercased())
        }
        if try find("AXMenuButton", "edit").isEmpty {
            try await press(one(header, "group header"))
        }
        try await wait(600)
        let button: Node
        switch change {
        case .rename, .photo:
            button = try await editIdentity(change)
        case let .addMember(member):
            button = try await add(member)
        case let .removeMember(member):
            button = try await remove(member)
        case .leave, .previewLeave:
            button = try await leave(preview: change == .previewLeave)
        }
        try await recheck()
        try await press(button)
        if change == .previewLeave {
            try check()
            guard try find("AXSheet").isEmpty else { throw GroupEditError("Leave prompt still visible") }
        }
    }

    private func editIdentity(_ change: GroupChange) async throws -> Node {
        let menus = try find("AXMenuButton", "edit").filter {
            guard let p = parent($0) else { return false }
            return text(p, "AXRole") == "AXMenuButton"
        }
        try await press(one(menus, "Edit"))
        let items = try find("AXMenuItem").filter {
            let title = text($0, "AXTitle").lowercased()
            return title.contains("edit") && title.contains("name") && title.contains("photo")
        }
        try await press(one(items, "Edit Name and Photo"))
        let sheet = try one(find("AXSheet"), "identity sheet")
        guard try nodes(in: sheet).contains(where: { text($0, "AXIdentifier") == "CNVisualIdentityPickerView" })
        else { throw GroupEditError("Unexpected group editor") }
        let name = try one(find("AXTextField", in: sheet), "group name")
        guard text(name, "AXValue") == group.title else { throw GroupEditError("Group name changed") }
        switch change {
        case let .rename(title):
            try await type(title, in: name, replacing: true)
            try await key(48, [], in: name)
            try await wait()
            guard text(name, "AXValue") == title else { throw GroupEditError("Name was rejected") }
        case let .photo(emoji, search, background):
            let options = try find("AXButton", in: sheet).filter {
                let label = text($0, "AXDescription").lowercased()
                return label.contains("add") && label.contains("emoji")
            }
            guard let option = options.first else { throw GroupEditError("Missing emoji picker") }
            try await press(option)
            let picker = try one(find("AXPopover"), "emoji picker")
            let field = try one(find("AXTextField", in: picker), "emoji search")
            try await type(search, in: field)
            try await wait(850)
            let results = try one(find("AXTable", in: picker), "emoji results")
            let hit = try one(find("AXUnknown", emoji, in: results), "exact emoji")
            try await press(hit)
            if try find("AXPopover").count == 1, labels(hit).contains(emoji), text(field, "AXValue") == search {
                // Some pickers first highlight the symbol, then accept it.
                try await press(hit)
            }
            guard try find("AXPopover").isEmpty else { throw GroupEditError("Emoji picker still visible") }
            let symbol = try one(find("AXTextArea", in: sheet), "symbol")
            let colors = try find("AXButton", in: sheet).filter {
                let label = text($0, "AXDescription").lowercased()
                return label.hasPrefix(emoji) && label.hasSuffix(background.rawValue + " background") &&
                    !label.contains("gray")
            }
            guard let color = colors.first, text(symbol, "AXValue") == emoji else {
                throw GroupEditError("Emoji or background unavailable")
            }
            if get(color, "AXSelected") as? Bool != true { try await press(color) }
            guard get(color, "AXSelected") as? Bool == true,
                  text(symbol, "AXValue") == emoji, text(name, "AXValue") == group.title
            else { throw GroupEditError("Group image selection changed") }
        default: throw GroupEditError("Expected a group identity change")
        }
        return try one(find("AXButton", "done", in: sheet), "Done")
    }

    private func memberButton() throws -> Node {
        let buttons = try find("AXButton", "add").filter {
            guard let p = parent($0) else { return false }
            return text(p, "AXIdentifier") != "MessageEntryView"
        }
        return try one(buttons, "Add member")
    }

    private func matches(_ node: Node, member: String) -> Bool {
        (labels(node) + [text(node, "AXValue"), text(node, "AXIdentifier")]).contains { label in
            let digits = label.filter(\.isNumber)
            return digits == member.dropFirst() || digits == member.dropFirst(2)
        }
    }

    private func add(_ member: String) async throws -> Node {
        try await press(memberButton())
        let sheet = try one(find("AXSheet"), "recipient sheet")
        let field = try one(find("AXTextField", "to:", in: sheet), "To")
        try await type(member, in: field)
        try await wait(700)
        let candidates = try find("AXButton", in: sheet).filter { matches($0, member: member) }
        try await press(one(candidates, "recipient suggestion"))
        let token = try one(find("AXPopUpButton", in: sheet), "recipient token")
        guard matches(token, member: member), focused(sheet, attribute: "AXFocusedWindow")
        else { throw GroupEditError("Recipient or sheet changed") }
        return try one(find("AXButton", "add", in: sheet), "Add")
    }

    private func remove(_ member: String) async throws -> Node {
        let buttons = try find("AXButton").filter {
            let label = (labels($0) + [text($0, "AXIdentifier").lowercased()]).joined(separator: " ")
            return label.contains("view") && label.contains("group")
        }
        guard buttons.count == group.members.count else { throw GroupEditError("Unexpected member list") }
        // UI order need not match the database. Inspect the menu before choosing Remove.
        for button in buttons {
            try await press(button, action: "AXShowMenu")
            let menu = try one(find("AXMenu"), "member menu")
            let items = try find("AXMenuItem", in: menu)
            let hits = items.filter { matches($0, member: member) }
            if hits.isEmpty {
                try await press(menu, action: "AXCancel")
                guard try find("AXMenu").isEmpty else { throw GroupEditError("Member menu still open") }
                continue
            }
            _ = try one(hits, "exact member")
            let options = items.filter {
                let title = text($0, "AXTitle").lowercased()
                return title.hasPrefix("remove") && title.contains("from") && title.contains("group") &&
                    !title.contains("delete")
            }
            try await press(one(options, "Remove from Group"))
            let sheet = try one(find("AXSheet"), "removal sheet")
            let prompt = try find("AXStaticText", in: sheet).map { text($0, "AXValue").lowercased() }
            guard prompt.contains(where: { $0.hasPrefix("remove ") && $0.contains("conversation") && !$0.contains("delete") }),
                  try find("AXButton", in: sheet).count == 2,
                  try find("AXButton", "cancel", in: sheet).count == 1
            else { throw GroupEditError("Unexpected removal prompt") }
            return try one(find("AXButton", "remove", in: sheet), "Remove")
        }
        throw GroupEditError("Member number not exposed by Messages")
    }

    private func leave(preview: Bool) async throws -> Node {
        var ancestor = try memberButton()
        for _ in 0..<8 {
            var names: CFArray?
            AXUIElementCopyActionNames(ancestor, &names)
            if (names as? [String])?.contains("AXScrollDownByPage") == true {
                try await press(ancestor, action: "AXScrollDownByPage")
                break
            }
            guard let next = parent(ancestor) else { break }
            ancestor = next
        }
        try await press(one(find("AXButton", "leave this conversation"), "Leave this conversation"))
        let prompt = try one(find("AXSheet"), "departure prompt")
        let cancel = try one(find("AXButton", "cancel", in: prompt), "Cancel")
        let buttons = try find("AXButton", in: prompt)
        guard buttons.contains(where: { labels($0).contains(where: { $0.contains("leave") }) })
        else { throw GroupEditError("Unknown departure prompt") }
        if preview { return cancel }
        // Never choose combined actions such as Leave and Delete.
        return try one(buttons.filter {
            let title = text($0, "AXTitle").lowercased()
            return title == "leave" || title == "leave this conversation"
        }, "Leave")
    }
}
