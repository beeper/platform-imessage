import Foundation
import IMDatabase
import IMessageCore

enum MessageCellResolution: Equatable {
    case direct(partIndex: Int?)
    case closestSelectable
    case partNotFound
}

// Pure branch selection, split out so it's unit-testable without a live Messages.app.
//   partIndex != nil ... address the part directly via p:N/guid
//   overlay / no parts . direct bare-GUID link
//   otherwise .......... closest-selectable fallback
func resolveMessageCellResolution(
    partIndex: Int?,
    partCount: Int,
    targetPartExists: Bool,
    overlay: Bool
) -> MessageCellResolution {
    if partIndex != nil, !targetPartExists {
        return .partNotFound
    }
    if overlay || partCount == 0 || partIndex != nil {
        return .direct(partIndex: partIndex)
    }
    return targetPartExists ? .closestSelectable : .partNotFound
}

extension MessagesController {
    func resolveMessageCell(
        threadID _: String,
        messageGUID: String,
        partIndex: Int?,
        allowOverlay: Bool = true,
        allowOverlayForReply: Bool = false
    ) throws -> MessageCell {
        let guid = GUID<Message>(stringLiteral: messageGUID)

        guard let (message, chatGUID) = try db.message(with: guid, withAttachments: false) else {
            throw ErrorMessage("Could not find message \(messageGUID)")
        }

        let cellID: String? = isSonomaOrUp ? nil : message.balloonBundleID
        let isReply: Bool = message.threadOriginatorGUID != nil
        let overlay: Bool = allowOverlay && isMontereyOrUp && (!isReply || allowOverlayForReply)
        let parts = message.parts
        let targetPart = partIndex.map { idx in
            parts.first { $0.index.rawValue == idx }
        } ?? (parts.count == 1 ? parts[0] : parts.first { $0.index.rawValue == 0 })

        let database = try db
        let siblingGUIDs = (try? database.siblingChatGUIDs(for: chatGUID)) ?? [chatGUID]

        if isReply, !overlay {
            if (partIndex != nil || !parts.isEmpty), targetPart == nil {
                throw ErrorMessage("Could not find the target part")
            }
            let target = Self.cellMatcher(for: message, part: targetPart)
            let neighbors = Self.neighborMatchers(
                for: message,
                targetPart: targetPart,
                in: siblingGUIDs,
                db: database
            )
            let hasDuplicateNearby = neighbors.contains { $0.matcher == target }
            return MessageCell(
                messageGUID: messageGUID,
                partIndex: partIndex,
                axOffset: 0,
                cellID: cellID,
                cellRole: nil,
                overlay: false,
                content: MessageCellContent(
                    target: target,
                    neighbors: neighbors,
                    hasDuplicateTargetNearby: hasDuplicateNearby
                )
            )
        }

        switch resolveMessageCellResolution(
            partIndex: partIndex,
            partCount: parts.count,
            targetPartExists: targetPart != nil,
            overlay: overlay
        ) {
        case .partNotFound:
            throw ErrorMessage("Could not find the target part")

        case let .direct(directPartIndex):
            return MessageCell(
                messageGUID: messageGUID,
                partIndex: overlay && isReply ? nil : directPartIndex,
                axOffset: 0,
                cellID: cellID,
                cellRole: nil,
                overlay: overlay
            )

        case .closestSelectable:
            guard let targetPart else {
                throw ErrorMessage("Could not find the target part")
            }
            guard let closest = try database.findClosestSelectablePart(from: targetPart, parentMessage: message, in: siblingGUIDs) else {
                throw ErrorMessage("Could not resolve selectable message cell")
            }
            return MessageCell(
                messageGUID: closest.closestSelectable.parentMessageGUID.description,
                partIndex: nil,
                axOffset: closest.offsetFromTarget,
                cellID: cellID,
                cellRole: nil,
                overlay: false
            )
        }
    }

    static func normalizedLinkHost(from raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty else { return nil }
        let url = URL(string: trimmed).flatMap { $0.host != nil ? $0 : nil }
            ?? URL(string: "https://\(trimmed)")
        guard var host = url?.host?.lowercased().nonEmpty else { return nil }
        if host.hasPrefix("www.") {
            host = String(host.dropFirst(4))
        }
        return host.nonEmpty
    }

    static func cellMatcher(for message: Message, part: Message.Part?) -> MessageCellMatcher {
        let rawText = (part?.attributedSubstring.string ?? message.text?.unwrappingSensitiveData())?
            .replacingOccurrences(of: "\u{fffc}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty

        if message.balloonBundleID == BalloonBundleKind.url.rawValue {
            return MessageCellMatcher(
                kind: .url,
                text: rawText,
                linkHost: normalizedLinkHost(from: rawText),
                isFromMe: message.isFromMe
            )
        }
        if part?.replacedWithObject == true || (part == nil && message.text?.unwrappingSensitiveData().contains("\u{fffc}") == true && rawText == nil) {
            return MessageCellMatcher(
                kind: .attachment,
                text: nil,
                linkHost: nil,
                isFromMe: message.isFromMe
            )
        }
        if message.balloonBundleID == nil, let rawText {
            return MessageCellMatcher(
                kind: .text,
                text: rawText,
                linkHost: nil,
                isFromMe: message.isFromMe
            )
        }
        return MessageCellMatcher(
            kind: .other,
            text: rawText,
            linkHost: nil,
            isFromMe: message.isFromMe
        )
    }

    static func renderedParts(of message: Message) -> [MessageCellMatcher]? {
        let parts = message.parts
        if parts.isEmpty {
            let raw = message.text?.unwrappingSensitiveData()
            let hasObject = raw?.contains("\u{fffc}") == true
            let rawText = raw?
                .replacingOccurrences(of: "\u{fffc}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nonEmpty
            guard rawText != nil || hasObject || message.balloonBundleID != nil else { return [] }
            return [cellMatcher(for: message, part: nil)]
        }
        let attachmentCount = parts.filter(\.replacedWithObject).count
        if attachmentCount >= 2 {
            return nil
        }
        return parts.map { cellMatcher(for: message, part: $0) }
    }

    private static func neighborMatchers(
        for message: Message,
        targetPart: Message.Part?,
        in chatGUIDs: [GUID<Chat>],
        db: IMDatabase
    ) -> [MessageCellNeighbor] {
        let maxNeighborsPerSide = 8
        var result = [MessageCellNeighbor]()
        let ownParts = message.parts

        var beforeOffset = -1
        if let targetPart {
            for part in ownParts.filter({ $0.index < targetPart.index }).reversed() {
                if part.replacedWithObject, ownParts.filter(\.replacedWithObject).count >= 2 {
                    beforeOffset = -(maxNeighborsPerSide + 1)
                    break
                }
                result.append(MessageCellNeighbor(offset: beforeOffset, matcher: cellMatcher(for: message, part: part)))
                beforeOffset -= 1
                if abs(beforeOffset) > maxNeighborsPerSide { break }
            }
        }
        if abs(beforeOffset) <= maxNeighborsPerSide,
           let beforeMessages = try? db.renderedMessages(in: chatGUIDs, relativeTo: message, direction: .newestFirst, limit: maxNeighborsPerSide) {
            outerBefore: for prev in beforeMessages {
                guard let matchers = renderedParts(of: prev) else { break }
                for matcher in matchers.reversed() {
                    result.append(MessageCellNeighbor(offset: beforeOffset, matcher: matcher))
                    beforeOffset -= 1
                    if abs(beforeOffset) > maxNeighborsPerSide { break outerBefore }
                }
            }
        }

        var afterOffset = 1
        if let targetPart {
            for part in ownParts.filter({ $0.index > targetPart.index }) {
                if part.replacedWithObject, ownParts.filter(\.replacedWithObject).count >= 2 {
                    afterOffset = maxNeighborsPerSide + 1
                    break
                }
                result.append(MessageCellNeighbor(offset: afterOffset, matcher: cellMatcher(for: message, part: part)))
                afterOffset += 1
                if afterOffset > maxNeighborsPerSide { break }
            }
        }
        if afterOffset <= maxNeighborsPerSide,
           let afterMessages = try? db.renderedMessages(in: chatGUIDs, relativeTo: message, direction: .oldestFirst, limit: maxNeighborsPerSide) {
            outerAfter: for next in afterMessages {
                guard let matchers = renderedParts(of: next) else { break }
                for matcher in matchers {
                    result.append(MessageCellNeighbor(offset: afterOffset, matcher: matcher))
                    afterOffset += 1
                    if afterOffset > maxNeighborsPerSide { break outerAfter }
                }
            }
        }

        return result.sorted { abs($0.offset) < abs($1.offset) }
    }
}
