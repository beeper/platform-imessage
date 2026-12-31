import AccessibilityControl
import AppKit
import Carbon.HIToolbox.Events
import Combine
import Contacts
import Darwin
import EmojiSPI
import IMDatabase
import Logging
import IMessageCore
import PlatformSDK
import WindowControl

private let log = Logger(imessageLabel: "messages-controller")
private let lifecycleLog = Logger(imessageLabel: "lifecycle")

let messagesBundleID = "com.apple.MobileSMS"
let systemSettingsBundleID = "com.apple.systempreferences"
let isMontereyOrUp = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 12, minorVersion: 0, patchVersion: 0))
let isVenturaOrUp = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0))
let isSonomaOrUp = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0))
let isSequoiaOrUp = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0))
let isTahoeOrUp = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0))

private enum MessageAction {
    case react, reply, undoSend, delete
    /// might've been added around macOS 15; unknown
    case edit

    var localizedTitles: [String] {
        switch self {
        case .react: return LocalizedStrings.reactActionTitles
        case .reply: return [LocalizedStrings.reply]
        case .undoSend: return [LocalizedStrings.undoSend]
        case .delete: return [LocalizedStrings.deleteEllipsis, LocalizedStrings.delete]
        case .edit: return [LocalizedStrings.editButton]
        }
    }
}
private enum ThreadAction {
    case markAsRead, markAsUnread, delete, pin, unpin

    var localized: String {
        switch self {
        case .markAsRead: return LocalizedStrings.markAsRead
        case .markAsUnread: return LocalizedStrings.markAsUnread
        case .delete: return LocalizedStrings.delete
        case .pin: return LocalizedStrings.pin
        case .unpin: return LocalizedStrings.unpin
        }
    }
}

struct MessageCell: Codable {
    let messageGUID: String
    let partIndex: Int?
    let axOffset: Int
    let cellID: String?
    let cellRole: String?
    let overlay: Bool
    var content: MessageCellContent? = nil
}

struct MessageCellMatcher: Codable, Equatable, CustomStringConvertible {
    enum Kind: String, Codable, Equatable {
        case text
        case url
        case attachment
        case other
    }

    let kind: Kind
    let text: String?
    let linkHost: String?
    let isFromMe: Bool

    var description: String {
        "\(kind.rawValue)(me=\(isFromMe),t=\(text?.count ?? -1),host=\(linkHost != nil))"
    }
}

struct MessageCellNeighbor: Codable, Equatable {
    let offset: Int
    let matcher: MessageCellMatcher
}

struct MessageCellContent: Codable, Equatable, CustomStringConvertible {
    let target: MessageCellMatcher
    let neighbors: [MessageCellNeighbor]
    let hasDuplicateTargetNearby: Bool

    var description: String {
        "target=\(target) dup=\(hasDuplicateTargetNearby) neighbors=\(neighbors.count)"
    }
}

// used for outgoing communicate from observed AX events to `RunLoopConveyor`
//
// (we want to create window observations in response to windows being created,
// but we need a stable thread with a run loop for that)
private enum ConveyorEvent {
    case observeWindow(window: Accessibility.Element)
}

// external API is thread safe
final class MessagesController {
    private let app: NSRunningApplication
    let elements: MessagesAppElements

    private var lifecycleConveyor: RunLoopConveyor<ConveyorEvent>?
    private var lifecycleEventsTask: Task<Void, Never>?

    var cachedDatabase: IMDatabase?
    private var lifecycleObserver: LifecycleObserver
    private var lastOpenedThreadID: String?
    private var activityObservationCache = ThreadActivityObservationCache()

    private var windowCoordinator: WindowCoordinator
    private let keyPresser: KeyPresser
    let contacts = Contacts()
    private var reportErrorMessage: ((_ txt: String) -> Void)?

    let occlusionMonitor = OcclusionMonitor()

    // without expanding splitter, thread cells will not have custom ax actions (on monterey at least)
    private func expandSplitter() async throws {
        if try await elements.conversationsList.size().width < 99 { // width is 94 when in compact mode
            try await elements.splitter.increment()
        }
    }

    private func resetWindow() async {
        try? await elements.searchField.cancel()
        try? await expandSplitter()
        _ = try? await closeReplyTranscriptView()
    }

    @discardableResult
    static func openDeepLink(
        _ deepLink: MessagesDeepLink,
        activating: Bool = false,
        hiding: Bool = true,
        targeting app: NSRunningApplication? = nil
    ) async throws -> NSRunningApplication {
        try Task.checkCancellation()
        let url = try deepLink.url()
        let shouldHide = hiding && Defaults.shouldCoordinateWindow
        logDeepLinkOpen(url, activating: activating, hiding: shouldHide)
        if Preferences.useSecondaryMessagesInstance, let app {
            try MessagesInstanceTarget.sendDeepLink(url, to: app)
            if activating {
                app.activate()
            }
            // The window coordinator owns visibility during automation.
            return app
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activating
        configuration.hides = shouldHide
        // Wait for delivery before allowing another automation to select a thread.
        return try await NSWorkspace.shared.open(url, configuration: configuration)
    }

    private static func logDeepLinkOpen(_ url: URL, activating: Bool, hiding: Bool) {
        #if DEBUG
        let builtForDebugging = true
        #else
        let builtForDebugging = false
        #endif
        if Defaults.deepLinkTracingPII || builtForDebugging {
            log.debug("🚀 OPENING DEEP LINK: \(url) (activating? \(activating), hiding? \(hiding))")
        } else {
            log.debug("🚀 OPENING DEEP LINK (activating? \(activating), hiding? \(hiding))")
        }
    }

    private static func launchMessages(activating: Bool) async throws -> NSRunningApplication {
        try Task.checkCancellation()
        let applicationURL = try NSWorkspace.shared.urlForApplication(withBundleIdentifier: messagesBundleID)
            .orThrow(ErrorMessage("Could not find Messages.app via LaunchServices"))

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activating
        configuration.hides = Defaults.shouldCoordinateWindow
        log.debug("🚀 OPENING MESSAGES (activating? \(activating), hiding? \(configuration.hides))")
        return try await NSWorkspace.shared.openApplication(at: applicationURL, configuration: configuration)
    }

    @discardableResult
    private func openDeepLink(
        _ deepLink: MessagesDeepLink,
        activating: Bool = false,
        hiding: Bool = true
    ) async throws -> NSRunningApplication {
        lastOpenedThreadID = nil
        let app = try await Self.openDeepLink(deepLink, activating: activating, hiding: hiding, targeting: app)
        if let targetThreadID = deepLink.targetThreadID {
            lastOpenedThreadID = targetThreadID
        }
        return app
    }

    func isSameContact(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        if a == b { return true }
        guard let contacts else { return false }
        return !contacts.fetchIDs(for: a).isDisjoint(with: contacts.fetchIDs(for: b))
    }

    private func getToFieldAddresses() async -> [String]? {
        let desc = try? await elements.toFieldPopupButton.localizedDescription()
        // unknown if other locales also use , as a separator
        return desc?.split(separator: ",").reversed().map { String($0).trimmingCharacters(in: .whitespaces) }
    }

    private func isComposeThreadSelected() async -> Bool {
        (try? await elements.toFieldPopupButton) != nil
    }

    private func isDeepLinkBodyApplied(_ deepLink: MessagesDeepLink?) async -> Bool {
        guard let expectedBody = deepLink?.body, !expectedBody.isEmpty else { return true }
        guard let field = try? await elements.messageBodyField,
              let value = try? messageFieldValue(field),
              !value.isEmpty
        else { return false }
        if value == expectedBody { return true }
        let atCount = expectedBody.filter { $0 == "@" }.count
        guard atCount > 0,
              value.count >= expectedBody.count - atCount,
              value.count <= expectedBody.count
        else { return false }
        return value.replacingOccurrences(of: "@", with: "") == expectedBody.replacingOccurrences(of: "@", with: "")
    }

    // ignores the service (SMS or iMessage) and matches contact identifiers since it's merged in the UI
    private func assertSelectedThread(
        threadID: String,
        since beganEnsuringThreadSelection: Date = Date(),
        labels threadLabels: Set<String>? = nil,
        deepLink: MessagesDeepLink? = nil,
        resolveTranscriptContext: () -> TranscriptVerificationContext? = { nil },
        transcriptCache: TranscriptVerificationCache = TranscriptVerificationCache()
    ) async throws {
        let hashedThreadID = Hasher.thread.tokenizeRemembering(pii: threadID)
        guard Defaults.imessage.bool(forKey: DefaultsKeys.misfirePrevention) else {
            log.debug("NOT ensuring selected thread, misfire prevention is off: \(hashedThreadID)")
            return
        }

        let (_, _, addressToMatch) = try splitThreadID(threadID).orThrow(ErrorMessage("invalid threadID"))

        if Defaults.misfirePreventionTracing {
            log.debug("ensuring selected thread: \(hashedThreadID)")
        }

        func assertSelectedThreadViaLastChange(of date: Protected<Date?>, type: String, emoji: String) throws {
            guard let lastChange = date.read() else {
                throw ErrorMessage("misfire prevention: \(type) hasn't changed at all")
            }

            let waitingTime = "\((Date().timeIntervalSince(beganEnsuringThreadSelection) * 1000).rounded())ms"
            guard lastChange > beganEnsuringThreadSelection else {
                throw ErrorMessage("misfire prevention: \(type) hasn't changed yet since we started (\(beganEnsuringThreadSelection.iso8601Formatted)) (waited \(waitingTime) so far)")
            }

            log.debug("misfire prevention: \(emoji) \(type) changed \(lastChange.iso8601Formatted) (waited \(waitingTime) overall)")
        }

        var attempt = 0
        var hasLoggedAboutStrategy = false
        var lastTranscriptCheck: Date?

        try await retry(withTimeout: 1.2, interval: 0.05) {
            attempt += 1
            do {
                let strategy = Defaults.imessage.string(forKey: DefaultsKeys.misfirePreventionFallbackStrategy)
                if Defaults.misfirePreventionTracing, !hasLoggedAboutStrategy {
                    log.debug("misfire prevention: using strategy \"\(strategy ?? "<nil>")\"")
                    hasLoggedAboutStrategy = true
                }

                switch strategy {
                case "title-prediction":
                    // TODO: when contacts details change, iMessage might not update the window title immediately.
                    // TODO: to resolve this, perhaps try jiggling the selection around if the title doesn't match
                    guard let windowTitle = try? await elements.mainWindow.title() else {
                        throw ErrorMessage("misfire prevention: couldn't read window title")
                    }

                    return try assertSelectedThreadByPredictingWindowTitle(desiredChatGUID: threadID, currentWindowTitle: windowTitle)
                case "focus-waiter":
                    // wait until Accessibility posts a notification staging that the focused element has changed.
                    try assertSelectedThreadViaLastChange(of: lifecycleObserver.lastFocusedUIElementChange, type: "focus", emoji: "👆")
                case "layout-waiter":
                    // wait until Accessibility posts a notification stating that the layout has changed.
                    // this happens very frequently, for example after changing the active chat (what we specifically want to know about)
                    // or even scrolling the chat list
                    try assertSelectedThreadViaLastChange(of: lifecycleObserver.lastLayoutChange, type: "layout", emoji: "📐")
                default:
                    var sleepInterval = Defaults.imessage.double(forKey: DefaultsKeys.misfirePreventionSleepInterval)
                    if sleepInterval <= 0.0 { sleepInterval = 0.5 }
                    log.warning("misfire prevention: no fallback strategy specified; sleeping for \(sleepInterval)s instead")
                    try await Task.sleep(forTimeInterval: sleepInterval)
                }
            } catch {
                if attempt > 5 { // 250ms
                    if let addresses = await getToFieldAddresses(), addresses.contains(where: { isSameContact($0, addressToMatch) }) {
                        log.error("assertSelectedThread: resorted to fallback in order to assert selection")
                        return
                    }
                    if await messagesSelected(threadID, labels: threadLabels, recordedBeforeOpening: true) {
                        log.warning("assertSelectedThread: Messages has the chat selected, accepting it without a change")
                        return
                    }
                    if await isDeepLinkBodyApplied(deepLink),
                       lastTranscriptCheck.map({ Date().timeIntervalSince($0) >= 0.2 }) ?? true,
                       let context = resolveTranscriptContext() {
                        lastTranscriptCheck = Date()
                        if await verifyTranscriptSelection(context: context, deepLink: deepLink, cache: transcriptCache) == .matched {
                            log.warning("assertSelectedThread: Messages transcript matches the chat, accepting it without a change")
                            return
                        }
                    }
                }

                throw error
            }
        }
    }

    private func openThread(_ threadID: String) async throws {
        try? await self.clearTypingStatus()
        try await selectThread(threadID)
    }

    @discardableResult
    private func selectThread(_ threadID: String) async throws -> Bool {
        let rowVerified = try await openAndWaitForSelection(try MessagesDeepLink(threadID: threadID, body: nil), threadID: threadID)
        return try await selectExistingThreadIfComposing(threadID) ?? rowVerified
    }

    private func selectExistingThreadIfComposing(_ threadID: String) async throws -> Bool? {
        guard let selectedCell = await elements.selectedThreadCell, selectedCell.isInViewport,
              try threadCellAction(threadCell: selectedCell, action: .delete) == nil
        else { return nil }
        return try await openAndWaitForSelection(try MessagesDeepLink(existingThreadID: threadID), threadID: threadID)
    }

    private static let messagesAppName = FileManager.default.displayName(atPath: "/System/Applications/Messages.app")
        .replacingOccurrences(of: ".app", with: "")
        .collapsingWhitespace

    private struct ConversationSelection: Equatable {
        private static let conversationStates = Set(LocalizedStrings.conversationStates.map(\.collapsingWhitespace))

        var rowLabel: String?
        var windowTitle: String?
        var isComposing = false

        var rowName: String? {
            guard var parts = rowLabel?.components(separatedBy: ", ") else { return nil }
            while parts.count > 1, Self.conversationStates.contains(parts[parts.count - 1]) {
                parts.removeLast()
            }
            return parts.joined(separator: ", ")
        }
    }

    private func currentSelection() async -> ConversationSelection {
        let windowTitle = (try? await elements.mainWindow.title())?.collapsingWhitespace
        guard let row = await elements.selectedThreadCell else {
            return ConversationSelection(windowTitle: windowTitle)
        }
        let rowLabel = ((try? row.attribute(Accessibility.Names.AttributeName<[String]>("AXUserInputLabels"))().first)
            ?? (try? row.localizedDescription()))?.collapsingWhitespace
        let isComposing = row.isInViewport && (try? threadCellAction(threadCell: row, action: .delete)) == nil
        return ConversationSelection(rowLabel: rowLabel, windowTitle: windowTitle, isComposing: isComposing)
    }

    private func selection(_ selection: ConversationSelection, matches labels: Set<String>) -> Bool {
        guard let windowTitle = selection.windowTitle, let rowLabel = selection.rowLabel else { return false }
        let rowName = selection.rowName ?? rowLabel
        func phoneDigits(_ string: String) -> String? {
            let digits = string.filter(\.isNumber)
            return digits.count >= 7 ? digits : nil
        }
        let labelDigits = Set(labels.compactMap(phoneDigits))
        func namesThread(_ name: String) -> Bool {
            [name, name.components(separatedBy: ": ").last ?? name].contains { candidate in
                labels.contains(candidate) || phoneDigits(candidate).map(labelDigits.contains) == true
            }
        }
        let rowParts = rowLabel.components(separatedBy: ", ")
        let rowNamesThread = rowLabel == windowTitle || rowName == windowTitle
            || namesThread(rowLabel) || namesThread(rowName)
            || (rowParts.count == 2 && !rowParts[1].contains("&") && namesThread(rowParts[0]))
        return namesThread(windowTitle) && rowNamesThread
    }

    private func messagesRecordsSelection(of threadID: String) -> Bool {
        guard let selected = Defaults.lastSelectedItemIdentifier(),
              let semicolon = selected.firstIndex(of: ";"),
              let dash = selected[..<semicolon].lastIndex(of: "-")
        else { return false }
        let selectedGUID = String(selected[selected.index(after: dash)...])
        if selectedGUID == threadID { return true }
        guard let (service, type, id) = splitThreadID(threadID),
              let (selectedService, selectedType, selectedID) = splitThreadID(selectedGUID)
        else { return false }
        return selectedType == type && selectedID == id && (selectedService == "any" || service == "any")
    }

    private func messagesSelected(_ threadID: String, labels: Set<String>?, recordedBeforeOpening: Bool) async -> Bool {
        guard messagesRecordsSelection(of: threadID) else { return false }
        guard recordedBeforeOpening else { return true }
        let now = await currentSelection()
        guard let labels else { return now.rowLabel == nil || now.rowLabel == now.windowTitle || now.rowName == now.windowTitle }
        let namesMatch = [now.windowTitle, now.rowLabel, now.rowName].contains { name in
            name.map { selection(ConversationSelection(rowLabel: $0, windowTitle: $0), matches: labels) } == true
        }
        return namesMatch || showsOneConversation(now)
    }

    private func showsOneConversation(_ selection: ConversationSelection) -> Bool {
        guard !selection.isComposing, let windowTitle = selection.windowTitle,
              !windowTitle.isEmpty, windowTitle != Self.messagesAppName
        else { return false }
        return selection.rowLabel == nil || selection.rowLabel == windowTitle || selection.rowName == windowTitle
    }

    private func logSelectionMismatch(
        threadID: String,
        labels: Set<String>?,
        recordedBeforeOpening: Bool,
        transcriptResult: TranscriptSelectionResult?
    ) async {
        let now = await currentSelection()
        let titleKind = switch now.windowTitle {
        case nil: "none"
        case "": "empty"
        case Self.messagesAppName: "app name"
        default: "chat"
        }
        let titlePredicted = labels.flatMap { set in now.windowTitle.map(set.contains) } ?? false
        let selectionMatches = labels.map { selection(now, matches: $0) } ?? false
        log.error("Messages didn't switch to the chat: title predicted=\(titlePredicted) selection matches=\(selectionMatches) last selected=\(messagesRecordsSelection(of: threadID)) recorded before opening=\(recordedBeforeOpening) title=\(titleKind) row=\(now.rowLabel != nil) row names title=\(now.rowLabel == now.windowTitle || now.rowName == now.windowTitle) composing=\(now.isComposing) transcript=\(transcriptResult?.rawValue ?? "skipped")")
    }

    private enum SelectionWaitMatch {
        case titleAndRow
        case transcript(rowVerified: Bool)
        case none
    }

    private func waitForSelection(
        of threadLabels: Set<String>?,
        awayFrom before: ConversationSelection,
        deepLink: MessagesDeepLink,
        openedAt: Date,
        resolveTranscriptContext: () -> TranscriptVerificationContext?,
        transcriptCache: TranscriptVerificationCache,
        preferRowMatch: Bool,
        timeout: TimeInterval = 1.5
    ) async -> (match: SelectionWaitMatch, transcriptResult: TranscriptSelectionResult?) {
        let deadline = Date().addingTimeInterval(timeout)
        var lastTranscriptCheck: Date?
        var lastCheckedTitle: String?
        var lastFocusSeen: Date?
        var lastTranscriptResult: TranscriptSelectionResult?
        var matchedDetailTitle: String?
        var matchedDetailSince: Date?

        repeat {
            let now = await currentSelection()
            if let threadLabels {
                if selection(now, matches: threadLabels) { return (.titleAndRow, lastTranscriptResult) }
                if now.rowLabel == nil, let windowTitle = now.windowTitle,
                   selection(ConversationSelection(rowLabel: windowTitle, windowTitle: windowTitle), matches: threadLabels) {
                    return (.titleAndRow, lastTranscriptResult)
                }
            } else if now.rowName != before.rowName, let windowTitle = now.windowTitle,
                      !windowTitle.isEmpty, windowTitle != Self.messagesAppName,
                      now.rowLabel == nil || now.rowLabel == windowTitle || now.rowName == windowTitle || windowTitle != before.windowTitle {
                return (.titleAndRow, lastTranscriptResult)
            }
            if now.isComposing, now != before { return (.titleAndRow, lastTranscriptResult) }

            let hasChatWindow = !now.isComposing
                && now.windowTitle?.isEmpty == false
                && now.windowTitle != Self.messagesAppName
            if hasChatWindow, let windowTitle = now.windowTitle {
                if matchedDetailTitle == windowTitle {
                    if now.rowLabel != nil, showsOneConversation(now) {
                        return (.transcript(rowVerified: true), .matched)
                    }
                    if let matchedDetailSince, Date().timeIntervalSince(matchedDetailSince) >= 0.35 {
                        return (.transcript(rowVerified: false), .matched)
                    }
                } else {
                    matchedDetailTitle = nil
                    matchedDetailSince = nil
                    let currentTime = Date()
                    let focusDate = lifecycleObserver.lastFocusedUIElementChange.read()
                    let focusChangedSinceOpen = focusDate.map { $0 > openedAt } ?? false
                    let titleChangedFromBefore = windowTitle != before.windowTitle
                    let readyForTranscriptCheck = focusChangedSinceOpen
                        || titleChangedFromBefore
                        || currentTime.timeIntervalSince(openedAt) >= 0.25
                    if readyForTranscriptCheck {
                        let focusAdvanced = focusChangedSinceOpen && focusDate != lastFocusSeen
                        let titleChanged = windowTitle != lastCheckedTitle
                        let intervalElapsed = lastTranscriptCheck.map { currentTime.timeIntervalSince($0) >= 0.15 } ?? true
                        if focusAdvanced || titleChanged || intervalElapsed,
                           let context = resolveTranscriptContext() {
                            lastTranscriptCheck = currentTime
                            lastCheckedTitle = windowTitle
                            lastFocusSeen = focusDate
                            let result = await verifyTranscriptSelection(context: context, deepLink: deepLink, cache: transcriptCache)
                            lastTranscriptResult = result
                            if result == .matched {
                                let rowVerified = now.rowLabel != nil && showsOneConversation(now)
                                if rowVerified || !preferRowMatch {
                                    return (.transcript(rowVerified: rowVerified), result)
                                }
                                matchedDetailTitle = windowTitle
                                matchedDetailSince = currentTime
                            }
                        }
                    }
                }
            } else {
                matchedDetailTitle = nil
                matchedDetailSince = nil
            }

            try? await Task.sleep(forTimeInterval: 0.02)
        } while Date() < deadline

        if let matchedDetailTitle {
            let now = await currentSelection()
            if now.windowTitle == matchedDetailTitle, !now.isComposing {
                let rowVerified = now.rowLabel != nil && showsOneConversation(now)
                return (.transcript(rowVerified: rowVerified), .matched)
            }
        }

        let now = await currentSelection()
        if !now.isComposing, now.windowTitle?.isEmpty == false, now.windowTitle != Self.messagesAppName,
           let context = resolveTranscriptContext() {
            let result = await verifyTranscriptSelection(context: context, deepLink: deepLink, cache: transcriptCache)
            lastTranscriptResult = result
            if result == .matched {
                let rowVerified = now.rowLabel != nil && showsOneConversation(now)
                return (.transcript(rowVerified: rowVerified), result)
            }
        }

        return (.none, lastTranscriptResult)
    }

    @discardableResult
    private func openAndWaitForSelection(_ deepLink: MessagesDeepLink, threadID: String, reopening: Bool = true) async throws -> Bool {
        guard Defaults.imessage.bool(forKey: DefaultsKeys.misfirePrevention) else {
            try await openDeepLink(deepLink)
            return true
        }
        let threadLabels = (try? predictWindowTitles(forChatGUID: threadID)).map { Set($0.map(\.collapsingWhitespace)) }
        let before = await currentSelection()
        let recordedBeforeOpening = messagesRecordsSelection(of: threadID)
        var openedAt = Date()
        try await openDeepLink(deepLink)

        var resolvedContext: TranscriptVerificationContext?
        var builtContext = false
        let resolveContext: () -> TranscriptVerificationContext? = {
            if !builtContext {
                builtContext = true
                resolvedContext = self.makeTranscriptVerificationContext(threadID: threadID, deepLink: deepLink)
            }
            return resolvedContext
        }
        let transcriptCache = TranscriptVerificationCache()

        func accept(_ match: SelectionWaitMatch, deepLink activeLink: MessagesDeepLink, openedAt start: Date) async throws -> Bool? {
            switch match {
            case .titleAndRow:
                try await assertSelectedThread(
                    threadID: threadID,
                    since: start,
                    labels: threadLabels,
                    deepLink: activeLink,
                    resolveTranscriptContext: resolveContext,
                    transcriptCache: transcriptCache
                )
                return true
            case let .transcript(rowVerified):
                log.debug("Messages selected the chat via transcript verification (rowVerified=\(rowVerified))")
                try await assertSelectedThread(
                    threadID: threadID,
                    since: start,
                    labels: threadLabels,
                    deepLink: activeLink,
                    resolveTranscriptContext: resolveContext,
                    transcriptCache: transcriptCache
                )
                return rowVerified
            case .none:
                return nil
            }
        }

        if threadLabels == nil, recordedBeforeOpening,
           before.rowLabel == nil || before.rowLabel == before.windowTitle || before.rowName == before.windowTitle {
            try await assertSelectedThread(
                threadID: threadID,
                since: openedAt,
                deepLink: deepLink,
                resolveTranscriptContext: resolveContext,
                transcriptCache: transcriptCache
            )
            return true
        }

        var (waitMatch, lastTranscriptResult) = await waitForSelection(
            of: threadLabels,
            awayFrom: before,
            deepLink: deepLink,
            openedAt: openedAt,
            resolveTranscriptContext: resolveContext,
            transcriptCache: transcriptCache,
            preferRowMatch: reopening
        )

        var didReopen = false
        if case .transcript(rowVerified: false) = waitMatch, reopening {
            log.warning("Messages selected the chat transcript without matching sidebar row, reopening it by chat id")
            didReopen = true
            openedAt = Date()
            let reopenLink = try MessagesDeepLink(existingThreadID: threadID)
            try await openDeepLink(reopenLink)
            let (reopenMatch, reopenResult) = await waitForSelection(
                of: threadLabels,
                awayFrom: before,
                deepLink: reopenLink,
                openedAt: openedAt,
                resolveTranscriptContext: resolveContext,
                transcriptCache: transcriptCache,
                preferRowMatch: true
            )
            lastTranscriptResult = reopenResult ?? lastTranscriptResult
            if let verified = try await accept(reopenMatch, deepLink: reopenLink, openedAt: openedAt) {
                return verified
            }
        } else if let verified = try await accept(waitMatch, deepLink: deepLink, openedAt: openedAt) {
            return verified
        }

        if let threadLabels {
            if await !messagesSelected(threadID, labels: threadLabels, recordedBeforeOpening: recordedBeforeOpening) {
                guard reopening, !didReopen else {
                    await logSelectionMismatch(threadID: threadID, labels: threadLabels, recordedBeforeOpening: recordedBeforeOpening, transcriptResult: lastTranscriptResult)
                    throw ErrorMessage("Messages didn't switch to the chat")
                }
                log.warning("Messages didn't select the chat, reopening it by chat id")
                didReopen = true
                openedAt = Date()
                let reopenLink = try MessagesDeepLink(existingThreadID: threadID)
                try await openDeepLink(reopenLink)
                (waitMatch, lastTranscriptResult) = await waitForSelection(
                    of: threadLabels,
                    awayFrom: before,
                    deepLink: reopenLink,
                    openedAt: openedAt,
                    resolveTranscriptContext: resolveContext,
                    transcriptCache: transcriptCache,
                    preferRowMatch: true
                )
                if let verified = try await accept(waitMatch, deepLink: reopenLink, openedAt: openedAt) {
                    return verified
                }
                guard await messagesSelected(threadID, labels: threadLabels, recordedBeforeOpening: recordedBeforeOpening) else {
                    await logSelectionMismatch(threadID: threadID, labels: threadLabels, recordedBeforeOpening: recordedBeforeOpening, transcriptResult: lastTranscriptResult)
                    throw ErrorMessage("Messages didn't switch to the chat")
                }
            }
            log.warning("Messages selected the chat, but its title or row didn't match the predicted names")
            let now = await currentSelection()
            return now.rowLabel != nil && showsOneConversation(now)
                && (recordedBeforeOpening || now.rowLabel != before.rowLabel || now.windowTitle != before.windowTitle)
        }

        let now = await currentSelection()
        if messagesRecordsSelection(of: threadID),
           now.rowLabel == nil || now.rowLabel == now.windowTitle || now.rowName == now.windowTitle {
            return true
        }
        guard reopening, !didReopen else {
            await logSelectionMismatch(threadID: threadID, labels: nil, recordedBeforeOpening: recordedBeforeOpening, transcriptResult: lastTranscriptResult)
            throw ErrorMessage("Messages didn't switch to the chat")
        }
        log.warning("Messages didn't visibly switch chats, reopening the chat by id")
        openedAt = Date()
        let reopenLink = try MessagesDeepLink(existingThreadID: threadID)
        try await openDeepLink(reopenLink)
        (waitMatch, lastTranscriptResult) = await waitForSelection(
            of: nil,
            awayFrom: before,
            deepLink: reopenLink,
            openedAt: openedAt,
            resolveTranscriptContext: resolveContext,
            transcriptCache: transcriptCache,
            preferRowMatch: true
        )
        if let verified = try await accept(waitMatch, deepLink: reopenLink, openedAt: openedAt) {
            return verified
        }
        await logSelectionMismatch(threadID: threadID, labels: nil, recordedBeforeOpening: recordedBeforeOpening, transcriptResult: lastTranscriptResult)
        throw ErrorMessage("Messages didn't switch to the chat")
    }

    init(windowCoordinator suppliedCoordinator: WindowCoordinator? = nil, reportErrorMessage: @escaping (_ txt: String) -> Void) async throws {
        self.reportErrorMessage = reportErrorMessage
        guard await MacPermissions.isAccessibilityTrustedPromptingOncePerLoss() else {
            try Task.checkCancellation()
            throw MessagesControlPermissionError()
        }

        let coordinator = try suppliedCoordinator ?? getBestWindowCoordinator()
        windowCoordinator = coordinator
        let launchedNewApplication: Bool

        if Preferences.useSecondaryMessagesInstance {
            log.info("launching secondary messages instance...")
            app = try await MessagesInstanceTarget.launchSecondaryInstance(
                initialDeepLink: MessagesDeepLink.compose.url(),
                activating: false,
                hiding: false
            )
            launchedNewApplication = true
        } else {
            let messagesApps = NSRunningApplication.runningApplications(withBundleIdentifier: messagesBundleID)
            if let existingApp = try MessagesInstanceTarget.primaryInstance(in: messagesApps) {
                log.info("reusing existing messages...")
                app = existingApp
                launchedNewApplication = false
            } else {
                log.info("launching messages...")
                app = try await Self.launchMessages(activating: true)
                launchedNewApplication = true
            }
        }

        let selectedApp = app
        await MainActor.run {
            coordinator.app = selectedApp
        }

        do {
            try await selectedApp.waitForLaunch()
        } catch {
            // A partially initialized controller cannot clean up in deinit.
            if launchedNewApplication { selectedApp.terminate() }
            try? coordinator.dispose()
            throw error
        }

        elements = MessagesAppElements(runningApp: selectedApp, openDeepLink: { deepLink in
            try await Self.openDeepLink(deepLink, targeting: selectedApp)
        })

        keyPresser = KeyPresser(pid: selectedApp.processIdentifier)

        let observer = LifecycleObserver()
        lifecycleObserver = observer
        do {
            if Defaults.shouldCoordinateWindow { try windowCoordinator.prepareAfterLaunch() }
            setUpLifecycleConveyor(with: lifecycleObserver)

            guard await isValid else {
                // Diagnostics must remain passive; mainWindow can reopen the app.
                let frameValid = elements.getMainWindow()?.isFrameValid ?? false
                throw ErrorMessage("""
Initialized MessagesController in an invalid state:
appTerminated=\(app.isTerminated)
mwFrameValid=\(frameValid)
isMessagesAppResponsive=\(isMessagesAppResponsive)
""")
            }
            await resetWindow()
            if Defaults.shouldCoordinateWindow {
                try await windowCoordinator.automationDidComplete()
            }
        } catch WindowCoordinatorError.instanceInUse {
            dispose(terminateApp: Preferences.useSecondaryMessagesInstance)
            throw WindowCoordinatorError.instanceInUse
        } catch {
            dispose()
            throw error
        }
    }

    func setUpLifecycleConveyor(with observer: LifecycleObserver) {
        let thread = RunLoopConveyor<ConveyorEvent>(name: "IMessage Lifecycle RunLoop", oneTimeInitialization: { rlt in
            guard !self.isDisposed.read(), !rlt.isCancelled, !self.app.isTerminated else { return }
            do {
                try observer.beginObserving(app: self.elements.app)
            } catch {
                log.error("unable to perform initial observation of app: \(error)")
            }
            do {
                // Avoid the lane's window cache on the lifecycle thread.
                let window = try self.elements.getMainWindow().orThrow(ErrorMessage("main window not found"))
                try observer.beginObserving(window: window)
            } catch {
                log.error("unable to perform initial observation of main window: \(error)")
            }

            // this task doesn't run on the thread with the run loop
            let eventsTask = Task.detached { [weak self] in
                func appStatus(_ app: NSRunningApplication) -> String {
                    "finishedLaunching=\(app.isFinishedLaunching), active=\(app.isActive), hidden=\(app.isHidden), terminated=\(app.isTerminated)"
                }

                func debuggingStatus() -> String {
                    guard let self else { return "<controller deallocated>" }
                    guard !self.isDisposed.read(), !self.app.isTerminated else { return "<disposed or terminated>" }

                    do {
                        guard let window = self.elements.getMainWindow() else { return "<no main window>" }
                        let frame = try window.frame()
                        let position = try window.position()
                        return "\(appStatus(self.app)), AXframe=\(frame), AXpos=\(position)"
                    } catch {
                        return "<failed to query: \(error)>"
                    }
                }

                for await event in observer.events.subscribe() {
                    guard let self, !Task.isCancelled, !self.isDisposed.read(), !self.app.isTerminated else { return }
                    func printLifecycle(event: String) {
                        lifecycleLog.info("@@ AX: \(event) [\(debuggingStatus())]")
                    }

                    switch event {
                    case .appActivated:
                        printLifecycle(event: "APP activated")
                        self.activateMessages()
                    case .appDeactivated:
                        printLifecycle(event: "APP deactivated")
                        self.deactivateMessages()
                    case .appHidden: printLifecycle(event: "APP hidden")
                    case .appShown: printLifecycle(event: "APP shown")
                    case .anyObservedWindowMoved: printLifecycle(event: "WINDOW moved")
                    case .anyObservedWindowResized: printLifecycle(event: "WINDOW resized")
                    case .focusedUIElementChanged:
                        lifecycleLog.info("@@ AX: FOCUSED UI ELEMENT changed [\(appStatus(self.app))]")
                        #if DEBUG
                        var focusedDescription = ""
                        try? self.elements.app.focusedElement().dumpXML(to: &focusedDescription, shallow: true)
                        lifecycleLog.info("@@ AX: FOCUSED: \(focusedDescription)")
                        #endif
                    case .windowCreated:
                        do {
                            printLifecycle(event: "WINDOW created")
                            // Refresh window observations without touching the lane's cache.
                            let window = try self.elements.getMainWindow().orThrow(ErrorMessage("main window not found"))
                            rlt.enqueue(.observeWindow(window: window))
                        } catch {
                            log.error("fetching mainWindow failed", error: error)
                        }
                    }
                }
            }
            self.isDisposed.withLock { disposed in
                // Disposal may have raced with observer setup.
                if disposed { eventsTask.cancel() }
                else { self.lifecycleEventsTask = eventsTask }
            }
        }, handlingWorkItemsWithinRunLoop: { [weak self] event in
            guard let self, !self.isDisposed.read(), !self.app.isTerminated else { return }
            guard case let .observeWindow(window) = event else { return }
            do {
                // swift gives a concurrency warning for capturing `observer` here but it
                // doesn't know that it's only ever touched from the runloop
                // thread (which this closure executes on)
                try observer.beginObserving(window: window)
            } catch {
                log.error("can't observe window \(window) in response to posted work item: \(error)")
            }
        })

        thread.qualityOfService = .userInteractive
        thread.start()
        self.lifecycleConveyor = thread
    }

    var isMessagesAppResponsive: Bool {
        (try? Process.isUnresponsive(app.processIdentifier)) == false
    }

    var isValid: Bool {
        get async {
            guard !isDisposed.read(), !app.isTerminated else { return false }
            return (try? await elements.mainWindow.isFrameValid) != nil && isMessagesAppResponsive
        }
    }

    func withAutomation<T>(_ operation: () async throws -> T) async throws -> T {
        log.info("withAutomation: preparing")
        cancelReplyTranscriptViewTask?.cancel()
        log.debug("withAutomation: making the app automatable")

        var prepared = false
        let result = await Result {
            if Defaults.shouldCoordinateWindow {
                if Defaults.shouldSuppressMessagesDock {
                    do { try await windowCoordinator.suppressDockPresence() }
                    catch { log.error("failed to hide Messages from Dock: \(error)") }
                }
                try windowCoordinator.prepareForAutomation()
                if let mainWindow = elements.getMainWindow() {
                    try await windowCoordinator.makeAutomatable(mainWindow)
                }
            }
            prepared = true
            return try await operation()
        }

        log.info("withAutomation: finished")
        if prepared {
            await automationDidComplete()
            // todo: this can be optimized by scheduling only after we trigger open the rtv instead of after each automation
            scheduleCancelReplyTranscriptView()
        }

        return try result.get()
    }

    private func automationDidComplete() async {
        guard Defaults.shouldCoordinateWindow else { return }
        do {
            try await windowCoordinator.automationDidComplete()
        } catch {
            log.error("failed to call automationDidComplete on window coordinator: \(String(reflecting: error))")
        }
    }

    private var cancelReplyTranscriptViewTask: Task<Void, Never>?

    private func scheduleCancelReplyTranscriptView() {
        // Clear the inherited lane token before enqueueing delayed cleanup.
        cancelReplyTranscriptViewTask = Task.detached { [weak self] in
            do {
                try await Task.sleep(forTimeInterval: 1.5)
                try await PlatformAPI.runOnMessagesControllerLane { [weak self] in
                    try Task.checkCancellation()
                    guard let self, !self.isDisposed.read(), !self.app.isTerminated else { return }
                    try await closeReplyTranscriptView()
                }
            } catch is CancellationError {
                return
            } catch {
                log.error("failed to close reply transcript view after automation: \(String(reflecting: error))")
            }
        }
    }

    private func messageAction(messageCell: Accessibility.Element, action: MessageAction) throws -> Accessibility.Action {
        // [press, AXScrollToVisible, show menu, Escape, scroll left by a page, scroll right by a page, React, Reply, Copy]
        // ["AXPress", "AXScrollToVisible", "AXShowMenu", "AXCancel", "AXScrollLeftByPage", "AXScrollRightByPage", "Name:React\nTarget:0x0\nSelector:(null)", "Name:Reply\nTarget:0x0\nSelector:(null)", "Name:Copy\nTarget:0x0\nSelector:(null)"]
        // non-AX actions are [React, Reply, Copy, Pin]
        // Pin is missing for non-links / Big Sur
        let allActions = try messageCell.supportedActions()
        return try allActions.first(where: { candidate in action.localizedTitles.contains { candidate.name.value.hasPrefix("Name:\($0)") } })
            .orThrow(ErrorMessage("MessageAction.\(action) not found"))
    }

    private func directReactionAction(messageCell: Accessibility.Element, reaction: Reaction) throws -> Accessibility.Action? {
        if case let .custom(emoji) = reaction {
            return try messageCell.supportedActions().first { action in
                guard let title = customActionTitle(action) else { return false }
                return CharacterPickerSearch.matchesExact(emoji, title)
            }
        }
        return try customMessageAction(messageCell: messageCell, named: reaction.directActionTitle)
    }

    private func customActionTitle(_ action: Accessibility.Action) -> String? {
        let value = action.name.value
        guard value.hasPrefix("Name:"), let newline = value.firstIndex(of: "\n") else { return nil }
        return String(value[value.index(value.startIndex, offsetBy: 5)..<newline])
    }

    private func customMessageAction(messageCell: Accessibility.Element, named actionTitle: String) throws -> Accessibility.Action? {
        let actionName = "Name:\(actionTitle)"
        return try messageCell.supportedActions().first {
            $0.name.value.hasPrefix("\(actionName)\n")
        }
    }

    private func openReactionPicker(messageCell: Accessibility.Element) async throws {
        let reactAction = try messageAction(messageCell: messageCell, action: .react)
        try reactAction() // performing this 2x will close reaction view

        if isSequoiaOrUp { // wait for animation
            try await Task.sleep(forTimeInterval: 0.75)
        }
    }

    private func isTapbackPickerOpen() async -> Bool {
        (try? await elements.iOSContentGroupFirstChild.children().contains {
            let id = try? $0.identifier()
            return id == "TapbackPickerCollectionView" || id == "Sticker"
        }) ?? false
    }

    private func closeTapbackPicker() async {
        for _ in 0..<2 {
            guard !Task.isCancelled, await isTapbackPickerOpen() else { return }
            try? keyPresser.escape()
            do {
                try await retry(withTimeout: 0.5, interval: 0.05) { () async throws in
                    if await isTapbackPickerOpen() {
                        throw ErrorMessage("tapback picker still open")
                    }
                }
                return
            } catch is CancellationError {
                return
            } catch {}
        }
    }

    private func isCharacterPickerPopoverOpen(popover: Accessibility.Element?) -> Bool {
        elements.focusedCharacterPickerSearchField != nil || (try? popover?.role()) != nil
    }

    private func closeCharacterPickerPopover(searchField: Accessibility.Element) async {
        let popover = try? searchField.parent()
        for _ in 0..<3 {
            guard !Task.isCancelled, isCharacterPickerPopoverOpen(popover: popover) else { return }
            if ((try? searchField.value()) as? String)?.isEmpty == false {
                try? searchField.value(assign: "")
                try? await Task.sleep(forTimeInterval: 0.05)
            }
            try? keyPresser.escape()
            do {
                try await retry(withTimeout: 0.5, interval: 0.05) { () async throws in
                    if isCharacterPickerPopoverOpen(popover: popover) {
                        throw ErrorMessage("emoji picker still open")
                    }
                }
                return
            } catch is CancellationError {
                return
            } catch {}
        }
    }

    private func clearStaleCharacterPickerSearch(searchField: Accessibility.Element) async throws {
        let hadQuery = ((try? searchField.value()) as? String)?.isEmpty == false
        if hadQuery {
            try searchField.value(assign: "")
        } else if (try? await elements.characterPickerTableRowCount(for: searchField)) != 1 {
            return
        }
        try await retry(withTimeout: 1.0, interval: 0.05) { () async throws in
            guard try await elements.characterPickerTableRowCount(for: searchField) != 1 else {
                throw ErrorMessage("emoji picker still showing previous search")
            }
        }
    }

    private func waitForCharacterPickerPopoverToClose(searchField: Accessibility.Element) async throws {
        let popover = try? searchField.parent()
        let deadline = Date().addingTimeInterval(0.5)
        while isCharacterPickerPopoverOpen(popover: popover) {
            try Task.checkCancellation()
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return }
            try await Task.sleep(forTimeInterval: min(0.05, remaining))
        }
    }

    private func closeReactionPickers(searchField: Accessibility.Element? = nil) async {
        if let openSearchField = searchField ?? elements.focusedCharacterPickerSearchField {
            await closeCharacterPickerPopover(searchField: openSearchField)
        }
        await closeTapbackPicker()
    }

    private func closeLingeringReactionPickers(before action: String) async {
        if let searchField = elements.focusedCharacterPickerSearchField {
            log.notice("Closing lingering emoji picker popover before \(action)")
            await closeReactionPickers(searchField: searchField)
        } else if await isTapbackPickerOpen() {
            if let searchField = await elements.openCharacterPickerSearchField {
                log.notice("Closing lingering emoji picker popover before \(action)")
                await closeReactionPickers(searchField: searchField)
            } else {
                log.notice("Closing lingering tapback picker overlay before \(action)")
                await closeTapbackPicker()
            }
        }
    }

    func closeReactionPickersIfOpen() async {
        try? await withAutomation {
            if let searchField = await elements.openCharacterPickerSearchField {
                log.notice("Closing lingering emoji picker popover")
                await closeReactionPickers(searchField: searchField)
            } else if await isTapbackPickerOpen() {
                log.notice("Closing lingering tapback picker overlay")
                await closeTapbackPicker()
            }
        }
    }

    private func openCustomEmojiReactionPicker(messageCell: Accessibility.Element) async throws {
        if let action = try customMessageAction(messageCell: messageCell, named: LocalizedStrings.addEmojiTapback) {
            try action()
            return
        }

        try await openReactionPicker(messageCell: messageCell)
        try await elements.addCustomEmojiReactionButton.press()
    }

    private func tapbackPickerButton(for reaction: Reaction, on: Bool) async throws -> Accessibility.Element? {
        let children = try await elements.tapbackPickerCollectionView.children()
        if let exact = children.first(where: {
            guard let identifier = try? $0.identifier() else { return false }
            return reaction.matches(tapbackIdentifier: identifier)
        }) {
            return exact
        }
        guard !on else { return nil }
        return children.first {
            guard let identifier = try? $0.identifier(),
                  (try? $0.isSelected()) == true
            else { return false }
            return reaction.matches(tapbackIdentifier: identifier, allowBaseFallback: true)
        }
    }

    private func completeSkinToneSelection(
        for emoji: Character,
        baseEmoji: Character,
        matchedExact: Bool,
        searchField: Accessibility.Element
    ) async throws {
        let popover = try? searchField.parent()
        let deadline = Date().addingTimeInterval(0.5)
        while true {
            try Task.checkCancellation()
            if let button = elements.skinTonePickerButton(for: emoji, baseEmoji: baseEmoji) {
                try button.press()
                return
            }
            if let twoPersonResult = elements.twoPersonSkinToneResult(for: baseEmoji) {
                try twoPersonResult.press()
                return
            }
            if !isCharacterPickerPopoverOpen(popover: popover) {
                if !matchedExact {
                    log.notice("Messages committed saved skin tone variant instead of requested \"\(emoji)\"")
                }
                return
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            try await Task.sleep(forTimeInterval: min(0.05, remaining))
        }
        if isCharacterPickerPopoverOpen(popover: popover) {
            log.notice("Skin tone picker buttons not found for \"\(emoji)\"; pressing Return for default variant")
            try keyPresser.return()
        }
    }

    private func threadCellAction(threadCell: Accessibility.Element, namePrefix: String) throws -> Accessibility.Action? {
        try threadCell.supportedActions().first { $0.name.value.hasPrefix("Name:\(namePrefix)") }
    }

    private func threadCellAction(threadCell: Accessibility.Element, action: ThreadAction) throws -> Accessibility.Action? {
        try threadCellAction(threadCell: threadCell, namePrefix: action.localized)
    }

    private func triggerThreadCellAction(threadCell: Accessibility.Element, action: ThreadAction) throws {
        let action = try threadCellAction(threadCell: threadCell, action: action)
            .orThrow(ErrorMessage("ThreadAction.\(action) not found"))
        try action()
    }

    private func triggerThreadCellAction(threadID: String, action: ThreadAction) async throws {
        let threadCell = try await scrollAndGetSelectedThreadCell(threadID: threadID)
        try triggerThreadCellAction(threadCell: threadCell, action: action)
    }

    private func selectNextThreadAndScroll() async throws {
        let selectedThreadCell = await elements.selectedThreadCell
        // ctrlTab() acts differently, has no effect?
        try keyPresser.commandRightBracket() // scrolls to next thread cell, rare edge case: won't work for the last item
        try await retry(withTimeout: 0.5, interval: 0.05) { () async throws in // wait for hotkey to switch threads
            let nextThreadCell = try await elements.selectedThreadCell.orThrow(ErrorMessage("selectedThreadCell nil"))
            if let selectedThreadCell, nextThreadCell == selectedThreadCell {
                throw ErrorMessage("diff thread not selected")
            }
        }
    }

    /*
     other approaches tried here:
     #1:
     1. select not-in-viewport thread by opening deep link
     2. close all windows
     3. open deep link, thread will be in viewport but only when `.withoutActivation` isn't included in options
     ofc can't use bc can't activate app

     #2:
     try elements.selectedThreadCell?.scrollToVisible()
     only works for thread cells that are slightly offscreen/fully visible and for thread cells whose reference was taken _when_ they were in viewport
     elements.selectedThreadCell is an invalid reference if selected cell is offscreen

     #3
     1. keyPresser.command1
     2. open and get compose cell
     3. open target thread
     4. triggerThreadCellAction(threadCell: composeCell, action: .delete) // scrolls to wanted thread
     */
    private func scrollAndGetSelectedThreadCell(threadID: String) async throws -> Accessibility.Element {
        #if DEBUG
        let startTime = Date()
        defer { log.debug("scrollAndGetSelectedThreadCell took \(startTime.timeIntervalSinceNow * -1000)ms") }
        #endif

        // we assume thread is already selected

        if let selectedCell = await elements.selectedThreadCell, selectedCell.isInViewport { return selectedCell }

        try await selectNextThreadAndScroll()
        try await openThread(threadID)

        let selectedCellAfterScroll = await elements.selectedThreadCell
        if let selectedCellAfterScroll, selectedCellAfterScroll.isInViewport { return selectedCellAfterScroll }

        let rows = (try? await elements.conversationsList.children()) ?? []
        let selectedRowIndex = selectedCellAfterScroll.flatMap(rows.firstIndex(of:)).map(String.init) ?? "not in list"
        let laidOutRows = rows.filter(\.isInViewport).count
        log.error("selected conversation row has no frame: row \(selectedRowIndex) of \(rows.count), \(laidOutRows) rows laid out")
        throw ErrorMessage("threadCell not found")
    }

    // performs `perform` while the Messages window is unhidden
    private func withActivation(
        openBefore: MessagesDeepLink?,
        threadID: String?,
        perform: () async throws -> Void
    ) async throws {
        if let openBefore {
            #if DEBUG
            let openBeforeURL = try openBefore.url()
            log.debug("withActivation: opening before performing: \(openBeforeURL.absoluteString)")
            #endif
            if let threadID {
                try await openAndWaitForSelection(openBefore, threadID: threadID, reopening: false)
            } else {
                try await openDeepLink(openBefore)
            }
        }

        try await perform()
    }

    private func withMessageCell(threadID: String, messageCell: MessageCell, action: (_ cell: Accessibility.Element) async throws -> Void) async throws {
        log.debug("withMessageCell (messageCell=\(messageCell))")

        let deepLink = MessagesDeepLink.message(
            guid: messageCell.messageGUID,
            partIndex: messageCell.partIndex,
            overlay: messageCell.overlay,
            threadID: threadID
        )

        // without closing reply transcript, non-overlay deep link won't select the message
        if !messageCell.overlay {
            _ = try? await closeReplyTranscriptView()
        }
        await closeLingeringReactionPickers(before: "selecting message cell")

        func currentMessageCell() async throws -> (cell: Accessibility.Element?, transcript: Accessibility.Element) {
            if messageCell.overlay {
                let transcript = try await elements.replyTranscriptView
                return (try MessagesAppElements.firstMessageCell(in: transcript), transcript)
            }
            let transcript = try await elements.transcriptView
            return (try MessagesAppElements.firstSelectedMessageCell(in: transcript), transcript)
        }
        let cellBeforeOpening = try? await currentMessageCell().cell

        try await withActivation(openBefore: deepLink, threadID: threadID) {
            // we don't close transcript view here because when reacting, closing it will undo the reaction
            // defer {
            //     if messageCell.overlay {
            //         // alt: try? sendKeyPress(key: CGKeyCode(kVK_Escape))
            //         try await closeReplyTranscriptViewAndWait()
            //     }
            // }
            if messageCell.overlay {
                try await waitUntilReplyTranscriptVisible()
            }
            var noMessageCell = false
            let found: (cell: Accessibility.Element, transcript: Accessibility.Element)?
            let acceptsCellBeforeOpeningAt = Date().addingTimeInterval(0.6)
            do {
                found = try await retry(withTimeout: 1, interval: 0.2) { () async throws -> (cell: Accessibility.Element, transcript: Accessibility.Element)? in
                    noMessageCell = false
                    let (selected, transcript) = try await currentMessageCell()
                    var cell = selected
                    if let content = messageCell.content {
                        let selectedMatches = content.target.kind == .text
                            && !content.hasDuplicateTargetNearby
                            && (selected.map { MessagesAppElements.isMessageCell($0, matching: content.target) } ?? false)
                        if !selectedMatches {
                            if let cellBeforeOpening, selected == cellBeforeOpening, Date() < acceptsCellBeforeOpeningAt {
                                throw ErrorMessage("message cell is still the one from before opening the message")
                            }
                            cell = try MessagesAppElements.messageCell(showing: content, in: transcript)
                        }
                    }
                    guard let cell else {
                        noMessageCell = true
                        throw ErrorMessage("message cell nil")
                    }
                    guard cell != cellBeforeOpening || Date() >= acceptsCellBeforeOpeningAt else {
                        throw ErrorMessage("message cell is still the one from before opening the message")
                    }
                    guard cell.isInViewport else { throw ErrorMessage("message cell not in viewport") }
                    return (cell, transcript)
                }
            } catch {
                if !(error is CancellationError), !Task.isCancelled,
                   let content = messageCell.content, !messageCell.overlay,
                   let transcript = try? await elements.transcriptView {
                    log.error("messageCell mismatch: \(MessagesAppElements.describeMessageCellMismatch(content: content, in: transcript))")
                }
                if messageCell.overlay, noMessageCell, let transcript = try? await elements.replyTranscriptView {
                    let names = MessagesAppElements.customActionNames(in: transcript)
                    log.error("no reply transcript cell has an action starting with \"\(LocalizedStrings.react)\", first cells' actions: \(String(describing: names))")
                }
                throw error
            }
            guard let (selected, transcript) = found else {
                throw ErrorMessage("Could not find message cell")
            }
            let targetCell: Accessibility.Element
            if messageCell.axOffset == 0 {
                targetCell = selected
            } else {
                targetCell = try MessagesAppElements.messageCell(atOffset: messageCell.axOffset, from: selected, in: transcript)
            }

            if let cellRole = messageCell.cellRole, let role = try? targetCell.role() {
                guard role == cellRole else {
                    log.debug("Expected cell role \(cellRole), got \(role)")
                    throw ErrorMessage("Cell role mismatch")
                }
            }
            if let cellID = messageCell.cellID, let id = try? targetCell.identifier() {
                guard id == cellID else {
                    log.debug("Expected cell id \(cellID), got \(id)")
                    throw ErrorMessage("Cell id mismatch")
                }
            }
            try await action(targetCell)
        }
    }

    func setReaction(
        threadID: String,
        messageCell: MessageCell,
        request: ReactionRequest,
        on: Bool,
        willPressRemoval: () -> Void
    ) async throws {
        let reaction = request.reaction
        let startTime = Date()
        defer { log.debug("setReaction took \(startTime.timeIntervalSinceNow * -1000)ms") }

        try await withAutomation {
            try await withMessageCell(threadID: threadID, messageCell: messageCell) {
                if !request.removesSelectedOnly, let directAction = try directReactionAction(messageCell: $0, reaction: reaction) {
                    try directAction()
                    return
                }

                if case .custom = reaction {
                    guard isSequoiaOrUp else { throw ErrorMessage("Custom emoji reactions are only supported on macOS 15 or later") }
                }

                var openedSearchField: Accessibility.Element?
                do {
                    if case let .custom(emoji) = reaction, on {
                        let search: CharacterPickerSearch
                        let supportsSkinToneVariants: Bool
                        do {
                            search = try CharacterPickerSearch(finding: emoji)
                            supportsSkinToneVariants = try EMFEmojiToken(character: search.baseEmoji).supportsSkinToneVariants
                        } catch {
                            throw ReactionSearchError(emoji: emoji, underlying: error)
                        }
                        try await openCustomEmojiReactionPicker(messageCell: $0)
                        let searchField: Accessibility.Element
                        do {
                            searchField = try await retry(withTimeout: 1.0, interval: 0.05) { () async throws in
                                try await elements.characterPickerSearchField
                            }
                        } catch {
                            log.error("Emoji picker not found: \(elements.describeCharacterPickerFailure())")
                            throw error
                        }
                        openedSearchField = searchField
                        if !isTahoeOrUp {
                            try await clearStaleCharacterPickerSearch(searchField: searchField)
                        }
                        try searchField.value(assign: search.query)
                        let match: MessagesAppElements.CharacterPickerSearchMatch
                        do {
                            match = try await retry(withTimeout: 3.0, interval: 0.05) { () async throws in
                                try await elements.characterPickerSearchResult(search, searchField: searchField)
                            }
                        } catch let error as CancellationError {
                            throw error
                        } catch {
                            let details = await elements.describeCharacterPickerSearchFailure(search, searchField: searchField)
                            log.error("Emoji picker search result not found for \"\(emoji)\" (pos=\(search.position)): \(details)")
                            throw ReactionSearchError(emoji: emoji, underlying: error)
                        }
                        // focus the matrix (tab also seems to work for this? full keyboard access needed maybe?)
                        try keyPresser.downArrow()
                        // 6 columns in the character picker matrix
                        let (downArrows, rightArrows) = match.position.quotientAndRemainder(dividingBy: MessagesAppElements.characterPickerColumnsPerRow)
                        // navigate to the emoji
                        for _ in 0..<downArrows { try keyPresser.downArrow(); try await Task.sleep(forTimeInterval: 0.05) }
                        for _ in 0..<rightArrows { try keyPresser.rightArrow(); try await Task.sleep(forTimeInterval: 0.05) }
                        try await Task.sleep(forTimeInterval: 0.1) // wait for selection
                        try keyPresser.return() // select
                        if supportsSkinToneVariants {
                            try await completeSkinToneSelection(
                                for: emoji,
                                baseEmoji: search.baseEmoji,
                                matchedExact: match.isExactMatch,
                                searchField: searchField
                            )
                        }
                        try await waitForCharacterPickerPopoverToClose(searchField: searchField)
                    } else if request.removesSelectedOnly {
                        try await openReactionPicker(messageCell: $0)
                        try await request.removeSelected(
                            from: { try await elements.tapbackPickerCollectionView.children() },
                            identifier: { try $0.identifier() },
                            isSelected: { try $0.isSelected() },
                            press: { try $0.press() },
                            isPickerOpen: isTapbackPickerOpen,
                            willPress: willPressRemoval
                        )
                        await closeTapbackPicker()
                    } else {
                        try await openReactionPicker(messageCell: $0)
                        let btn = try await { () async throws -> Accessibility.Element in
                            if isSequoiaOrUp {
                                return try await tapbackPickerButton(for: reaction, on: on)
                                    .orThrow(ErrorMessage("Could not find \(on ? "react" : "unreact") button"))
                            }

                            let idx = reaction.index!
                            let buttons = try await elements.reactButtons
                            guard buttons.count > idx else {
                                throw ErrorMessage("reactButtons count=\(buttons.count)")
                            }

                            return buttons[idx]
                        }()

                        try await retry(withTimeout: 1.2, interval: 0.1) { () async throws in
                            let isSelected = try btn.isSelected()
                            if isSelected != on {
                                try btn.press()
                                log.debug("Reaction: \(Result { try btn.localizedDescription() }) \(Result { try btn.isSelected() })")
                                guard try btn.isSelected() == on else {
                                    throw ErrorMessage("Could not react")
                                }
                            }
                        }
                        await closeTapbackPicker()
                    }
                } catch {
                    await closeReactionPickers(searchField: openedSearchField)
                    throw error
                }
            }
        }
    }

    func undoSend(threadID: String, messageCell: MessageCell) async throws {
        guard isVenturaOrUp else {
            throw ErrorMessage("!isVenturaOrUp")
        }

        let startTime = Date()
        defer { log.debug("undoSend took \(startTime.timeIntervalSinceNow * -1000)ms") }

        try await withAutomation {
            try await withMessageCell(threadID: threadID, messageCell: messageCell) {
                let undoSendAction = try messageAction(messageCell: $0, action: .undoSend)
                try undoSendAction()
            }
        }
    }

    func deleteMessage(threadID: String, messageCell: MessageCell) async throws {
        let startTime = Date()
        defer { log.debug("deleteMessage took \(startTime.timeIntervalSinceNow * -1000)ms") }

        try await withAutomation {
            try await withMessageCell(threadID: threadID, messageCell: messageCell) { messageCell in
                if let deleteAction = try? messageAction(messageCell: messageCell, action: .delete) {
                    try deleteAction()
                } else {
                    try messageCell.showMenu()
                    try await elements.menuDeleteItem.press()
                }
            }
            if let deleteButton = try? await elements.alertSheetDeleteButton {
                try deleteButton.press()
            }
        }
    }

    func loadAttachment(threadID: String, messageCell: MessageCell) async throws {
        let startTime = Date()
        defer { log.debug("loadAttachment took \(startTime.timeIntervalSinceNow * -1000)ms") }

        try await withAutomation {
            try await withMessageCell(threadID: threadID, messageCell: messageCell) { messageCell in
                try messageCell.press()
            }
        }
    }

    // NOTE: message editing works even when the window is ordered out
    func editMessage(threadID: String, messageCell: MessageCell, newText: String) async throws {
        guard isVenturaOrUp else {
            throw ErrorMessage("!isVenturaOrUp")
        }

        let startTime = Date()
        defer { log.debug("editMessage took \(startTime.timeIntervalSinceNow * -1000)ms") }

        func tryPressingCancelEditButton() async throws {
            if let cancelEditButton = try? await elements.cancelEditButton {
                // this is seemingly always available, even when you're not editing
                log.debug("pressing cancel edit button")

                do {
                    try cancelEditButton.press()
                } catch {
                    log.error("failed to press cancel edit button, continuing anyway: \(error)")
                    return
                }
                try await Task.sleep(forTimeInterval: 0.5)
            } else {
                log.debug("(no cancel edit button was found)")
            }
        }

        func assignAndCommitEdit() async throws {
            try await Task.sleep(forTimeInterval: Defaults.imessage.double(forKey: DefaultsKeys.editingDelayBeforeReplacing))
            let editableMessageField = try await elements.editableMessageField
            try await assignToMessageField(editableMessageField, text: newText)

            try await Task.sleep(forTimeInterval: Defaults.imessage.double(forKey: DefaultsKeys.editingDelayBeforeFocusing))
            try await focusMessageField(editableMessageField)

            try await Task.sleep(forTimeInterval: Defaults.imessage.double(forKey: DefaultsKeys.editingDelayBeforePressingMenuItem))
            try keyPresser.return() // elements.editConfirmButton.press() works only after a 0.2s+ delay
            // todo: wait for it to disappear
        }

        let onError = { (attempt: Int, error: (any Error)?) async throws in
            let errorDescription = String(describing: error)
            log.warning("failed to edit (attempt \(attempt)), pressing cancel edit button and retrying: \(errorDescription)")
            try await tryPressingCancelEditButton()
        }

        try await withAutomation {
            try await tryPressingCancelEditButton()

            try await withMessageCell(threadID: threadID, messageCell: messageCell) { messageCell in
                if let editAction = try? messageAction(messageCell: messageCell, action: .edit) {
                    log.debug("found \"Edit\" message action")

                    try await retry(withTimeout: 6.0, interval: 2.0, {
                        try editAction()
                        try await assignAndCommitEdit()
                    }, onError: onError)

                    return
                }

                // this doesn't work reliably:
                // try $0.press(); $0.isFocused(assign: true); $0.isSelected(assign: true); keyPresser.commandE()
                try messageCell.showMenu()
                // retrying this too rapidly can cause the floating editor to appear more than once?
                try await retry(withTimeout: 6.0, interval: 2.0, {
                    try await Task.sleep(forTimeInterval: Defaults.imessage.double(forKey: DefaultsKeys.editingDelayBeforePressingMenuItem))
                    try await elements.menuEditItem.press()

                    try await assignAndCommitEdit()
                }, onError: onError)
            }
        }
    }

    // this only works when the messages.app window has been activated at least once
    // can randomly stop working. a reactivation of messages.app may fix (unhandled)
    private func markAsReadWithPressHack(threadID: String) async throws {
        #if DEBUG
        let startTime = Date()
        defer { log.debug("markAsReadWithPressHack took \(startTime.timeIntervalSinceNow * -1000)ms") }
        #endif

        try await openThread(threadID)
        let threadCell = try await scrollAndGetSelectedThreadCell(threadID: threadID)
        // select any another cell and then come back
        try await selectNextThreadAndScroll()
        // scrollToVisible is needed since sometimes the thread cell can be behind the search input field causing .press() to focus the input field instead
        try threadCell.scrollToVisible()
        try threadCell.press()
        try? await assertSelectedThread(threadID: threadID)
    }

    /*
     uses 5 methods:
     1. for ventura and up: selected row's Mark as Read action, else hotkey   (reliable)
     lower than ventura:
     2. for pinned threads: mark-read action                                 (reliable)
     3. when less than 9 pinned threads: pin thread, #2, unpin               (reliable)
     4. threadCell.press() action hack                                       (unreliable)
     */
    @discardableResult
    func toggleThreadRead(threadID: String, read: Bool, isAlreadyDone: (@Sendable () async throws -> Bool)? = nil) async throws -> String {
        let startTime = Date()
        defer { log.debug("toggleThreadRead took \(startTime.timeIntervalSinceNow * -1000)ms") }

        return try await withAutomation {
            let rowVerified = try await selectThread(threadID)
            if let isAlreadyDone, try await isAlreadyDone() { return "already-read" }
            if isVenturaOrUp {
                if read {
                    if !rowVerified {
                        try keyPresser.commandShiftU()
                        return "hotkey(row=mismatch)"
                    }
                    if let threadCell = await elements.selectedThreadCell {
                        if threadCell.isInViewport {
                            if let rowAction = try? threadCellAction(threadCell: threadCell, action: .markAsRead) {
                                try rowAction()
                                return "row-action"
                            }
                            if (try? threadCellAction(threadCell: threadCell, action: .markAsUnread)) != nil {
                                return "row-already-read"
                            }
                            try keyPresser.commandShiftU()
                            return "hotkey(row=no-action)"
                        }
                        try keyPresser.commandShiftU()
                        return "hotkey(row=offscreen)"
                    }
                    try keyPresser.commandShiftU()
                    return "hotkey(row=nil)"
                }
                try keyPresser.commandShiftU()
                return "hotkey(mark-unread)"
            }
            guard rowVerified else {
                throw ErrorMessage("Messages didn't switch to the chat")
            }
            let action = read ? ThreadAction.markAsRead : ThreadAction.markAsUnread
            if Defaults.isSelectedThreadCellPinned() {
                try await triggerThreadCellAction(threadID: threadID, action: action)
            } else if let pinnedCount = Defaults.pinnedThreadsCount(), pinnedCount < 9 {
                func restorePinsIfNecessary() async {
                    guard Defaults.pinnedThreadsCount() != pinnedCount else { return }
                    let deadline = Date().addingTimeInterval(0.3)
                    repeat {
                        log.debug("retrying unpin")
                        if (try? await triggerThreadCellAction(threadID: threadID, action: .unpin)) != nil {
                            break
                        }
                        try? await Task.sleep(forTimeInterval: 0.05)
                    } while Date() < deadline
                    if Defaults.pinnedThreadsCount() != pinnedCount {
                        reportErrorMessage?("couldn't restore pins \(Defaults.pinnedThreadsCount() ?? -1) != \(pinnedCount)")
                    }
                }
                do {
                    try await triggerThreadCellAction(threadID: threadID, action: .pin)
                    // after pin/unpin elements.selectedThreadCell is nil because no cells are selected
                    // openThread ensures scroll logic isn't executed
                    try await openThread(threadID)
                    let threadCell = try await scrollAndGetSelectedThreadCell(threadID: threadID)
                    defer { try? triggerThreadCellAction(threadCell: threadCell, action: .unpin) }
                    try triggerThreadCellAction(threadCell: threadCell, action: action)
                } catch {
                    await restorePinsIfNecessary()
                    throw error
                }
                await restorePinsIfNecessary()
            } else {
                try await markAsReadWithPressHack(threadID: threadID)
            }
            return "legacy"
        }
    }

    func toggleHideAlerts(threadID: String) async throws {
        #if DEBUG
        let startTime = Date()
        defer { log.debug("toggleHideAlerts took \(startTime.timeIntervalSinceNow * -1000)ms") }
        #endif

        try await withAutomation {
            try await selectThread(threadID)
            let item = try await elements.conversationMenuItem("toggleHideAlerts:")
            try keyPresser.pressKeyEquivalent(of: item)
        }
    }

    func deleteThread(threadID: String) async throws {
        #if DEBUG
        let startTime = Date()
        defer { log.debug("deleteThread took \(startTime.timeIntervalSinceNow * -1000)ms") }
        #endif

        try await withAutomation {
            guard try await selectThread(threadID) else {
                throw ErrorMessage("Messages didn't switch to the chat")
            }
            try await triggerThreadCellAction(threadID: threadID, action: .delete)
            try await elements.alertSheetDeleteButton.press()
        }
    }

    func sendTypingStatus(threadID: String) async throws {
        // a space is enough to send a typing indicator, while ensuring that
        // users can't accidentally hit return to send a single-char message
        // (since Messages special-cases space-only messages). The NUL byte
        // is another option that doesn't get sent to the server, but it
        // shows up client-side as a ghost message.
        let deepLink = try MessagesDeepLink(threadID: threadID, body: " ")

        try await withAutomation {
            _ = try await openDeepLink(deepLink)
        }
    }

    func clearTypingStatus() async throws {
        try await elements.messageBodyField.value(assign: "")
    }

    private enum FocusMessageFieldOutcome: CustomStringConvertible {
        case focused
        case compose
        case failed(String)

        var description: String {
            switch self {
            case .focused: "focused"
            case .compose: "compose"
            case let .failed(reason): "failed(\(reason))"
            }
        }
    }

    @discardableResult
    private func focusMessageField(_ messageField: Accessibility.Element) async throws -> FocusMessageFieldOutcome {
        var outcome: FocusMessageFieldOutcome = .focused
        do {
            try await retry(withTimeout: 0.8, interval: 0.1) { () async throws in
                // this doesn't ever focus in compose thread for some reason
                try messageField.isFocused(assign: true)
                if await isComposeThreadSelected() {
                    outcome = .compose
                    return
                }
                if try !messageField.isFocused() {
                    try messageField.press()
                }
                guard try messageField.isFocused() else {
                    throw ErrorMessage("Could not focus message field")
                }
                outcome = .focused
            }
        } catch let error as CancellationError {
            throw error
        } catch {
            return .failed(String(describing: error))
        }
        return outcome
    }

    private func messageFieldValue(_ messageField: Accessibility.Element) throws -> String {
        do {
            switch try messageField.value() {
            case let value as NSAttributedString:
                return value.string
            case let value as String:
                return value
            default:
                return String(repeating: "\u{FFFC}", count: try messageField.noOfChars())
            }
        } catch {
            if error is AccessibilityError, let axError = error as? AccessibilityError, axError.code == .noValue { return "" }
            throw error
        }
    }

    private func assignToMessageField(_ messageField: Accessibility.Element, text: String) async throws {
        try await retry(withTimeout: 1, interval: 0.1) { () async throws in
            try messageField.value(assign: text)
            // we don't test if messageFieldValue() == text here because a few ms later, messageFieldValue will likely change if text has @mentions
            let charCountResult = Result { try messageField.noOfChars() }
            let atCount = text.filter { $0 == "@" }.count
            log.debug("assignToMessageField: \(charCountResult) \(atCount) \(text.count)")
            guard case let .success(charCount) = charCountResult,
                  charCount > 0,
                  // the assigned value could have X fewer characters than `text`, where X = the number of occurrences of "@"
                  (text.count - charCount) <= atCount
            else {
                throw ErrorMessage("Could not assign value to message field")
            }
        }
    }

    private func sendMessageInField(_ messageField: Accessibility.Element, canPressAgain: Bool = true) async throws {
        log.debug("\(#function): focusing field and pressing return")
        try await focusMessageField(messageField) // focus is partially redundant, hitting enter without focus works too unless another text field is focused
        try keyPresser.return() // in some random cases hitting enter will not send the message (even without automation), until the message input is clicked/focused
        log.debug("\(#function): completed initial attempt")

        do {
            log.debug("\(#function): will now attempt to verify the send")

            let pressedAt = Date()
            var pressedAgain = false
            var fieldStillHasText = false
            try await retry(withTimeout: canPressAgain ? 3 : 1.5, interval: 0.1) { () async throws in
                fieldStillHasText = false
                let message = try messageFieldValue(messageField)
                if !message.isEmpty {
                    fieldStillHasText = true
                    let hasNewline = message.hasSuffix("\n")
                    throw ErrorMessage("couldn't verify message send\(hasNewline ? " (extra newline)" : "")")
                }
            } onError: { attempt, error in
                if let error {
                    log.warning("\(#function): couldn't verify the send (attempt \(attempt)): \(error)")
                }

                guard canPressAgain, !pressedAgain, fieldStillHasText, !self.messagesIsManuallyActivated,
                      Date().timeIntervalSince(pressedAt) >= 2 else { return }
                pressedAgain = true

                log.debug("\(#function): focusing and pressing enter again")
                try await self.focusMessageField(messageField)
                try? messageField.press()
                try? self.keyPresser.return()
            }

            log.debug("\(#function): successfully verified the send")
        } catch let error as CancellationError {
            throw error
        } catch {
            // if we can't verify the message send, then blindly swallow the error and assume that the send went through; don't let
            // it bubble to the TypeScript side, which will retry (since we specifically do that for failed message sends). this
            // has caused duplicate message sends.
            //
            // user hitting `cannotComplete` repeatedly when we try to fetch the message field value:
            // https://linear.app/beeper/issue/DESK-14971/issue-parent-imessages-sometimes-send-more-than-once
            // https://linear.app/beeper/issue/DESK-16318/mrmangoes-messages-sending-multiple-times#comment-4a743fdf
            log.warning("\(#function): timed out retrying send verification, proceeding anyways: \(error)")
        }
    }

    @discardableResult
    private func closeReplyTranscriptView() async throws -> Bool {
        guard let rtv = await elements.openReplyTranscriptView else { return false }
        log.debug("calling replyTranscriptView.cancel()")
        try rtv.cancel()
        return true
    }

    private func closeReplyTranscriptViewAndWait() async throws {
        guard try await closeReplyTranscriptView() else { return }
        try await retry(withTimeout: 1.2, interval: 0.1) { () async throws in
            guard let pValue = try? await elements.messageBodyField.placeholderValue(),
                  LocalizedStrings.composePlaceholders.contains(pValue) else {
                throw ErrorMessage("replyTranscriptView visible")
            }
        }
        try await Task.sleep(forTimeInterval: 0.4) // wait for animation still
    }

    private func waitUntilReplyTranscriptVisible() async throws {
        log.debug("waitUntilReplyTranscriptVisible")
        try await retry(withTimeout: 1.2, interval: 0.1) { () async throws in
            guard let pValue = try? await elements.messageBodyField.placeholderValue(),
                  !LocalizedStrings.composePlaceholders.contains(pValue) else {
                throw ErrorMessage("replyTranscriptView not visible")
            }
        }
    }

    private func sendReplyWithoutOverlay(threadID: String, quotedMessage: MessageCell, text: String?, filePath: String?) async throws {
        try await withMessageCell(threadID: threadID, messageCell: quotedMessage) {
            let replyAction = try messageAction(messageCell: $0, action: .reply)
            try replyAction()
            let messageField = try await elements.messageBodyField
            if let text {
                try await assignToMessageField(messageField, text: text)
                try await sendMessageInField(messageField)
            } else if let filePath {
                try await pasteFileInBodyFieldAndSend(messageField, filePath: filePath)
            }
        }
    }

    // this method has a lot of combinations, test carefully
    func sendMessage(threadID: String?, addresses: [String]?, text: String?, filePath: String?, quotedMessage: MessageCell?) async throws {
        let startTime = Date()
        defer { log.debug("sendMessage took \(startTime.timeIntervalSinceNow * -1000)ms") }

        if !Defaults.disableOSAFastPath, !Preferences.useSecondaryMessagesInstance, let threadID, quotedMessage == nil { // fast path using OSA
            do {
                if let text {
                    if !text.contains("@"), !text.containsLink { // no mentions and no links
                        // skipping the deeplink and thread ID check is safe since we're simply clearing the textfield.
                        // there are two possible scenarios:
                        // A. [expected] we're in the correct chat (same thread ID as the one we're sending a message to using OSA). we can safely clear the textfield since we've sent the message and we don't need to show a typing indicator.
                        // B. [unexpected] we're in a different chat than the one we're sending the message in, in which case we should clear the textfield anyway since we don't want to send a typing indicator.
                        // in both cases, it is necessary to clear the typing indicator.
                        try? await clearTypingStatus()
                        try OSA.send(threadID: threadID, text: text)
                        return
                    }
                } else if let filePath {
                    // we don't always use OSA for files bc send file is randomly unreliable
                    if !isMontereyOrUp { // messages.app in big sur doesn't correctly paste the file
                        // safe for the same reasons as the message above
                        try? await clearTypingStatus()
                        try OSA.send(threadID: threadID, filePath: filePath)
                        return
                    }
                }
            } catch {
                reportErrorMessage?("osa err: \(error)")
                // fall back to regular send
            }
        }

        let deepLink: MessagesDeepLink
        if let quotedMessage, let threadID {
            deepLink = MessagesDeepLink.message(
                guid: quotedMessage.messageGUID,
                partIndex: quotedMessage.partIndex,
                overlay: quotedMessage.overlay,
                threadID: threadID
            )
        } else if let quotedMessage { // todo: this branch shouldn't exist, threadID can be fetched from message guid
            deepLink = MessagesDeepLink.message(
                guid: quotedMessage.messageGUID,
                partIndex: quotedMessage.partIndex,
                overlay: quotedMessage.overlay
            )
        } else if let threadID {
            deepLink = try MessagesDeepLink(threadID: threadID, body: text)
        } else if let addresses {
            deepLink = MessagesDeepLink.addresses(addresses, body: text)
        } else {
            throw ErrorMessage("not implemented")
        }

        try await withAutomation {
            // this isn't reliable so we use pasteFileInBodyFieldAndSend:
            // if let filePath {
            //     guard let address = threadIDToAddress(threadID) else { throw ErrorMessage("invalid threadID") }
            //     try withAllWindowsClosed {
            //         try DraftsManager.saveDraft(address: String(address), filePath: filePath)
            //     }
            // }
            if let quotedMessage, !quotedMessage.overlay, let threadID {
                try await sendReplyWithoutOverlay(threadID: threadID, quotedMessage: quotedMessage, text: text, filePath: filePath)
                return
            }

            await closeLingeringReactionPickers(before: "sending message")
            if quotedMessage == nil { try? await closeReplyTranscriptViewAndWait() } // needed even when opening deep link

            try await withActivation(openBefore: deepLink, threadID: threadID) {
                if quotedMessage != nil {
                    try await waitUntilReplyTranscriptVisible()
                }
                if await isComposeThreadSelected() {
                    // since this is a new thread not in contacts, it may take a while for messages app to resolve that the address is imessage and not just sms
                    log.debug("waiting 3s for address to resolve")
                    try await Task.sleep(forTimeInterval: 3)
                }

                let messageField = try await elements.messageBodyField
                if let text {
                    if quotedMessage != nil { // text has to be manually assigned when quoted since ?body in deep link doesn't take any effect
                        try await assignToMessageField(messageField, text: text)
                    }
                    try await sendMessageInField(messageField)
                } else if let filePath {
                    try await pasteFileInBodyFieldAndSend(messageField, filePath: filePath)
                }
            }
        }
    }

    func closeAllNonMainWindows() throws {
        try elements.app.appWindows().forEach { window in
            guard window != elements.app else { return }
            if !elements.isMainWindow(window: window) {
                try window.closeWindow()
            }
        }
    }

    #if DEBUG
    func closeAllWindows() async throws {
        try await elements.mainWindow.closeWindow()
        try elements.app.appWindows().forEach {
            guard $0 != elements.app else { return }
            try $0.closeWindow()
        }
    }

    func withAllWindowsClosed(perform: () throws -> Void) async throws {
        try await closeAllWindows()
        try perform()
        _ = try await elements.mainWindow // accessing will open it
    }

    func assignFileToBodyField(filePath: String) async throws {
        let url = URL(fileURLWithPath: filePath)
        let data = try Data(contentsOf: url)
        print(data, url)

        let myString = "something"
        let myAttrString = NSAttributedString(string: myString, attributes: [:])
        let mas = NSMutableAttributedString()
        mas.append(myAttrString)

        let messageField = try await elements.messageBodyField
        try messageField.value(assign: url) // no op
        try messageField.value(assign: mas) // illegalArgument
        try messageField.value(assign: data) // cannotComplete

        try messageField.value(assign: "\u{fffc}") // obj replacement char
        try messageField.value(assign: url)
    }
    #endif

    func pasteFileInBodyFieldAndSend(_ messageField: Accessibility.Element, filePath: String) async throws {
        let fileURL = URL(fileURLWithPath: filePath)
        let initialMessageField = messageField
        var messageField = messageField
        try? messageField.value(assign: "")
        let focusOutcome = try await focusMessageField(messageField) // focus is partially redundant, hitting ⌘ V without focus works too unless another text field is focused
        let pasteboard = NSPasteboard.general
        try await pasteboard.withRestoration {
            let wroteFileURL = pasteboard.setString(fileURL.relativeString, forType: .fileURL)
            let wroteName = pasteboard.setString(fileURL.lastPathComponent, forType: .string)
            let pasteChangeCount = pasteboard.changeCount
            let keyV = try keyPresser.commandV()
            do {
                try await retry(withTimeout: 2, interval: 0.05) { () async throws in
                    let charCountResult = Result { try messageField.noOfChars() }
                    guard case let .success(charCount) = charCountResult else {
                        messageField = try await elements.messageBodyField
                        throw ErrorMessage("cannot get char count: \(charCountResult)")
                    }
                    // 2 for <OBJ_REPLACEMENT_CHAR> and \n
                    guard charCount == 2 else {
                        messageField = try await elements.messageBodyField
                        throw ErrorMessage("file was not pasted: \(charCountResult)")
                    }
                }
            } catch let error where !(error is CancellationError) {
                let afterChangeCount = pasteboard.changeCount
                let hasExpectedURL = pasteboard.string(forType: .fileURL) == fileURL.relativeString
                let now = Date()
                let lastFocusAgeMs = lifecycleObserver.lastFocusedUIElementChange.read().map { Int((now.timeIntervalSince($0) * 1000).rounded()) }
                let lastLayoutAgeMs = lifecycleObserver.lastLayoutChange.read().map { Int((now.timeIntervalSince($0) * 1000).rounded()) }
                let responsive = !app.isTerminated && isMessagesAppResponsive
                let axDetails = responsive
                    ? elements.describePasteFailure(initialField: initialMessageField, currentField: messageField)
                    : "ax=skipped"
                let parts = [
                    "Attachment paste failed (\(error)):",
                    "focus=\(focusOutcome)",
                    "keyV=\(keyV.map(String.init) ?? "nil")",
                    "pasteboard=[wrote=\(wroteFileURL),\(wroteName) changeCount=\(pasteChangeCount)->\(afterChangeCount) expectedURL=\(hasExpectedURL)]",
                    "app=[active=\(app.isActive) hidden=\(app.isHidden) terminated=\(app.isTerminated) responsive=\(responsive) lastFocusMs=\(lastFocusAgeMs.map(String.init) ?? "nil") lastLayoutMs=\(lastLayoutAgeMs.map(String.init) ?? "nil")]",
                    axDetails,
                ]
                log.error("\(parts.joined(separator: " "))")
                throw error
            }
            try await sendMessageInField(messageField, canPressAgain: false)
        }
    }

    private struct ManualActivationState {
        var lastActivate: Date?
        var messagesIsManuallyActivated = false
    }

    private let manualActivationState = Protected(ManualActivationState())
    private var messagesIsManuallyActivated: Bool {
        manualActivationState.read().messagesIsManuallyActivated
    }
    // when the user manually cmd+tab's or clicks the Messages dock icon,
    // we want to actually show the app
    private func activateMessages() {
        guard !isDisposed.read(), !app.isTerminated else { return }
        // Let idle observation back off before waiting for the lane.
        manualActivationState.withLock {
            $0.lastActivate = Date()
            $0.messagesIsManuallyActivated = true
        }
        log.debug("activateMessages")
        // Keep consuming lifecycle events while window work waits for the lane.
        MessagesControllerAutomationLane.escapingTask { [weak self] in
            do {
                try await PlatformAPI.runOnMessagesControllerLane { [weak self] in
                    guard let self, !self.isDisposed.read(), !self.app.isTerminated else { return }
                    self.lastOpenedThreadID = nil
                    guard self.messagesIsManuallyActivated else {
                        log.debug("activateMessages: skipping stale activation (user already deactivated)")
                        return
                    }
                    // we use getMainWindow() instead of mainWindow to not reopen the window if it's not present
                    var oldType: String?
                    do {
                        oldType = try MessagesDockSuppression.applicationType(for: self.app.processIdentifier)
                        try await self.windowCoordinator.restoreDockPresence()
                    } catch {
                        log.error("failed to restore Messages Dock presence: \(error)")
                    }
                    if Defaults.shouldCoordinateWindow {
                        try await self.windowCoordinator.userManuallyActivated(self.app)
                        if let window = self.elements.getMainWindow() {
                            try await self.windowCoordinator.reset(window)
                        }
                    }
                    if oldType == "invalid" || oldType == "UIElement" {
                        await MainActor.run { self.app.activate(options: [.activateAllWindows]) }
                    }
                }
            } catch {
                log.error("couldn't unhide messages window caused by user activation: \(error)")
            }
        }
    }

    private func deactivateMessages() {
        guard !isDisposed.read(), !app.isTerminated else { return }
        let lastActivate = manualActivationState.withLock { state in
            let lastActivate = state.lastActivate
            state.messagesIsManuallyActivated = false
            return lastActivate
        }
        lastActivate.map { log.debug("used messages.app for \($0.timeIntervalSinceNow * -1)s") }
        log.debug("deactivateMessages")
        MessagesControllerAutomationLane.escapingTask { [weak self] in
            do {
                try await PlatformAPI.runOnMessagesControllerLane { [weak self] in
                    guard let self, !self.isDisposed.read(), !self.app.isTerminated else { return }
                    guard !self.messagesIsManuallyActivated else {
                        log.debug("deactivateMessages: skipping stale deactivation (user re-activated)")
                        return
                    }
                    // we use getMainWindow() instead of mainWindow to not reopen the window if it's not present
                    let window = self.elements.getMainWindow()
                    if Defaults.shouldCoordinateWindow {
                        try await self.windowCoordinator.userManuallyDeactivated(self.app)
                    }
                    try? self.closeAllNonMainWindows()
                    if window != nil {
                        await self.resetWindow()
                    }
                }
            } catch {
                log.error("couldn't hide messages window caused by user activation: \(error)")
            }
        }
    }

    func activityObservation() async -> ThreadActivityObservation {
        #if DEBUG
        let startTime = Date()
        defer { log.debug("activityObservation took \(startTime.timeIntervalSinceNow * -1000)ms") }
        #endif
        guard let transcript = try? await elements.transcriptView else { return .unknown }
        return Self.activityObservation(in: transcript)
    }

    static func activityObservation(in transcript: Accessibility.Element) -> ThreadActivityObservation {
        guard let cellsToCheck = try? MessagesAppElements.threadActivityCells(in: transcript),
              !cellsToCheck.isEmpty else {
            return .unknown
        }
        // AXStaticText, localizedDescription="￼ Steve has notifications silenced"
        // AXButton, localizedDescription="Notify Anyway"
        let presenceStatus: PlatformSDK.UserPresenceStatus? = {
            guard isMontereyOrUp else { return nil }
            for elt in cellsToCheck.reversed() {
                guard let child = try? elt.children[0] else { continue }
                let (childRole, childDescription) = (try? child.fetchOptional(\.role, \.localizedDescription)) ?? (nil, nil)
                if childRole == Accessibility.Role.button,
                   childDescription == LocalizedStrings.notifyAnyway {
                    return .dndCanNotify
                }
                if childRole == Accessibility.Role.staticText,
                   let childDescription,
                   LocalizedStrings.notificationsSilencedFormat?.matches(childDescription, allowingAttachmentPrefix: true) == true {
                    return .dnd
                }
            }
            return nil
        }()
        let isTyping = cellsToCheck.contains { elt in
            // kabir: children can briefly be 0 for newly sent messages as well, so that by itself isn't a good enough heuristic
            // Most cells have children, so the cheap count rules them out before anything else is read.
            let childCount = try? elt.children.count()
            if childCount != 0 { return false }
            let (description, roleDescription) = (try? elt.fetchOptional(\.localizedDescription, \.roleDescription)) ?? (nil, nil)
            if description == LocalizedStrings.contactTyping { return true }
            if let description,
               LocalizedStrings.contactWithNameTypingFormat?.matches(description) == true { return true }
            // kb: the following return statement should probably be removed but i haven't tested on Big Sur to Ventura 13.2 so keeping just in case
            return roleDescription?.isEmpty != false
        }
        return ThreadActivityObservation(
            activityType: isTyping ? .typing : .none,
            presenceStatus: presenceStatus,
            didObservePresence: true
        )
    }

    func notifyAnyway(threadID: String) async throws {
        let deepLink = try MessagesDeepLink(threadID: threadID, body: nil)

        try await withAutomation {
            try await withActivation(openBefore: deepLink, threadID: threadID) {
                try await elements.notifyAnywayButton.press()
            }
        }
    }

    func activityStatus(threadID: String) async throws -> ThreadActivityObservation {
        let deepLink = try MessagesDeepLink(threadID: threadID, body: nil)

        var observation = ThreadActivityObservation.unknown
        try await withAutomation {
            try await withActivation(openBefore: deepLink, threadID: threadID) {
                observation = await activityObservation()
            }
        }
        return observation
    }

    private func waitForLayoutChange(timeout: TimeInterval) async throws {
        let beganWaiting = Date()

        while Date().timeIntervalSince(beganWaiting) < timeout {
            if let lastLayoutChange = lifecycleObserver.lastLayoutChange.read(), lastLayoutChange > beganWaiting {
                log.debug("observed layout change, exiting wait loop")
                return
            }
            try await Task.sleep(forTimeInterval: 0.05) // 50ms
        }

        log.error("didn't observe a layout change within \(timeout)s, continuing anyways")
    }

    private static var isScreenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true
    }

    /// Polls the selected thread while automation is idle.
    func observeIdleActivity(
        requestID: UUID,
        threadID: String,
        readActivity: Bool,
        statusSender: @escaping @Sendable (ThreadActivityObservation) -> Void
    ) async throws {
        guard readActivity else {
            #if DEBUG
            log.debug("not observing activity, thread doesn't support activity observation")
            #endif
            return
        }

        guard !messagesIsManuallyActivated else {
            log.debug("not observing activity, Messages is manually activated")
            return
        }

        guard !Self.isScreenLocked else {
            #if DEBUG
            log.debug("not observing activity, screen is locked")
            #endif
            return
        }

        guard occlusionMonitor.visible else {
            #if DEBUG
            log.debug("not observing activity, window occluded")
            #endif
            return
        }

        let deepLink = try MessagesDeepLink(threadID: threadID, body: nil)

        if elements.cachedMainWindow?.isFrameValid != true,
           elements.windowsAreHiddenFromAccessibility {
            #if DEBUG
            log.debug("not observing activity, windows hidden from accessibility")
            #endif
            return
        }

        guard await isValid else {
            #if DEBUG
            log.debug("not observing activity, controller is invalid")
            #endif
            return
        }

        if lastOpenedThreadID != threadID {
            log.debug("activity: entered idle state or thread id changed, opening deep link")
            try await withAutomation {
                _ = try await self.openDeepLink(deepLink)
                log.debug("activity: opened deep link, waiting for layout change")
                try await self.waitForLayoutChange(timeout: 0.5)
            }
        }

        let observationToSend = await activityObservation()
        guard activityObservationCache.shouldSend(observationToSend, requestID: requestID) else {
            #if DEBUG
            log.debug("activity: same activity or too recent, skipping activity update")
            #endif
            return
        }
        #if DEBUG
        log.debug("activity: sending: \(observationToSend)")
        #endif
        statusSender(observationToSend)
    }

    private let isDisposed = Protected(false)

    func dispose(terminateApp: Bool = true) {
        log.info("disposing MessagesController")
        guard isDisposed.withLock({ disposed in
            guard !disposed else { return false }
            disposed = true
            return true
        }) else { return }
        NotificationCenter.default.removeObserver(self, name: .CNContactStoreDidChange, object: nil)
        cancelReplyTranscriptViewTask?.cancel()
        lifecycleConveyor?.cancel()
        lifecycleEventsTask?.cancel()

        if terminateApp {
            // Restoring a parked window can order it onscreen even while AX
            // reports the app hidden. Let Messages close its windows in the
            // unknown Space before releasing coordination ownership.
            let pid = app.processIdentifier
            app.terminate()
            let deadline = Date().addingTimeInterval(2)
            while MessagesInstanceTarget.isRunning(pid: pid) {
                guard Date() < deadline else {
                    // Preserve the existing recovery path if Messages refuses
                    // to quit: restore its windows instead of stranding them.
                    log.warning("Messages did not exit before window restoration")
                    break
                }
                if Thread.isMainThread {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
                } else {
                    Thread.sleep(forTimeInterval: 0.02)
                }
            }
        }

        do { try windowCoordinator.dispose() }
        catch { log.error("Failed to clean up window coordination: \(error)") }
    }

    deinit {
        log.info("MessagesController deinit")
        dispose()
    }
}

extension MessagesController {
    class OcclusionMonitor {
        private let _visible = Protected(true)
        var visible: Bool { _visible.read() }
        private var ncTokens: [NSObjectProtocol] = []

        private static func isMonitoredWindow(_ window: NSWindow) -> Bool {
            let className = NSStringFromClass(type(of: window))
            return className == "ElectronNSWindow" || className == "TextsSwift.CustomWindow"
        }

        private static func isWindowVisible(_ window: NSWindow) -> Bool {
            window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        }

        private func updateVisibility(excluding closingWindow: NSWindow? = nil, ignoreWhenEmpty: Bool = false) {
            guard let windows = NSApp?.windows else { return }
            let monitored = windows.filter { $0 !== closingWindow && Self.isMonitoredWindow($0) }
            if ignoreWhenEmpty, monitored.isEmpty { return }
            let isVisible = monitored.contains(where: Self.isWindowVisible)
            _visible.withLock { $0 = isVisible }
        }

        init() {
            ncTokens = [
                NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: nil) { [weak self] notification in
                    log.trace("didChangeOcclusionStateNotification \(notification)")
                    guard let window = notification.object as? NSWindow,
                          Self.isMonitoredWindow(window) else { return }
                    self?.updateVisibility()
                },
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: nil) { [weak self] notification in
                    guard let window = notification.object as? NSWindow,
                          Self.isMonitoredWindow(window) else { return }
                    self?.updateVisibility(excluding: window)
                },
            ]
            if Thread.isMainThread {
                updateVisibility(ignoreWhenEmpty: true)
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.updateVisibility(ignoreWhenEmpty: true)
                }
            }
        }

        deinit {
            ncTokens.forEach { NotificationCenter.default.removeObserver($0) }
        }
    }
}

private extension String {
    var collapsingWhitespace: String {
        split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
