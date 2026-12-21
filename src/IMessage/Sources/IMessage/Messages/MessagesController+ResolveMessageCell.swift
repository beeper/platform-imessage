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
        let targetPartIndex = partIndex ?? 0
        let parts = message.parts
        let targetPart = parts.first { $0.index.rawValue == targetPartIndex }

        if isReply, !overlay {
            guard let targetPart, !targetPart.replacedWithObject,
                  let text = targetPart.attributedSubstring.string.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            else {
                throw ErrorMessage("Could not find text to match the reply's message cell")
            }
            return MessageCell(
                messageGUID: messageGUID,
                partIndex: partIndex,
                axOffset: 0,
                cellID: cellID,
                cellRole: nil,
                overlay: false,
                content: MessageCellContent(text: text, isFromMe: message.isFromMe)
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
            guard let closest = try db.findClosestSelectablePart(from: targetPart, parentMessage: message, in: chatGUID) else {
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
}
