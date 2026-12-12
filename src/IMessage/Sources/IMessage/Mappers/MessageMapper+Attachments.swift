import Foundation
import IMDatabase
import IMessageCore
import PlatformSDK

extension Mapper {
    func hasBrandLogoImageAttachment() -> Bool {
        return attachmentRows.contains(where: isBrandLogoImageAttachment)
    }

    func attachment(from attachmentRow: MappedAttachmentRow) -> PlatformSDK.Attachment? {
        guard let transferState = attachmentRow.transferState else {
            return nil
        }
        let ext = attachmentRow.ext ?? ""
        let fileName = attachmentRow.fileName
        let filePath = attachmentRow.filePath
        let id = attachmentRow.attachmentID ?? ""
        let srcURL: String?
        if let filePath, !filePath.isEmpty {
            srcURL = fileURLString(filePath)
        } else {
            srcURL = filePath
        }
        let size = attachmentRow.size.flatMap(PlatformSDK.Size.init(size:))
        let isSticker = attachmentRow.isSticker == 1
        let isFileMissing = ext != "pluginpayloadattachment"
            && filePath.map { !$0.isEmpty && !FileManager.default.fileExists(atPath: $0) } == true
        let loading = transferState != Attachment.IMFileTransferState.finished.rawValue || isFileMissing

        if imageExtensions.contains(ext) || ext == "pluginpayloadattachment" {
            var imageSrcURL = srcURL
            var imageFileSize = attachmentRow.totalBytes.map(Int64.init)
            if ext == "png" {
                imageSrcURL = fileAttachmentAssetURL(filePath: filePath ?? "")
                if let filePath, (try? CgBIPNG.isCgBI(at: URL(fileURLWithPath: filePath))) == true {
                    imageFileSize = nil
                }
            }
            return PlatformSDK.Attachment(
                id: id,
                type: .img,
                size: isSticker ? size.map(stickerDisplaySize(pixelSize:)) : size,
                fileName: fileName,
                fileSize: imageFileSize,
                loading: loading,
                isSticker: isSticker,
                srcURL: imageSrcURL
            )
        }
        if videoExtensions.contains(ext) {
            return PlatformSDK.Attachment(
                id: id,
                type: .video,
                fileName: fileName,
                fileSize: attachmentRow.totalBytes.map(Int64.init),
                loading: loading,
                srcURL: srcURL
            )
        }
        if audioExtensions.contains(ext) {
            return PlatformSDK.Attachment(
                id: id,
                type: .audio,
                fileName: fileName,
                fileSize: attachmentRow.totalBytes.map(Int64.init),
                loading: loading,
                isVoiceNote: messageRow.isAudioMessage == 1,
                srcURL: srcURL
            )
        }
        return PlatformSDK.Attachment(
            id: id,
            type: .unknown,
            fileName: fileName,
            fileSize: attachmentRow.totalBytes.map(Int64.init),
            loading: loading,
            srcURL: srcURL
        )
    }

    func mapItemTypeMessage(partialMessage: MessageDraft) -> MessageDraft? {
        var message = partialMessage
        message.isAction = true
        message.parseTemplate = true
        switch messageRow.itemType {
        case 1:
            message.behavior = .silent
            let removed = messageRow.groupActionType == 1
            let otherID = messageRow.otherID ?? ""
            let otherParticipantID = Hasher.participant.tokenizeRemembering(pii: otherID)
            message.text = removed
                ? "{{sender}} removed {{\(otherParticipantID)}} from the conversation"
                : "{{sender}} added {{\(otherParticipantID)}} to the conversation"
            message.action = removed
                ? .threadParticipantsRemoved(participantIDs: [otherID], actorParticipantID: message.senderID, participants: nil)
                : .threadParticipantsAdded(participantIDs: [otherID], actorParticipantID: message.senderID, participants: nil)
        case 2:
            message.behavior = .silent
            if let title = messageRow.groupTitle {
                message.text = "{{sender}} named the conversation \"\(title)\""
            } else {
                message.text = "{{sender}} removed the name from the conversation"
            }
            message.action = .threadTitleUpdated(title: messageRow.groupTitle, actorParticipantID: message.senderID)
        case 3:
            message.behavior = .silent
            let actionType = messageRow.groupActionType
            switch actionType {
            case 1, 2:
                message.text = actionType == 1 ? "{{sender}} changed the group photo" : "{{sender}} removed the group photo"
                message.attachments = []
                message.action = .threadImgChanged(actorParticipantID: message.senderID)
            case 3, 4, 6:
                message.text = actionType == 6 ? "{{sender}} removed the background" : "{{sender}} changed the background"
            case 0:
                let sender = message.senderID
                message.text = "{{sender}} left the conversation"
                message.action = .threadParticipantsRemoved(participantIDs: [sender], actorParticipantID: sender, participants: nil)
            default:
                break
            }
        case 4:
            message.behavior = .silent
            message.text = messageRow.shareStatus == 1
                ? "{{sender}} stopped sharing location"
                : "{{sender}} started sharing location"
        case 5:
            message.behavior = .silent
            message.text = messageRow.balloonBundleID == BalloonBundleKind.digitalTouch.rawValue
                ? "{{sender}} kept Digital Touch Message from you."
                : "{{sender}} kept an audio message from you."
        case 6:
            message.text = "FaceTime Call"
        default:
            return nil
        }
        return message
    }
}

// Messages stores sticker images at @3x and draws them in points (a 618px sticker shows at 206pt),
// so the pixel size would render stickers three times too large.
private let stickerImageScale = 3.0

func stickerDisplaySize(pixelSize: PlatformSDK.Size) -> PlatformSDK.Size {
    PlatformSDK.Size(width: pixelSize.width / stickerImageScale, height: pixelSize.height / stickerImageScale)
}

private func isBrandLogoImageAttachment(_ attachmentRow: MappedAttachmentRow) -> Bool {
    attachmentRow.transferName == "BrandLogoImage"
}

private extension PlatformSDK.Size {
    init?(size: [String: Int]) {
        guard let width = size["width"], let height = size["height"] else {
            return nil
        }
        self.init(width: Double(width), height: Double(height))
    }
}
