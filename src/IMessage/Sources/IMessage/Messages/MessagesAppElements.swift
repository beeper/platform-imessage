import AppKit
import AccessibilityControl
import EmojiSPI
import IMessageCore
import Logging
import WindowControl

private let log = Logger(imessageLabel: "app-elements")

private struct CharacterPickerPopover {
    static let expectedSize = CGSize(width: 346, height: 470)
    static let searchFieldTopInset: CGFloat = 38
    static let windowWidthRange: ClosedRange<CGFloat> = 300...420
    static let windowHeightRange: ClosedRange<CGFloat> = 350...560

    let app: Accessibility.Element
    let ownerPID: pid_t

    func detachedPopover() throws -> Accessibility.Element? {
        try windowCandidates().lazy.compactMap(popover(forWindow:)).first
    }

    func focusedSearchField() -> Accessibility.Element? {
        focusedSearchFieldAndPopover()?.searchField
    }

    func focusedPopover() -> Accessibility.Element? {
        focusedSearchFieldAndPopover()?.popover
    }

    private func focusedSearchFieldAndPopover() -> (searchField: Accessibility.Element, popover: Accessibility.Element)? {
        guard let focused = try? app.focusedElement(),
              Self.isSearchTextField(focused),
              let popover = try? focused.parent(),
              Self.isPopover(popover)
        else { return nil }
        return (focused, popover)
    }

    func describeForFailure() -> String {
        let windows = (try? Window.listDescriptions(.all, excludeDesktopElements: true)) ?? []
        let describe = { (window: Window.Description) -> String in
            let b = window.bounds
            return "\(window.window.raw) \(window.ownerName ?? "?") layer=\(window.layer) \(Int(b.width))x\(Int(b.height))@\(Int(b.minX)),\(Int(b.minY)) onscreen=\(window.isOnscreen.map { "\($0)" } ?? "?") alpha=\(window.alpha)"
        }
        let owned = windows.filter { $0.owner == ownerPID }.map(describe)
        let pickerSized = windows.filter {
            $0.owner != ownerPID && (250...500).contains($0.bounds.width) && (250...650).contains($0.bounds.height)
        }.map(describe)
        let focused: String
        if let element = try? app.focusedElement() {
            let parentRole = (try? element.parent()).flatMap { try? $0.role() } ?? "?"
            focused = "\((try? element.role()) ?? "?")/\((try? element.subrole()) ?? "?") \"\((try? element.roleDescription()) ?? "?")\" parent=\(parentRole) frame=\((try? element.frame()).map { "\($0)" } ?? "?")"
        } else {
            focused = "none"
        }
        return "Messages windows=[\(owned.joined(separator: ", "))] other picker-sized windows=[\(pickerSized.joined(separator: ", "))] focused=\(focused)"
    }

    func searchField(in popover: Accessibility.Element) -> Accessibility.Element? {
        if let childrenInNavigationOrder = try? popover.childrenInNavigationOrder(),
           let searchField = childrenInNavigationOrder.first(where: Self.isSearchTextField) {
            return searchField
        }

        if let searchField = try? popover.children().first(where: Self.isSearchTextField) {
            return searchField
        }

        return popover.recursiveChildren().lazy.first(where: Self.isSearchTextField)
    }

    static func isPopover(_ element: Accessibility.Element) -> Bool {
        let (role, roleDescription) = (try? element.fetchOptional(\.role, \.roleDescription)) ?? (nil, nil)
        return role == Accessibility.Role.popover || roleDescription == "popover"
    }

    private func popover(forWindow window: Window.Description) -> Accessibility.Element? {
        let searchPoint = CGPoint(x: window.bounds.midX, y: window.bounds.minY + Self.searchFieldTopInset)
        guard let hit = app.elementAtScreenPoint(searchPoint),
              Self.isSearchTextField(hit),
              let popover = try? hit.parent(),
              Self.isPopover(popover)
        else { return nil }

        return popover
    }

    private func windowCandidates() throws -> [Window.Description] {
        try Window.listDescriptions(.all, excludeDesktopElements: true)
            .filter(isCandidateWindow)
            .sorted { score($0) < score($1) }
    }

    private func isCandidateWindow(_ description: Window.Description) -> Bool {
        description.owner == ownerPID &&
            description.isOnscreen == true &&
            description.alpha > 0 &&
            Self.windowWidthRange.contains(description.bounds.width) &&
            Self.windowHeightRange.contains(description.bounds.height)
    }

    private func score(_ description: Window.Description) -> CGFloat {
        abs(description.bounds.width - Self.expectedSize.width) +
            abs(description.bounds.height - Self.expectedSize.height)
    }

    private static func isSearchTextField(_ element: Accessibility.Element) -> Bool {
        let (subrole, roleDescription) = (try? element.fetchOptional(\.subrole, \.roleDescription)) ?? (nil, nil)
        return subrole == Accessibility.Subrole.searchField || roleDescription == "search text field"
    }
}

struct ElementSearchError: Error, CustomStringConvertible {
    /// What was being searched for
    let name: String
    /// All errors encountered during the search
    let underlyingErrors: [Error]
    /// Identifier for finding the AX tree dump in the log file, if one was produced
    let dumpID: String?

    var description: String {
        var desc = "\(name) not found"
        if !underlyingErrors.isEmpty {
            desc += " — underlying: " + underlyingErrors.map(String.init(describing:)).joined(separator: "; ")
        }
        if let dumpID {
            desc += " (AX dump ID: \(dumpID))"
        }
        return desc
    }
}

/// MessagesAppElements contains all the fetching code (with retry) for `Accessibility.Element`s that MessagesController uses
/// aim to reduce side effects (like calling actions) here
final class MessagesAppElements {
    static func isMessageContainerCell(_ element: Accessibility.Element) throws -> Bool {
        let hasDescription = try !(element.localizedDescription().isEmpty)
        guard hasDescription else { return false }
        return try element.children[0].supportedActions().contains(where: isReactAction)
    }

    static func isReactAction(_ action: Accessibility.Action) -> Bool {
        LocalizedStrings.reactActionTitles.contains { action.name.value.hasPrefix("Name:\($0)") }
    }

    static func messageContainerCells(in transcriptView: Accessibility.Element) throws -> [Accessibility.Element] {
        return try transcriptView.children().filter { (try? Self.isMessageContainerCell($0)) ?? false }
    }

    /// The message cell `offset` message containers before the one holding `selected` (after it, when
    /// negative), counting containers as `messageContainerCells` does. That filter reads every described
    /// cell's actions, which Messages is slow to build (~5 ms each); this finds the selected container by
    /// identity and checks only the cells it steps over.
    static func messageCell(
        atOffset offset: Int,
        from selected: Accessibility.Element,
        in transcriptView: Accessibility.Element
    ) throws -> Accessibility.Element {
        let cells = try transcriptView.children()
        let container = try selected.parent()
        var match = cells.firstIndex(of: container)
        if match == nil {
            let frame = try container.frame()
            match = cells.firstIndex { (try? $0.frame()) == frame }
        }
        guard var index = match else { throw ErrorMessage("Could not find target message cell") }
        let step = offset > 0 ? -1 : 1
        var remaining = abs(offset)
        while remaining > 0 {
            index += step
            guard cells.indices.contains(index) else {
                throw ErrorMessage("Desired offset \(offset) is out of bounds")
            }
            if (try? isMessageContainerCell(cells[index])) == true { remaining -= 1 }
        }
        return try cells[index].children[0]
    }

    static func firstMessageCell(in transcriptView: Accessibility.Element) throws -> Accessibility.Element? {
        try transcriptView.children().first { (try? Self.isMessageContainerCell($0)) ?? false }?.children[0]
        // try messageContainerCells(in: transcriptView).first?.children[0]
    }

    static func customActionNames(in transcriptView: Accessibility.Element, cellLimit: Int = 3) -> [[String]] {
        let cells = ((try? transcriptView.children()) ?? []).filter {
            !((try? $0.localizedDescription())?.isEmpty ?? true)
        }
        return cells.prefix(cellLimit).map { cell -> [String] in
            let actions = (try? cell.children[0].supportedActions()) ?? []
            return actions.compactMap { action -> String? in
                let name = action.name.value
                guard name.hasPrefix("Name:") else { return nil }
                return String(name.dropFirst(5).prefix { $0 != "\n" }.prefix(32))
            }
        }
    }

    struct BubbleSnapshot {
        let element: Accessibility.Element
        let description: String
        let isFromMe: Bool
        let role: String?
        let balloonText: String?
        let isSelected: Bool
    }

    private static func balloonText(of bubble: Accessibility.Element) -> String? {
        guard let child = try? bubble.children[0],
              (try? child.identifier()) == "CKBalloonTextView",
              let value = try? child.value() as? String
        else { return nil }
        return value.replacingOccurrences(of: "\u{fffc}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty
    }

    private static func bubbleSnapshot(
        bubble: Accessibility.Element,
        containerDescription: String? = nil
    ) -> BubbleSnapshot? {
        let rawDescription = containerDescription?.nonEmpty ?? (try? bubble.localizedDescription())?.nonEmpty
        guard let description = rawDescription else { return nil }
        let isFromMe = LocalizedStrings.ownMessageSenders.contains { description.hasPrefix("\($0), ") }
        return BubbleSnapshot(
            element: bubble,
            description: description,
            isFromMe: isFromMe,
            role: try? bubble.role(),
            balloonText: balloonText(of: bubble),
            isSelected: (try? bubble.isSelected()) == true
        )
    }

    static func bubbleSnapshots(in transcriptView: Accessibility.Element, limit: Int? = nil) throws -> [BubbleSnapshot] {
        func snapshot(for container: Accessibility.Element) -> BubbleSnapshot? {
            guard let description = try? container.localizedDescription(), !description.isEmpty,
                  let bubble = try? container.children[0],
                  (try? bubble.supportedActions().contains(where: isReactAction)) == true
            else { return nil }
            return bubbleSnapshot(bubble: bubble, containerDescription: description)
        }
        let children = try transcriptView.children()
        guard let limit else {
            return children.compactMap(snapshot(for:))
        }
        guard limit > 0 else { return [] }
        var reversedSnapshots = [BubbleSnapshot]()
        reversedSnapshots.reserveCapacity(limit)
        for container in children.reversed() {
            guard let item = snapshot(for: container) else { continue }
            reversedSnapshots.append(item)
            if reversedSnapshots.count >= limit { break }
        }
        return reversedSnapshots.reversed()
    }

    static func matches(_ snapshot: BubbleSnapshot, matcher: MessageCellMatcher) -> Bool {
        guard snapshot.isFromMe == matcher.isFromMe else { return false }

        switch matcher.kind {
        case .text:
            guard let text = matcher.text else { return false }
            if let exact = snapshot.balloonText {
                return exact == text
            }
            return "\(snapshot.description), ".contains(", \(text), ")
        case .url:
            if let exact = snapshot.balloonText {
                return matcher.text.map { exact == $0 } ?? false
            }
            guard snapshot.role == "AXLink" || snapshot.balloonText == nil else { return false }
            if let host = matcher.linkHost {
                return snapshot.description.lowercased().contains(host)
            }
            return snapshot.role == "AXLink"
        case .attachment:
            return snapshot.role != "AXLink" && snapshot.balloonText == nil
        case .other:
            if let text = matcher.text {
                if let exact = snapshot.balloonText { return exact == text }
                return "\(snapshot.description), ".contains(", \(text), ")
            }
            return true
        }
    }

    static func isMessageCell(_ bubble: Accessibility.Element, matching matcher: MessageCellMatcher) -> Bool {
        guard let snapshot = bubbleSnapshot(bubble: bubble) else { return false }
        return matches(snapshot, matcher: matcher)
    }

    private static func allowsUnanchoredDirectMatch(_ target: MessageCellMatcher) -> Bool {
        switch target.kind {
        case .text:
            return target.text != nil
        case .url:
            return target.linkHost != nil || target.text != nil
        case .attachment:
            return false
        case .other:
            return target.text != nil
        }
    }

    private static func matchesLooseFallback(_ snapshot: BubbleSnapshot, target: MessageCellMatcher) -> Bool {
        guard snapshot.isFromMe == target.isFromMe else { return false }
        switch target.kind {
        case .url:
            return snapshot.role == "AXLink" || snapshot.balloonText == nil
        case .attachment:
            return snapshot.role != "AXLink" && snapshot.balloonText == nil
        case .text, .other:
            return true
        }
    }

    private static func resolveByNeighbors(
        content: MessageCellContent,
        snapshots: [BubbleSnapshot],
        requireDirectTargetMatch: Bool
    ) -> Accessibility.Element? {
        let anchors = content.neighbors.filter { $0.matcher.kind == .text || $0.matcher.kind == .url }
        var candidates = Set<Int>()
        for anchor in anchors {
            for idx in snapshots.indices where matches(snapshots[idx], matcher: anchor.matcher) {
                let candidateIdx = idx - anchor.offset
                guard snapshots.indices.contains(candidateIdx) else { continue }
                if requireDirectTargetMatch {
                    guard matches(snapshots[candidateIdx], matcher: content.target) else { continue }
                } else {
                    guard matchesLooseFallback(snapshots[candidateIdx], target: content.target) else { continue }
                }
                candidates.insert(candidateIdx)
            }
        }

        let beforeNeighbors = content.neighbors.filter { $0.offset < 0 }.sorted { $0.offset > $1.offset }
        let afterNeighbors = content.neighbors.filter { $0.offset > 0 }.sorted { $0.offset < $1.offset }
        let minMatches = requireDirectTargetMatch ? 1 : 2

        var scored = [(index: Int, score: Int)]()
        for candidateIdx in candidates {
            var matched = 0
            var immediateConflict = false
            for side in [beforeNeighbors, afterNeighbors] {
                for neighbor in side {
                    let nIdx = candidateIdx + neighbor.offset
                    guard snapshots.indices.contains(nIdx) else { break }
                    if matches(snapshots[nIdx], matcher: neighbor.matcher) {
                        matched += 1
                    } else {
                        if abs(neighbor.offset) == 1 {
                            immediateConflict = true
                        }
                        break
                    }
                }
            }
            if !immediateConflict, matched >= minMatches {
                scored.append((candidateIdx, matched))
            }
        }

        guard let bestScore = scored.map(\.score).max() else { return nil }
        let winners = scored.filter { $0.score == bestScore }
        if winners.count == 1 {
            return snapshots[winners[0].index].element
        }
        if requireDirectTargetMatch, content.target.kind == .text {
            let selectedWinners = winners.filter { snapshots[$0.index].isSelected }
            if selectedWinners.count == 1 {
                return snapshots[selectedWinners[0].index].element
            }
        }
        return nil
    }

    static func describeMessageCellMismatch(
        content: MessageCellContent,
        in transcriptView: Accessibility.Element
    ) -> String {
        let snapshots = (try? bubbleSnapshots(in: transcriptView)) ?? []
        let directCount = snapshots.filter { matches($0, matcher: content.target) }.count
        let cellSummaries = snapshots.enumerated().map { idx, snap in
            let side = snap.isFromMe ? "me" : "them"
            let role = snap.role ?? "?"
            let sel = snap.isSelected ? "*" : ""
            return "\(idx)\(sel):\(side)/\(role)/t=\(snap.balloonText.map { String($0.count) } ?? "-")"
        }
        return "\(content) direct=\(directCount) bubbles=\(snapshots.count) [\(cellSummaries.joined(separator: ", "))]"
    }

    static func messageCell(showing content: MessageCellContent, in transcriptView: Accessibility.Element) throws -> Accessibility.Element {
        let snapshots = try bubbleSnapshots(in: transcriptView)
        let directIndices = snapshots.indices.filter { matches(snapshots[$0], matcher: content.target) }
        if directIndices.count == 1, !content.hasDuplicateTargetNearby, allowsUnanchoredDirectMatch(content.target) {
            return snapshots[directIndices[0]].element
        }
        if let anchored = resolveByNeighbors(content: content, snapshots: snapshots, requireDirectTargetMatch: true) {
            return anchored
        }
        if directIndices.isEmpty,
           let anchored = resolveByNeighbors(content: content, snapshots: snapshots, requireDirectTargetMatch: false) {
            return anchored
        }
        throw ErrorMessage("Found \(directIndices.count) message cells showing the target message instead of one")
    }

    static func firstSelectedMessageCell(in transcriptView: Accessibility.Element) throws -> Accessibility.Element? {
        // selectedChildren wont work here
        // transcriptView.children().first { (try? $0.selectedChildren[0]) != nil }?.children[0]
        try transcriptView.children().first { (try? $0.children[0].isSelected()) == true }?.children[0]
    }

    static func threadActivityCells(in transcriptView: Accessibility.Element) throws -> [Accessibility.Element] {
        let count = try transcriptView.children.count()
        guard count > 0 else { return [] }

        // Send Later cells can render after live activity/presence rows on Sequoia+.
        let lastN = isSequoiaOrUp ? 10 : (isMontereyOrUp ? 3 : 1)
        return try transcriptView.children(range: (count - min(count, lastN))..<count)
    }

    private let runningApp: NSRunningApplication
    private let openDeepLink: (MessagesDeepLink) async throws -> Void

    let app: Accessibility.Element

    private var characterPickerPopoverLocator: CharacterPickerPopover {
        CharacterPickerPopover(app: app, ownerPID: runningApp.processIdentifier)
    }

    var cachedMainWindow: Accessibility.Element?

    init(runningApp: NSRunningApplication, openDeepLink: @escaping (MessagesDeepLink) async throws -> Void) {
        self.runningApp = runningApp
        self.openDeepLink = openDeepLink
        app = Accessibility.Element(pid: runningApp.processIdentifier)
    }

    /// Search for an element by name, capturing underlying errors instead of swallowing them.
    /// - Parameters:
    ///   - name: Human-readable name of the element being searched for (used in the error message)
    ///   - dumpOnError: If true, dumps the AX tree from `root` into the log when the element is not found
    ///   - root: The element to dump from on failure. Defaults to `app`.
    ///   - search: Closure that performs the actual lookup. Return `nil` or throw to indicate not found.
    func find<T>(
        _ name: String,
        logTime: Bool = false,
        dumpOnError: Bool = false,
        in root: Accessibility.Element? = nil,
        _ search: () async throws -> T?
    ) async throws -> T {
        let startTime = logTime ? Date() : nil

        defer {
            if let startTime {
                log.debug("\(name) took \(startTime.timeIntervalSinceNow * -1000)ms")
            }
        }

        var errors: [Error] = []
        do {
            if let result = try await search() {
                return result
            }
        } catch {
            errors.append(error)
        }

        var dumpID: String?
        if dumpOnError {
            let id = String(UUID().uuidString.prefix(8)).lowercased()
            dumpID = id
            do {
                var buffer = ""
                try (root ?? app).dumpXML(to: &buffer, maxDepth: 10, excludingPII: true, includeActions: false, includeSections: true, adaptiveDroppedAttributeRetry: true)
                log.error("[\(id)] AX dump for \(name):\n\(buffer)")
            } catch {
                log.error("[\(id)] failed to dump AX tree for \(name): \(error)")
                errors.append(error)
            }
        }

        throw ElementSearchError(name: name, underlyingErrors: errors, dumpID: dumpID)
    }

    var allWindows: [Accessibility.Element] { // takes ~0ms
        get {
            // after a window is moved to the new space, AX doesn't list the window in appWindows or children
            let (windows, mainWindow, focusedWindow) = (try? app.fetchOptional(\.appWindows, \.appMainWindow, \.appFocusedWindow)) ?? (nil, nil, nil)
            var seen = Set<Accessibility.Element>()
            return ((windows ?? []) + [mainWindow, focusedWindow].compactMap { $0 }).filter { $0 != app && seen.insert($0).inserted }
        }
    }

    var windowsAreHiddenFromAccessibility: Bool {
        let (windows, mainWindow, focusedWindow) = (try? app.fetchOptional(\.appWindows, \.appMainWindow, \.appFocusedWindow)) ?? (nil, nil, nil)
        let candidates = (windows ?? []) + [mainWindow, focusedWindow].compactMap { $0 }
        return candidates.contains(app) && !candidates.contains(where: { $0 != app })
    }

    static func getSectionObjects(window: Accessibility.Element) throws -> LazyMapCollection<LazyFilterSequence<LazyMapSequence<LazySequence<[[String: CFTypeRef]]>.Elements, Accessibility.Element?>>, Accessibility.Element> {
        try window.sections().lazy.compactMap { $0["SectionObject"].flatMap { Accessibility.Element(erased: $0) } }
    }

    private static func sectionObject(withID id: String, in window: Accessibility.Element) -> Accessibility.Element? {
        try? getSectionObjects(window: window).first(where: { (try? $0.identifier()) == id })
    }

    static func getConversationList(window: Accessibility.Element, useFastPath: Bool) -> Accessibility.Element? {
        if useFastPath, let cl = sectionObject(withID: "ConversationList", in: window) { return cl }
        if let cl = window.recursivelyFindChild(withID: "ConversationList") { return cl }
        return nil
    }

    static func getCKConversationListCollectionView(window: Accessibility.Element) -> Accessibility.Element? {
        window.recursivelyFindChild(withID: "CKConversationListCollectionView")
    }

    func isMainWindow(window: Accessibility.Element) -> Bool {
        guard window != app else { return false }
        // note: doing these are unreliable
        // 1. detecting presence of AXSplitter
        // 2. using getConversationList with useFastPath=true
        // A ConversationList in the window's sections only counts when the list is inside this window (a
        // non-main window's sections can point at the main window's list); otherwise search the tree.
        return Self.sectionConversationList(inside: window) != nil
            || Self.getConversationList(window: window, useFastPath: false) != nil
            || Self.getCKConversationListCollectionView(window: window) != nil
    }

    /// The window's ConversationList section, if it's in that window. ~3 ms, vs ~9 ms for the tree search.
    static func sectionConversationList(inside window: Accessibility.Element) -> Accessibility.Element? {
        guard let list = sectionObject(withID: "ConversationList", in: window),
              let listWindow = try? list.attribute(Accessibility.Names.AttributeName<Accessibility.Element>(kAXWindowAttribute))(),
              listWindow == window
        else { return nil }
        return list
    }

    func getMainWindow() -> Accessibility.Element? { // takes ~24ms
        let startTime = Date()
        defer {
            let elapsed = startTime.timeIntervalSinceNow * -1000
            if elapsed >= 2000 {
                log.error("getMainWindow took \(Int(elapsed))ms")
            } else {
                log.debug("getMainWindow took \(elapsed)ms")
            }
        }
        return allWindows.first(where: isMainWindow)
    }

    var currentMainWindow: Accessibility.Element? {
        if let cached = cachedMainWindow, cached.isFrameValid {
            return cached
        }
        return getMainWindow()
    }

    private func isPromptVisibleInMessagesApp() -> Bool {
        allWindows.contains(where: { (try? $0.windowCloseButton().isEnabled()) == false })
    }

    // TODO: move to extension method on ax element
    private func dismissAnyPresentedSheet() throws {
        // TODO: a sheet can be potentially "primed" to appear but not actually appear until the window is actually created and _focused_ for whatever
        // TODO: reason. eg this code path can repeatedly fail (such as after being automatically launched by imessage) until the user clicks on the app, which then actually causes the
        // TODO: sheet to appear and the automated close to work.
        let mainWindow = try app.appMainWindow()
        guard mainWindow != app else { return }
        guard let sheet = mainWindow.firstChild(withRole: \.sheet) else {
            log.debug("(found no sheet to dismiss)")
            return
        }

        let startTime = Date()
        guard let okButton = sheet.recursiveChildren().lazy.first(where: { child in
            let description = try? child.localizedDescription()
            return description == LocalizedStrings.dismissButtonLabel || description == LocalizedStrings.ok
        }) else {
            log.debug("found a sheet, but no OK button within it to dismiss (took \(startTime.elapsedMilliseconds)ms)")
            return
        }
        log.debug("found OK button within sheet, going to press it (took \(startTime.elapsedMilliseconds)ms)")
        do {
            try okButton.press()
        } catch {
            log.error("couldn't press OK button: \(error)")
        }
    }

    var _mainWindowReally: Accessibility.Element {
        get async throws {
            if let cached = cachedMainWindow, cached.isFrameValid {
                return cached
            }
            let mainWindow = try await retry(withTimeout: 5, interval: 0.2) { () async throws -> Accessibility.Element in
                try getMainWindow().orThrow(ErrorMessage("Could not get main Messages window"))
            } onError: { attempt, _ in
                if attempt == 0 {
                    if Preferences.useSecondaryMessagesInstance {
                        log.notice("mainWindow: using compose deep link to try to get main window")
                        try await self.openDeepLink(MessagesDeepLink.compose)
                    } else {
                        log.notice("mainWindow: reopening Messages to try to get main window")
                        do { try MessagesInstanceTarget.sendReopen(to: self.runningApp) }
                        catch { log.error("mainWindow: reopening Messages failed: \(error)") }
                    }
                } else if attempt == 1 {
                    if self.isPromptVisibleInMessagesApp() {
                        log.notice("mainWindow: some prompts are visible, attempting to reset")
                        Defaults.resetPrompts()
                    }
                } else if attempt == 2 {
                    if self.isPromptVisibleInMessagesApp() {
                        log.error("mainWindow: some prompts are still visible, force terminating")
                        // regular terminate wont work since all window close buttons are disabled
                        self.runningApp.forceTerminate()
                        // this should invalidate the MessagesController
                    }
                } else if attempt == 3 {
                    log.notice("mainWindow: using compose deep link to try to get main window")
                    try await self.openDeepLink(MessagesDeepLink.compose)
                } else if attempt > 3 {
                    do {
                        try self.dismissAnyPresentedSheet()
                    } catch {
                        log.error("couldn't try dismissing any presented sheet: \(error)")
                    }
                }
            }
            //            try? MessagesController.resizeWindowToMaxHeight(mainWindow)
            // clearCachedElements()
            cachedMainWindow = mainWindow
            return mainWindow
        }
    }

    private var lastDumpedApplicationTree: Date?

    private func dumpAndLogApplicationTree() throws {
        var buffer = ""
        // 10 should be plenty
        try app.dumpXML(to: &buffer, maxDepth: 10, excludingPII: true, includeActions: false, includeSections: true, adaptiveDroppedAttributeRetry: true)
        log.info("\(buffer)")
    }

    private func dumpAndLogApplicationTreeIfNeeded() throws {
        if let lastDumpedApplicationTree {
            guard lastDumpedApplicationTree.timeIntervalSinceNow * -1 >= 60 else {
                log.debug("not dumping application tree as it was dumped less than a minute ago")
                return
            }
        }

        defer { lastDumpedApplicationTree = Date() }
        try dumpAndLogApplicationTree()
    }

    var mainWindow: Accessibility.Element {
        get async throws {
            do {
                return try await _mainWindowReally
            } catch {
                do {
                    try dumpAndLogApplicationTreeIfNeeded()
                } catch {
                    log.error("couldn't dump application tree: \(String(describing: error))")
                }
                throw error
            }
        }
    }

    var conversationsList: Accessibility.Element { // takes ~34ms
        get async throws {
            // if let cached = cachedConversationsList {
            //     return cached
            // }
            let startTime = Date()
            defer { log.debug("conversationsList took \(startTime.timeIntervalSinceNow * -1000)ms") }
            // cachedConversationsList = cl
            return try await retry(withTimeout: 1, interval: 0.1) {
                let window = try await mainWindow
                return try Self.getConversationList(window: window, useFastPath: true).orThrow(ErrorMessage("ConversationList not found"))
            } onError: { _, _ in
                let searchField = try await self.searchField
                log.error("fetching ConversationList errored, calling searchField.cancel")
                // this will close the search results if active
                try searchField.cancel()
            }
        }
    }

    // this return type was copied from compiler error
    var mainWindowSections: LazyMapCollection<LazyFilterSequence<LazyMapSequence<LazySequence<[[String: CFTypeRef]]>.Elements, Accessibility.Element?>>, Accessibility.Element> {
        get async throws {
            let window = try await mainWindow
            return try Self.getSectionObjects(window: window)
        }
    }

    var selectedThreadCell: Accessibility.Element? {
        get async {
            try? await conversationsList.selectedChildren[0]
        }
    }

    private static func isReplyTranscriptView(_ el: Accessibility.Element) -> Bool {
        // alternative: (localizedDescription == "Messages" when main transcript)
        (try? el.localizedDescription()) == LocalizedStrings.replyTranscript
        /*
         when it's replyTranscript/overlay=true, linkedElements.count == 1 (the sole linked element is messageBodyField),
         BUT only when it's not a compose cell
         so we are NOT using this: (try? el.linkedElements.count()) ?? 0 == 0
         */
    }

    private static func isTranscriptView(_ el: Accessibility.Element, replyTranscript: Bool) -> Bool {
        (try? el.identifier()) == "TranscriptCollectionView" && isReplyTranscriptView(el) == replyTranscript
    }

    private func getTranscriptView(replyTranscript: Bool) async throws -> Accessibility.Element {
        let startTime = Date()
        defer { log.debug("getTranscriptView(replyTranscript: \(replyTranscript)) took \(startTime.timeIntervalSinceNow * -1000)ms") }

        let predicate = { (el: Accessibility.Element) in Self.isTranscriptView(el, replyTranscript: replyTranscript) }
        // takes ~19ms
        let window = try await mainWindow
        // takes ~8ms
        if let transcriptView = try? Self.getSectionObjects(window: window).first(where: predicate) { return transcriptView }
        if let transcriptView = window.recursiveChildren().lazy.first(where: predicate) { return transcriptView }
        throw ErrorMessage("TranscriptCollectionView(replyTranscript: \(replyTranscript)) not found")
    }

    var transcriptView: Accessibility.Element {
        get async throws {
            try await getTranscriptView(replyTranscript: false)
        }
    }

    /// `replyTranscriptView` if the reply overlay is open, else nil. One pass over the window's sections
    /// returns the reply transcript when it's there, as `replyTranscriptView`'s first step would, or nil as
    /// soon as the body field shows a compose placeholder, which means the overlay is closed (as
    /// `closeReplyTranscriptViewAndWait` assumes). Only when neither is conclusive does it search the
    /// window's tree, which costs ~30 ms when there's nothing to find.
    var openReplyTranscriptView: Accessibility.Element? {
        get async {
            guard let window = try? await mainWindow else { return nil }
            let sections = (try? Self.getSectionObjects(window: window)).map(Array.init) ?? []
            for section in sections {
                switch try? section.identifier() {
                case "TranscriptCollectionView":
                    if Self.isReplyTranscriptView(section) { return section }
                case "messageBodyField":
                    if let placeholder = try? section.placeholderValue(), LocalizedStrings.composePlaceholders.contains(placeholder) {
                        return nil
                    }
                default:
                    break
                }
            }
            return window.recursiveChildren().lazy.first { Self.isTranscriptView($0, replyTranscript: true) }
        }
    }

    var replyTranscriptView: Accessibility.Element {
        get async throws {
            // if let cached = cachedReplyTranscriptView, cached.isInViewport {
            //     return cached
            // }
            // cachedReplyTranscriptView = tcv
            return try await getTranscriptView(replyTranscript: true)
        }
    }

    var messageBodyField: Accessibility.Element {
        get async throws {
            let startTime = Date()
            defer { log.debug("messageBodyField took \(startTime.timeIntervalSinceNow * -1000)ms") }
            var alternate = false
            return try await retry(withTimeout: 1.5, interval: 0.1) {
                if alternate {
                    let window = try await mainWindow
                    return try window.recursivelyFindChild(withID: "messageBodyField").orThrow(ErrorMessage("messageBodyField not found"))
                }
                return try await mainWindowSections.first { (try? $0.identifier()) == "messageBodyField" }.orThrow(ErrorMessage("messageBodyField not found")) // not present when compose cell is selected
            } onError: { attempt, _ in
                alternate = attempt % 2 == 0
            }
        }
    }

    var searchField: Accessibility.Element {
        get async throws {
            let startTime = Date()
            defer { log.debug("searchField took \(startTime.timeIntervalSinceNow * -1000)ms") }
            return try await retry(withTimeout: 1, interval: 0.1) {
                let window = try await mainWindow
                let CKConversationListCollectionView = try Self.getCKConversationListCollectionView(window: window)
                    .orThrow(ErrorMessage("CKConversationListCollectionView not found"))
                return try CKConversationListCollectionView.children().first { (try? $0.subrole()) == Accessibility.Subrole.searchField }
                    .orThrow(ErrorMessage("searchField not found"))
            }
        }
    }

    var iOSContentGroup: Accessibility.Element { // className=UINSSceneView
        get async throws {
            try await find("iOSContentGroup") {
                let window = try await mainWindow
                return try window.children().first(where: {
                    let (subrole, role) = (try? $0.fetchOptional(\.subrole, \.role)) ?? (nil, nil)
                    return subrole == "iOSContentGroup" && role == NSAccessibility.Role.group.rawValue
                })
            }
        }
    }

    var iOSContentGroupFirstChild: Accessibility.Element { // className= CKUIWindow_60754894 or CKPresentationControllerWindow (when reactions are open)
        get async throws {
            try await find("iOSContentGroupFirstChild", logTime: true) {
                let group = try await iOSContentGroup
                return try group.children[0]
            }
        }
    }

    var addCustomEmojiReactionButton: Accessibility.Element {
        get async throws {
            // identifiers of the _children of_ iOSContentGroupFirstChild as of 15.3:
            // ([String?]) 5 values {
            //   [0] = "TapbackPickerCollectionView"
            //   [1] = "Sticker"
            //   [2] = "Sticker"
            //   [3] = "Sticker"
            //   [4] = nil <-- this is the add custom emoji reaction button
            // }

            // find element with class name `ChatKit.TapbackPickerEmojiTailView`
            // its localizedDescription is "Add custom emoji reaction", but it's likely different for non-en_US locales
            let elem = try (try? await iOSContentGroupFirstChild)?.children().first {
                let (identifier, role) = (try? $0.fetchOptional(\.identifier, \.role)) ?? (nil, nil)
                return identifier == nil && role == "AXButton"
            }
            return try elem.orThrow(ErrorMessage("couldn't find button to add custom emoji reaction"))
        }
    }

    struct CharacterPickerSearchMatch {
        let element: Accessibility.Element
        let position: Int
        let isExactMatch: Bool
    }

    static let characterPickerColumnsPerRow = 6
    private static let characterPickerMinFirstRowHeight: CGFloat = 36
    private static let characterPickerRowPitch: CGFloat = 48

    private func characterPickerTable(for searchField: Accessibility.Element) async throws -> Accessibility.Element {
        let popover: Accessibility.Element
        if let parent = try? searchField.parent(), CharacterPickerPopover.isPopover(parent) {
            popover = parent
        } else {
            popover = try await characterPickerPopover
        }
        return try popover.recursiveChildren().lazy.first(where: { (try? $0.role()) == Accessibility.Role.table })
            .orThrow(ErrorMessage("couldn't find table view containing emoji results"))
    }

    func characterPickerTableRowCount(for searchField: Accessibility.Element) async throws -> Int {
        try await characterPickerTable(for: searchField).rows().count
    }

    func characterPickerSearchResult(_ search: CharacterPickerSearch, searchField: Accessibility.Element) async throws -> CharacterPickerSearchMatch {
        try await find("characterPickerSearchResult") {
            guard ((try? searchField.value()) as? String) == search.query else { return nil }
            let table = try await characterPickerTable(for: searchField)
            let rows = try table.rows()
            guard rows.count == 1 else { return nil }
            var sawUnknown = false
            var firstBaseMatch: CharacterPickerSearchMatch?
            var index = 0
            for element in rows[0].recursiveChildren() where (try? element.role()) == Accessibility.Role.unknown {
                sawUnknown = true
                if let description = try? element.localizedDescription() {
                    if search.matchesExact(description) {
                        return CharacterPickerSearchMatch(element: element, position: index, isExactMatch: true)
                    }
                    if search.matches(description) {
                        let match = CharacterPickerSearchMatch(element: element, position: index, isExactMatch: false)
                        if index == search.position {
                            return match
                        }
                        if firstBaseMatch == nil {
                            firstBaseMatch = match
                        }
                    }
                }
                index += 1
            }
            if sawUnknown {
                return firstBaseMatch
            }
            guard !isTahoeOrUp else { return nil }
            let extraRows = search.position / Self.characterPickerColumnsPerRow
            let minHeight = Self.characterPickerMinFirstRowHeight + CGFloat(extraRows) * Self.characterPickerRowPitch
            guard let cell = try? rows[0].children().first,
                  let height = try? cell.frame().height,
                  height >= minHeight
            else { return nil }
            return CharacterPickerSearchMatch(element: cell, position: search.position, isExactMatch: false)
        }
    }

    func describeCharacterPickerSearchFailure(_ search: CharacterPickerSearch, searchField: Accessibility.Element) async -> String {
        let fieldMatchesQuery = ((try? searchField.value()) as? String) == search.query
        guard let table = try? await characterPickerTable(for: searchField),
              let rows = try? table.rows()
        else {
            return "fieldMatchesQuery=\(fieldMatchesQuery) table=missing"
        }
        guard let firstRow = rows.first else {
            return "fieldMatchesQuery=\(fieldMatchesQuery) rows=0"
        }
        let firstCell = try? firstRow.children().first
        let cellHeight = firstCell.flatMap { try? $0.frame().height }.map { "\(Int($0))" } ?? "?"
        var unknownCount = 0
        var positionMatched = false
        var matchedPosition: Int?
        for element in firstRow.recursiveChildren() where (try? element.role()) == Accessibility.Role.unknown {
            let matches = (try? element.localizedDescription()).map(search.matches) == true
            if unknownCount == search.position {
                positionMatched = matches
            }
            if matches, matchedPosition == nil {
                matchedPosition = unknownCount
            }
            unknownCount += 1
        }
        return "fieldMatchesQuery=\(fieldMatchesQuery) rows=\(rows.count) cellHeight=\(cellHeight) unknownCount=\(unknownCount) positionMatched=\(positionMatched) matchedPosition=\(matchedPosition.map(String.init) ?? "none")"
    }

    private func unfocusedCharacterPickerPopover() async throws -> Accessibility.Element? {
        if !isTahoeOrUp {
            let window = try await mainWindow
            if let attachedPopover = window.recursiveChildren().lazy.first(where: CharacterPickerPopover.isPopover) {
                return attachedPopover
            }
        }

        return try characterPickerPopoverLocator.detachedPopover()
    }

    /// CharacterPalette's popover is detached from Messages' AX tree on macOS Tahoe+.
    var characterPickerPopover: Accessibility.Element {
        get async throws {
            try await find("characterPickerPopover") {
                if let focusedPopover = characterPickerPopoverLocator.focusedPopover() {
                    return focusedPopover
                }

                return try await unfocusedCharacterPickerPopover()
            }
        }
    }

    /// The search field within the emoji picker popover.
    var characterPickerSearchField: Accessibility.Element {
        get async throws {
            try await find("characterPickerSearchField") {
                if let focusedSearchField = characterPickerPopoverLocator.focusedSearchField() {
                    return focusedSearchField
                }

                let popover = try await find("characterPickerPopover") {
                    try await unfocusedCharacterPickerPopover()
                }
                return characterPickerPopoverLocator.searchField(in: popover)
            }
        }
    }

    var focusedCharacterPickerSearchField: Accessibility.Element? {
        characterPickerPopoverLocator.focusedSearchField()
    }

    var openCharacterPickerSearchField: Accessibility.Element? {
        get async {
            if let searchField = focusedCharacterPickerSearchField {
                return searchField
            }
            return try? await characterPickerSearchField
        }
    }

    func describeCharacterPickerFailure() -> String {
        characterPickerPopoverLocator.describeForFailure()
    }

    private func pasteMenuItem() -> Accessibility.Element? {
        guard let menuBar = try? app.attribute(Accessibility.Names.AttributeName<Accessibility.Element>(kAXMenuBarAttribute))(),
              let barItems = try? menuBar.children(),
              let editBarItem = barItems.first(where: { (try? $0.identifier()) == "com.apple.menu.edit" }),
              let menus = try? editBarItem.children()
        else { return nil }
        for menu in menus {
            if let item = (try? menu.children())?.first(where: { (try? $0.identifier()) == "paste:" }) {
                return item
            }
        }
        return nil
    }

    func describePasteFailure(initialField: Accessibility.Element, currentField: Accessibility.Element) -> String {
        let fieldFocused = (try? initialField.isFocused()).map(String.init) ?? "?"
        let fieldRole = "\((try? initialField.role()) ?? "?")/\((try? initialField.subrole()) ?? "?")"
        let fieldSameAfterRefresh = initialField == currentField
        let focused: String
        if let element = try? app.focusedElement() {
            let parentRole = (try? element.parent()).flatMap { try? $0.role() } ?? "?"
            let role = (try? element.role()) ?? "?"
            let subrole = (try? element.subrole()) ?? "?"
            let roleDescription = (try? element.roleDescription()) ?? "?"
            let frame = (try? element.frame()).map { "\($0)" } ?? "?"
            focused = "\(role)/\(subrole) \"\(roleDescription)\" parent=\(parentRole) frame=\(frame) sameAsInitial=\(element == initialField) sameAsCurrent=\(element == currentField)"
        } else {
            focused = "none"
        }
        let pasteMenu: String
        if let item = pasteMenuItem() {
            let enabled = (try? item.isEnabled()).map(String.init) ?? "?"
            let cmdChar = (try? item.attribute(Accessibility.Names.AttributeName<String>(kAXMenuItemCmdCharAttribute))()) ?? "?"
            let cmdMods = (try? item.attribute(Accessibility.Names.AttributeName<Int>(kAXMenuItemCmdModifiersAttribute))()).map(String.init) ?? "?"
            pasteMenu = "enabled=\(enabled) cmd=\(cmdChar)/\(cmdMods)"
        } else {
            pasteMenu = "missing"
        }
        let window = currentMainWindow
        let hasSheet = window?.firstChild(withRole: \.sheet) != nil
        let hasTapback = (try? window?.children().first(where: {
            let (subrole, role) = (try? $0.fetchOptional(\.subrole, \.role)) ?? (nil, nil)
            return subrole == "iOSContentGroup" && role == NSAccessibility.Role.group.rawValue
        })?.children().first?.children().contains {
            let id = try? $0.identifier()
            return id == "TapbackPickerCollectionView" || id == "Sticker"
        }) ?? false
        let windows = ((try? Window.listDescriptions(.all, excludeDesktopElements: true)) ?? [])
            .filter { $0.owner == runningApp.processIdentifier }
            .map { window -> String in
                let b = window.bounds
                return "\(window.window.raw) layer=\(window.layer) \(Int(b.width))x\(Int(b.height))@\(Int(b.minX)),\(Int(b.minY)) onscreen=\(window.isOnscreen.map { "\($0)" } ?? "?") alpha=\(window.alpha)"
            }
        return [
            "field=[role=\(fieldRole) focused=\(fieldFocused) sameAfterRefresh=\(fieldSameAfterRefresh)]",
            "focused=\(focused)",
            "pasteMenu=[\(pasteMenu)]",
            "sheet=\(hasSheet)",
            "tapback=\(hasTapback)",
            "windows=[\(windows.joined(separator: ", "))]",
        ].joined(separator: " ")
    }

    func skinTonePickerButton(for emoji: Character, baseEmoji: Character) -> Accessibility.Element? {
        for window in allWindows {
            let buttons = ((try? window.children()) ?? []).filter { (try? $0.role()) == Accessibility.Role.button }
            let matching: [(element: Accessibility.Element, description: String)] = buttons.compactMap { button in
                guard let description = try? button.localizedDescription(),
                      CharacterPickerSearch.matchesBase(baseEmoji, description)
                else { return nil }
                return (button, description)
            }
            guard matching.count == 6, Set(matching.map(\.description)).count == 6 else { continue }
            if let exact = matching.first(where: { CharacterPickerSearch.matchesExact(emoji, $0.description) }) {
                return exact.element
            }
            if let untoned = matching.first(where: { CharacterPickerSearch.matchesExact(baseEmoji, $0.description) }) {
                return untoned.element
            }
            return nil
        }
        return nil
    }

    func twoPersonSkinToneResult(for emoji: Character) -> Accessibility.Element? {
        for window in allWindows {
            let buttons = ((try? window.children()) ?? []).filter { (try? $0.role()) == Accessibility.Role.button }
            guard buttons.count == 12, buttons.allSatisfy({ (try? $0.localizedDescription()).map({ CharacterPickerSearch.matchesBase(emoji, $0) }) == true }) else { continue }
            let framed: [(element: Accessibility.Element, frame: CGRect)] = buttons.compactMap { button in
                (try? button.frame()).map { (button, $0) }
            }
            guard framed.count == buttons.count else { continue }
            return framed.max { lhs, rhs in
                lhs.frame.minY != rhs.frame.minY ? lhs.frame.minY < rhs.frame.minY : lhs.frame.minX > rhs.frame.minX
            }?.element
        }
        return nil
    }

    var splitter: Accessibility.Element {
        get async throws {
            try await find("splitter", logTime: true) {
                let content = try await iOSContentGroupFirstChild
                return try content.children().first(where: { (try? $0.role()) == Accessibility.Role.splitter })
            }
        }
    }

    var reactionsView: Accessibility.Element {
        get async throws {
            let startTime = Date()
            defer { log.debug("reactionsView took \(startTime.timeIntervalSinceNow * -1000)ms") }
            return try await retry(withTimeout: 1.5, interval: 0.1) {
                let view = try await iOSContentGroupFirstChild
                guard (try? view.children.count()) ?? 0 > 0 else {
                    throw ErrorMessage("reactionsView not found")
                }
                return view
            }
        }
    }

    var reactButtons: [Accessibility.Element] {
        get async throws {
            let startTime = Date()
            defer { log.debug("reactButtons took \(startTime.timeIntervalSinceNow * -1000)ms") }
            /*
             8 `AXButton`s
             Heart
             Thumbs up
             Thumbs down
             Ha ha!
             Exclamation mark
             Question mark
             Reply -- only shows up when not in overlay mode
             Pin -- only shows up for links/tweets in Monterey or above
             */
            guard let buttons = try? await reactionsView.children().filter({ (try? $0.role()) == Accessibility.Role.button }) else {
                throw ErrorMessage("reactButtons not found")
            }
            return buttons
        }
    }

    var tapbackPickerCollectionView: Accessibility.Element {
        get async throws {
            let startTime = Date()
            defer { log.debug("tapbackPickerCollectionView took \(startTime.timeIntervalSinceNow * -1000)ms") }
            guard let element = try? await reactionsView.children().first(where: { (try? $0.identifier()) == "TapbackPickerCollectionView" }) else {
                throw ErrorMessage("tapbackPickerCollectionView not found")
            }
            return element
        }
    }

    func conversationMenuItem(_ identifier: String) async throws -> Accessibility.Element {
        try await find("menu item \(identifier)") {
            let menuBar = try app.attribute(Accessibility.Names.AttributeName<Accessibility.Element>(kAXMenuBarAttribute))()
            for barItem in try menuBar.children() {
                for menu in try barItem.children() {
                    if let item = try menu.children().first(where: { (try? $0.identifier()) == identifier }) {
                        return item
                    }
                }
            }
            return nil
        }
    }

    var alertSheet: Accessibility.Element {
        get async throws {
            try await find("alertSheet") {
                let window = try await mainWindow
                return try window.children().first(where: { try $0.role() == Accessibility.Role.sheet })
            }
        }
    }

    var alertSheetDeleteButton: Accessibility.Element {
        get async throws {
            try await retry(withTimeout: 1.5, interval: 0.1) {
                try await self.find("alertSheetDeleteButton") {
                    let sheet = try await self.alertSheet
                    return try sheet.children().first {
                        let (role, title, description) = (try? $0.fetchOptional(\.role, \.title, \.localizedDescription)) ?? (nil, nil, nil)
                        guard role == Accessibility.Role.button else { return false }
                        return (title?.nonEmpty ?? description) == LocalizedStrings.delete
                    }
                }
            }
        }
    }

    var notifyAnywayButton: Accessibility.Element {
        get async throws {
            let startTime = Date()
            defer { log.debug("notifyAnywayButton took \(startTime.timeIntervalSinceNow * -1000)ms") }
            let transcriptView = try await self.transcriptView
            let cells = try Self.threadActivityCells(in: transcriptView)
            return try cells.lazy.reversed().compactMap {
                guard let child = try? $0.children[0],
                      let (role, description) = try? child.fetchOptional(\.role, \.localizedDescription),
                      role == Accessibility.Role.button,
                      description == LocalizedStrings.notifyAnyway else {
                    return nil
                }
                return child
            }.first.orThrow(ErrorMessage("notifyAnywayButton not found"))
        }
    }

    var editableMessageField: Accessibility.Element {
        get async throws {
            let group = try await iOSContentGroup
            let editingConfirmButton = try group.recursiveChildren().lazy.first(where: {
                (try? $0.localizedDescription()) == LocalizedStrings.editingConfirm
            }).orThrow(ErrorMessage("editingConfirmButton not found"))
            return try editingConfirmButton.parent().recursiveChildren().lazy.first(where: {
                (try? $0.role()) == Accessibility.Role.textField
            }).orThrow(ErrorMessage("editableMessageField not found"))
        }
    }

    var menu: Accessibility.Element {
        get async throws {
            try await retry(withTimeout: 2, interval: 0.1) {
                let group = try await iOSContentGroup
                return try group.children().first { try $0.role() == Accessibility.Role.menu }
                    .orThrow(ErrorMessage("menu not found"))
            }
        }
    }

    var menuEditItem: Accessibility.Element {
        get async throws {
            try await retry(withTimeout: 1, interval: 0.05) {
                let contextMenu = try await self.menu
                return try contextMenu.children().first { (try? $0.identifier()) == "edit" }
                    .orThrow(ErrorMessage("Couldn't find \"Edit\" menu item; messages are only editable for 15 minutes after sending"))
            }
        }
    }

    var menuDeleteItem: Accessibility.Element {
        get async throws {
            try await retry(withTimeout: 1, interval: 0.05) {
                let contextMenu = try await self.menu
                return try contextMenu.children().first {
                    guard let title = try? $0.title() else { return false }
                    return title == LocalizedStrings.deleteEllipsis || title == LocalizedStrings.delete
                }
                .orThrow(ErrorMessage("Couldn't find \"Delete…\" menu item"))
            }
        }
    }

    var cancelEditButton: Accessibility.Element {
        get async throws {
            try await find("cancelEditButton") {
                let content = try await iOSContentGroupFirstChild
                return content.recursiveChildren()
                    .first(where: {
                        (try? $0.localizedDescription()) == LocalizedStrings.editingReject
                    })
            }
        }
    }

    // only works when there's an address in the field, not for empty compose threads
    var toFieldPopupButton: Accessibility.Element {
        get async throws {
            try await find("toFieldPopupButton") {
                let group = try await iOSContentGroup
                return try group.children[0].children().first { try $0.role() == Accessibility.Role.popUpButton }
            }
        }
    }
}

extension MessagesAppElements {
    // MARK: Experimental
    /// Returns message container cells using `copyHierarchy` to minimize IPC round-trips.
    /// One bulk call fetches descriptions and children for all cells, then `supportedActions()`
    /// is called lazily only on cells that pass the description filter.
    static func snapshotBackedMessageContainerCells(in transcriptView: Accessibility.Element) throws -> AnySequence<Accessibility.Element> {
        let hierarchy = try transcriptView.copyHierarchy(
            requesting: [kAXDescriptionAttribute, kAXChildrenAttribute],
            options: .init(
                arrayAttributes: [kAXChildrenAttribute],
                maxDepth: 2
            )
        )

        guard let transcriptViewSnapshot = hierarchy.snapshot(for: transcriptView),
              let childrenEntry = transcriptViewSnapshot.entry(for: kAXChildrenAttribute),
              let cells = childrenEntry.elementValues else {
            return AnySequence([])
        }

        return AnySequence(cells.lazy.filter { cell in
            guard let snapshot = hierarchy.snapshot(for: cell),
                  let descEntry = snapshot.entry(for: kAXDescriptionAttribute),
                  let desc = descEntry.stringValue,
                  !desc.isEmpty else {
                return false
            }

            guard let childrenEntry = snapshot.entry(for: kAXChildrenAttribute),
                  let children = childrenEntry.elementValues,
                  let firstChild = children.first else {
                return false
            }

            let actions = (try? firstChild.supportedActions()) ?? []
            return actions.contains(where: isReactAction)
        })
    }
}
