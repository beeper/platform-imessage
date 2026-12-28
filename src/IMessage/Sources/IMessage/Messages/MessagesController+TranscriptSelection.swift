import AccessibilityControl
import Foundation
import IMDatabase
import IMessageCore

enum TranscriptSelectionResult: String {
    case matched
    case mismatch
    case ambiguous
    case empty
    case unavailable
}

struct TranscriptVerificationContext {
    let allowedChatGUIDList: [GUID<Chat>]
    let allowedChatGUIDs: Set<GUID<Chat>>
    let expectedWindows: [[MessageCellMatcher]]
    let overlayWindow: [MessageCellMatcher]?
}

final class TranscriptVerificationCache {
    enum AnchorUniqueness {
        case unique
        case collided
        case inconclusive
    }

    private struct BubbleKey: Hashable {
        let isFromMe: Bool
        let role: String?
        let balloonText: String?
        let description: String
    }

    private struct UniquenessKey: Hashable {
        let needle: String
        let isFromMe: Bool
        let visible: [BubbleKey]
    }

    private var uniquenessResults = [UniquenessKey: AnchorUniqueness]()

    func cachedUniqueness(
        needle: String,
        isFromMe: Bool,
        visible: [MessagesAppElements.BubbleSnapshot],
        compute: () -> AnchorUniqueness
    ) -> AnchorUniqueness {
        let key = UniquenessKey(
            needle: needle,
            isFromMe: isFromMe,
            visible: visible.map {
                BubbleKey(isFromMe: $0.isFromMe, role: $0.role, balloonText: $0.balloonText, description: $0.description)
            }
        )
        if let cached = uniquenessResults[key] {
            return cached
        }
        let result = compute()
        uniquenessResults[key] = result
        return result
    }
}

extension MessagesController {
    func makeTranscriptVerificationContext(threadID: String, deepLink: MessagesDeepLink) -> TranscriptVerificationContext? {
        guard let database = try? db else { return nil }

        let targetGUID = GUID<Chat>(stringLiteral: threadID)
        var additionalIdentifiers = [String]()
        if let (_, type, address) = splitThreadID(threadID), type == MessagesDeepLink.singleThreadType {
            additionalIdentifiers = contacts?.relatedAddresses(for: String(address)) ?? []
        }

        let allowedList = (try? database.siblingChatGUIDs(for: targetGUID, additionalIdentifiers: additionalIdentifiers)) ?? [targetGUID]
        let allowedSet = Set(allowedList)

        var expectedWindows = [[MessageCellMatcher]]()
        if let latest = try? database.latestRenderedMessages(in: allowedList, limit: 20) {
            let matchers = latest.flatMap(Self.transcriptMatchers(for:))
            if !matchers.isEmpty {
                expectedWindows.append(matchers)
            }
        }

        var overlayWindow: [MessageCellMatcher]?
        if let messageGUID = deepLink.targetMessageGUID,
           let (targetMessage, messageChatGUID) = try? database.message(with: GUID<Message>(stringLiteral: messageGUID), withAttachments: false),
           allowedSet.contains(messageChatGUID) {
            let before = (try? database.renderedMessages(in: allowedList, relativeTo: targetMessage, direction: .newestFirst, limit: 8))?.reversed() ?? []
            let after = (try? database.renderedMessages(in: allowedList, relativeTo: targetMessage, direction: .oldestFirst, limit: 8)) ?? []
            let centered = (Array(before) + [targetMessage] + after).flatMap(Self.transcriptMatchers(for:))
            if !centered.isEmpty {
                expectedWindows.append(centered)
            }

            if deepLink.targetMessageOverlay {
                let originatorGUID = targetMessage.threadOriginatorGUID ?? targetMessage.guid
                if let threadMessages = try? database.renderedMessagesInThread(originatorGUID: originatorGUID, in: allowedList, limit: 20) {
                    let threadMatchers = threadMessages.flatMap(Self.transcriptMatchers(for:))
                    if !threadMatchers.isEmpty {
                        overlayWindow = threadMatchers
                    }
                }
            }
        }

        return TranscriptVerificationContext(
            allowedChatGUIDList: allowedList,
            allowedChatGUIDs: allowedSet,
            expectedWindows: expectedWindows,
            overlayWindow: overlayWindow
        )
    }

    func verifyTranscriptSelection(
        context: TranscriptVerificationContext,
        deepLink: MessagesDeepLink?,
        cache: TranscriptVerificationCache
    ) async -> TranscriptSelectionResult {
        guard !context.expectedWindows.isEmpty || context.overlayWindow != nil else {
            return .empty
        }

        if deepLink?.targetMessageOverlay == true,
           let overlayWindow = context.overlayWindow,
           let replyTranscript = await elements.openReplyTranscriptView,
           let visible = try? MessagesAppElements.bubbleSnapshots(in: replyTranscript, limit: 8),
           !visible.isEmpty {
            let overlayResult = evaluateTranscriptMatch(
                visible: visible,
                windows: [overlayWindow],
                allowedChatGUIDs: context.allowedChatGUIDs,
                cache: cache
            )
            if overlayResult == .matched {
                return .matched
            }
        }

        guard let transcript = try? await elements.transcriptView else {
            return .unavailable
        }
        guard let visible = try? MessagesAppElements.bubbleSnapshots(in: transcript, limit: 8) else {
            return .unavailable
        }
        guard !visible.isEmpty else {
            return .empty
        }

        let initial = evaluateTranscriptMatch(
            visible: visible,
            windows: context.expectedWindows,
            allowedChatGUIDs: context.allowedChatGUIDs,
            cache: cache
        )
        if initial == .mismatch,
           let database = try? db,
           let refreshed = try? database.latestRenderedMessages(in: context.allowedChatGUIDList, limit: 20) {
            let refreshedMatchers = refreshed.flatMap(Self.transcriptMatchers(for:))
            if !refreshedMatchers.isEmpty, refreshedMatchers != context.expectedWindows.first {
                return evaluateTranscriptMatch(
                    visible: visible,
                    windows: [refreshedMatchers],
                    allowedChatGUIDs: context.allowedChatGUIDs,
                    cache: cache
                )
            }
        }
        return initial
    }

    private func evaluateTranscriptMatch(
        visible: [MessagesAppElements.BubbleSnapshot],
        windows: [[MessageCellMatcher]],
        allowedChatGUIDs: Set<GUID<Chat>>,
        cache: TranscriptVerificationCache
    ) -> TranscriptSelectionResult {
        guard let matched = windows.lazy.compactMap({ Self.matchingSlice(of: visible, in: $0) }).first else {
            return .mismatch
        }

        let anchors = Self.rankedIdentifyingAnchors(in: matched, visible: visible)
        guard !anchors.isEmpty else {
            return .ambiguous
        }

        guard let database = try? db else {
            return .unavailable
        }

        for anchorIndex in anchors.prefix(2) {
            let anchor = matched[anchorIndex]
            switch checkAnchorUniqueness(
                anchor: anchor,
                anchorIndex: anchorIndex,
                visible: visible,
                excludingChatGUIDs: allowedChatGUIDs,
                database: database,
                cache: cache
            ) {
            case .unique:
                return .matched
            case .collided:
                return .ambiguous
            case .inconclusive:
                continue
            }
        }

        return .ambiguous
    }

    private func checkAnchorUniqueness(
        anchor: MessageCellMatcher,
        anchorIndex: Int,
        visible: [MessagesAppElements.BubbleSnapshot],
        excludingChatGUIDs: Set<GUID<Chat>>,
        database: IMDatabase,
        cache: TranscriptVerificationCache
    ) -> TranscriptVerificationCache.AnchorUniqueness {
        guard let text = anchor.text, anchor.kind == .text || anchor.kind == .url else {
            return .inconclusive
        }

        return cache.cachedUniqueness(needle: text, isFromMe: anchor.isFromMe, visible: visible) {
            let candidateCap = 50
            guard let candidates = try? database.otherChatRenderedCandidates(
                containingText: text,
                isFromMe: anchor.isFromMe,
                excludingChatGUIDs: excludingChatGUIDs,
                limit: candidateCap
            ) else {
                return .inconclusive
            }

            if candidates.isEmpty {
                return .unique
            }

            let hitCap = candidates.count >= candidateCap
            let visibleAnchor = visible[anchorIndex]
            let beforeCount = anchorIndex
            let afterCount = visible.count - 1 - anchorIndex

            for (otherGUID, otherMessage) in candidates {
                let messageMatchers = Self.transcriptMatchers(for: otherMessage)
                guard messageMatchers.contains(where: { MessagesAppElements.matches(visibleAnchor, matcher: $0) }) else {
                    continue
                }
                if visible.count == 1 {
                    return .collided
                }
                let otherSiblingGUIDs = (try? database.siblingChatGUIDs(for: otherGUID)) ?? [otherGUID]
                let before = beforeCount > 0
                    ? ((try? database.renderedMessages(in: otherSiblingGUIDs, relativeTo: otherMessage, direction: .newestFirst, limit: beforeCount + 2))?.reversed() ?? [])
                    : []
                let after = afterCount > 0
                    ? ((try? database.renderedMessages(in: otherSiblingGUIDs, relativeTo: otherMessage, direction: .oldestFirst, limit: afterCount + 2)) ?? [])
                    : []
                let otherMatchers = (Array(before) + [otherMessage] + after).flatMap(Self.transcriptMatchers(for:))
                if Self.matchingSlice(of: visible, in: otherMatchers) != nil {
                    return .collided
                }
            }

            return hitCap ? .inconclusive : .unique
        }
    }

    private static func transcriptMatchers(for message: Message) -> [MessageCellMatcher] {
        let parts = message.parts
        if parts.isEmpty {
            return renderedParts(of: message) ?? []
        }
        var result = [MessageCellMatcher]()
        for part in parts {
            let matcher = cellMatcher(for: message, part: part)
            if matcher.kind == .attachment, result.last?.kind == .attachment {
                continue
            }
            result.append(matcher)
        }
        return result
    }

    private static func matchingSlice(
        of visible: [MessagesAppElements.BubbleSnapshot],
        in expected: [MessageCellMatcher]
    ) -> [MessageCellMatcher]? {
        guard !visible.isEmpty, visible.count <= expected.count else { return nil }
        for start in stride(from: expected.count - visible.count, through: 0, by: -1) {
            var allMatched = true
            for offset in 0 ..< visible.count {
                if !MessagesAppElements.matches(visible[offset], matcher: expected[start + offset]) {
                    allMatched = false
                    break
                }
            }
            if allMatched {
                return Array(expected[start ..< (start + visible.count)])
            }
        }
        return nil
    }

    private static func rankedIdentifyingAnchors(
        in matched: [MessageCellMatcher],
        visible: [MessagesAppElements.BubbleSnapshot]
    ) -> [Int] {
        let scored: [(index: Int, length: Int)] = matched.enumerated().compactMap { index, matcher in
            guard let text = matcher.text, !text.isEmpty else { return nil }
            switch matcher.kind {
            case .text:
                break
            case .url:
                guard visible[index].balloonText != nil else { return nil }
            case .attachment, .other:
                return nil
            }
            if visible.count == 1, text.count < 12 {
                return nil
            }
            return (index, text.count)
        }
        return scored.sorted { lhs, rhs in
            if lhs.length != rhs.length { return lhs.length > rhs.length }
            return lhs.index > rhs.index
        }.map(\.index)
    }
}
