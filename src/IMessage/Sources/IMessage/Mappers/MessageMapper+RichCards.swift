import Foundation
import IMDatabase
import PlatformSDK

private let richCardsAttributeName = "__kIMRichCardsAttributeName"
private let urlToTransferMapAttributeName = "__kIMUrlToTransferMapAttributeName"
private let chipListAttributeName = "__kIMChipListAttributeName"

extension Mapper {
    func richCardMessage(partialMessage: MessageDraft, attachments: [PlatformSDK.Attachment]) -> MessageDraft? {
        guard messageRow.text?.contains(richCardPlaceholderCharacter) == true,
              let data = messageRow.attributedBody,
              let fragments = try? AttributedBodyDecoder.fragments(from: data),
              let fragment = fragments.first(where: { $0.attributes[richCardsAttributeName] != nil }),
              let cards = fragment.attributes[richCardsAttributeName] as? [[String: Any]],
              !cards.isEmpty else {
            return nil
        }
        let transferMap = fragment.attributes[urlToTransferMapAttributeName] as? [String: Any] ?? [:]

        var text = ""
        var entities = [PlatformSDK.TextEntity]()
        var mediaTransferGUIDs = [String]()
        var buttons = [PlatformSDK.MessageButton]()

        for card in cards {
            let title = (card["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            let description = (card["cardDescription"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            if title != nil || description != nil, !text.isEmpty {
                text += "\n\n"
            }
            if let title {
                let start = text.unicodeScalars.count
                text += title
                entities.append(PlatformSDK.TextEntity(from: start, to: text.unicodeScalars.count, bold: true))
            }
            if let description {
                text += title == nil ? description : "\n\(description)"
            }

            if let media = card["media"] as? [String: Any] {
                for key in ["mediaUrl", "thumbnailUrl"] {
                    if let url = media[key] as? String,
                       let guid = transferMap[url] as? String,
                       !mediaTransferGUIDs.contains(guid) {
                        mediaTransferGUIDs.append(guid)
                        break
                    }
                }
            }

            let chips = (card["chipList"] as? [String: Any])?[chipListAttributeName] as? [[String: Any]] ?? []
            for chip in chips {
                guard let chip = chip["chip"] as? [String: Any],
                      let label = (chip["suggestion"] as? [String: Any])?["displayText"] as? String,
                      let url = (chip["action"] as? [String: Any])?["url"] as? String,
                      let scheme = URL(string: url)?.scheme?.lowercased(),
                      scheme == "https" || scheme == "http",
                      !buttons.contains(where: { $0.label == label && $0.linkURL == url }) else {
                    continue
                }
                buttons.append(PlatformSDK.MessageButton(label: label, linkURL: url))
            }
        }

        let cardAttachments = mediaTransferGUIDs.compactMap { guid in attachments.first { $0.id == guid } }
        var message = partialMessage
        message.text = text.isEmpty ? nil : text
        message.textAttributes = entities.isEmpty ? nil : PlatformSDK.TextAttributes(entities: entities)
        message.attachments = cardAttachments.isEmpty ? attachments : cardAttachments
        message.buttons = buttons.isEmpty ? nil : buttons
        guard message.text != nil || message.attachments?.isEmpty == false || message.buttons != nil else {
            return nil
        }
        return message
    }
}
