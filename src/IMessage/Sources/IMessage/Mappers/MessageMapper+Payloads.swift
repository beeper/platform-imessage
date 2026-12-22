import Foundation
import IMessageCore
import PlatformSDK

private let nonFileVideoTypes: Set<String> = ["text/html", "application/x-mpegurl", "application/vnd.apple.mpegurl", "audio/mpegurl", "audio/x-mpegurl", "video/mpegurl", "application/dash+xml"]
private let streamingPlaylistExtensions: Set<String> = ["m3u8", "mpd"]

extension Mapper {
    func payloadData() -> Any? {
        guard let data = messageRow.payloadData else {
            return nil
        }
        if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) {
            let normalized = normalizeFoundationObject(plist)
            return unarchiveKeyedPayload(normalized) ?? normalized
        }
        if let object = try? NSKeyedUnarchiver.unarchiveTopLevelObjectWithData(data) {
            return normalizeFoundationObject(object)
        }
        return nil
    }

    func payloadProps(
        from payloadData: Any,
        messageAttachments: [PlatformSDK.Attachment],
        bundleKind: BalloonBundleKind?,
        awaitsRichLinkAttachments: inout Bool
    ) -> MessagePatch {
        guard let bundleKind else {
            return MessagePatch()
        }
        switch bundleKind {
        case .url:
            return urlBalloonProps(
                from: payloadData,
                messageAttachments: messageAttachments,
                awaitsAttachments: &awaitsRichLinkAttachments
            )
        case .applePay:
            return applePayProps(from: payloadData)
        case .findMy:
            return findMyProps(from: payloadData)
        case .gamePigeon:
            return gamePigeonProps(from: payloadData)
        case .polls:
            return pollProps(from: payloadData)
        case .youtube, .digitalTouch, .handwriting, .businessExtension:
            return MessagePatch()
        }
    }

    func urlBalloonProps(
        from payloadData: Any,
        messageAttachments: [PlatformSDK.Attachment],
        awaitsAttachments: inout Bool
    ) -> MessagePatch {
        guard let payload = payloadData as? JSONObject,
              let richLinkMetadata = payload.dictionary("richLinkMetadata") else {
            return MessagePatch()
        }
        let payloadAttachments = pluginPayloadAttachments(from: messageAttachments)
        let failedAttachmentIDs = Set(attachmentRows.compactMap {
            $0.transferStateValue?.isTerminalFailure == true ? $0.attachmentID : nil
        })
        let transferringAttachmentIDs = Set(attachmentRows.compactMap {
            $0.transferStateValue?.isTransferring == true ? $0.attachmentID : nil
        })
        func awaitsPayloadAttachment(at index: Int?) -> Bool {
            guard let index else {
                return false
            }
            if let attachment = payloadAttachments[safe: index],
               failedAttachmentIDs.contains(attachment.id) {
                return false
            }
            return availablePayloadAttachment(payloadAttachments, at: index) == nil
        }
        func isPayloadAttachmentTransferring(at index: Int?) -> Bool {
            guard let index, let attachment = payloadAttachments[safe: index] else {
                return false
            }
            return transferringAttachmentIDs.contains(attachment.id)
        }

        let attachments = richLinkAttachments(richLinkMetadata: richLinkMetadata, payloadAttachments: payloadAttachments)
        let parsedURL = relativeURL(richLinkMetadata["URL"])
        let originalURL = relativeURL(richLinkMetadata["originalURL"])
        let linkURL = originalURL ?? parsedURL
        let imageIndex = richLinkMetadata.dictionary("image")?.int("richLinkImageAttachmentSubstituteIndex")
        let iconIndex = richLinkMetadata.dictionary("icon")?.int("richLinkImageAttachmentSubstituteIndex")
        let alternateIndices = (richLinkMetadata.dictionary("alternateImages")?.array("NS.objects") ?? [])
            .compactMap { ($0 as? JSONObject)?.int("richLinkImageAttachmentSubstituteIndex") }

        if let tweetProps = tweetProps(
            richLinkMetadata: richLinkMetadata,
            payloadAttachments: payloadAttachments,
            attachments: attachments,
            originalURL: originalURL,
            parsedURL: parsedURL
        ) {
            awaitsAttachments = awaitsPayloadAttachment(at: imageIndex)
                || alternateIndices.contains(where: awaitsPayloadAttachment)
                || isPayloadAttachmentTransferring(at: iconIndex)
            return tweetProps
        }

        let iframeURL = relativeURL(richLinkMetadata.dictionary("video")?.dictionary("youTubeURL"))?
            .replacingOccurrences(of: "autoplay=1", with: "")
        let imageAttachment = iframeURL == nil
            ? availablePayloadAttachment(payloadAttachments, at: imageIndex)
            : nil
        guard let linkURL else {
            return MessagePatch()
        }
        if iframeURL != nil {
            awaitsAttachments = awaitsPayloadAttachment(at: iconIndex)
        } else {
            let awaitsImage = awaitsPayloadAttachment(at: imageIndex)
            let awaitsIcon = imageAttachment?.srcURL == nil && !awaitsImage && awaitsPayloadAttachment(at: iconIndex)
            awaitsAttachments = awaitsImage
                || awaitsIcon
                || alternateIndices.contains(where: awaitsPayloadAttachment)
        }
        var favicon: String?
        if imageAttachment?.srcURL == nil,
           let iconIndex,
           let icon = availablePayloadAttachment(payloadAttachments, at: iconIndex) {
            favicon = icon.srcURL
        }
        let title = richLinkMetadata.string("title").flatMap { $0.isEmpty ? nil : $0 }
        let summary = richLinkMetadata.string("summary")
        if imageAttachment?.srcURL == nil, title == nil, summary == nil, favicon == nil {
            return MessagePatch()
        }
        let link = PlatformSDK.MessageLink(
            url: linkURL,
            favicon: favicon,
            img: imageAttachment?.srcURL,
            imgSize: imageAttachment?.size,
            title: title,
            summary: summary
        )
        return MessagePatch(
            attachments: iframeURL == nil ? attachments : [],
            links: [link],
            iframeURL: iframeURL
        )
    }

    func externalVideos(from videos: Any?) -> [PlatformSDK.Attachment] {
        guard let videos = videos as? JSONObject else {
            return []
        }
        return videos.array("NS.objects").compactMap { video -> PlatformSDK.Attachment? in
            guard let video = video as? JSONObject,
                  !nonFileVideoTypes.contains(video.string("type")?.lowercased() ?? ""),
                  let srcURL = relativeURL(video["URL"]),
                  !streamingPlaylistExtensions.contains(URL(string: srcURL)?.pathExtension.lowercased() ?? ""),
                  let size = parseSize(video.string("size")) else {
                return nil
            }
            return PlatformSDK.Attachment(
                id: srcURL,
                type: .video,
                size: size,
                srcURL: srcURL
            )
        }
    }

    func applePayProps(from payloadData: Any) -> MessagePatch {
        guard let payload = payloadData as? JSONObject,
              let objects = payload["NS.objects"] as? [Any],
              let heading = objects.first as? String,
              !heading.hasPrefix("data:;base64,") else {
            return MessagePatch()
        }
        return MessagePatch(textHeading: heading)
    }

    func extensionCardMessage(
        partialMessage: MessageDraft,
        payloadData: Any?,
        bundleKind: BalloonBundleKind?,
        attachments: [PlatformSDK.Attachment],
        awaitsAttachments: inout Bool
    ) -> MessageDraft? {
        guard let bundleID = messageRow.balloonBundleID,
              BalloonBundleKind.isExtensionBalloon(bundleID),
              bundleKind == nil || bundleKind == .youtube,
              messageRow.associatedMessageType == 0 || messageRow.associatedMessageType == 2,
              let payloadData,
              let payload = unwrapDictionary(payloadData) else {
            return nil
        }

        let appName = unsupportedBalloonAppName(bundleID: bundleID, payloadData: payloadData)
        let userInfo = payload["userInfo"].flatMap(unwrapDictionary)
        let caption = userInfo?.string("caption")?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let subcaption = userInfo?.string("subcaption")?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let ldtext = payload.string("ldtext")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty
            .flatMap { $0.contains("$(") ? nil : $0 }

        if let webURL = extensionWebURL(from: payload["URL"]) {
            let imageAttachment = firstAvailableExtensionImageAttachment(
                from: attachments,
                awaitsAttachments: &awaitsAttachments
            )
            let title = caption ?? ldtext ?? appName ?? URL(string: webURL)?.host
            let summary = subcaption.flatMap { $0 == title ? nil : $0 }
            let link = PlatformSDK.MessageLink(
                url: webURL,
                img: imageAttachment?.srcURL,
                imgSize: imageAttachment?.size,
                title: title,
                summary: summary
            )
            var message = partialMessage
            message.textHeading = appName == title ? nil : appName
            message.attachments = attachments.filter { $0.type != .img }
            message.links = [link]
            return message
        }

        guard !attachments.isEmpty else {
            return nil
        }

        let lines = extensionCardLines(caption: caption, subcaption: subcaption, ldtext: ldtext)
        guard appName != nil || !lines.isEmpty else {
            return nil
        }

        var message = partialMessage
        message.textHeading = lines.count == 1 && lines[0] == appName ? nil : appName
        message.text = lines.isEmpty ? nil : lines.joined(separator: "\n")
        message.attachments = attachments
        return message
    }

    private func extensionWebURL(from value: Any?) -> String? {
        guard let raw = relativeURL(value)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let lowered = raw.lowercased()
        let candidate: String
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") {
            candidate = raw
        } else if (lowered.hasPrefix("http%3a") || lowered.hasPrefix("https%3a")),
                  let decoded = raw.removingPercentEncoding {
            candidate = decoded
        } else {
            return nil
        }
        guard let parsed = URL(string: candidate),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host,
              !host.isEmpty else {
            return nil
        }
        return parsed.absoluteString
    }

    private func firstAvailableExtensionImageAttachment(
        from attachments: [PlatformSDK.Attachment],
        awaitsAttachments: inout Bool
    ) -> PlatformSDK.Attachment? {
        let rowsByID = Dictionary(
            attachmentRows.compactMap { row in row.attachmentID.map { ($0, row) } },
            uniquingKeysWith: { first, _ in first }
        )
        var awaiting = false
        for attachment in attachments where attachment.type == .img {
            let row = rowsByID[attachment.id]
            let isOnDisk = row?.filePath.map { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) } ?? false
            if attachment.loading != true, isOnDisk {
                return attachment
            }
            if let state = row?.transferStateValue, !state.isTerminalFailure, state != .finished {
                awaiting = true
            }
        }
        awaitsAttachments = awaiting
        return nil
    }

    private func extensionCardLines(caption: String?, subcaption: String?, ldtext: String?) -> [String] {
        let primary = caption ?? ldtext
        var lines: [String] = []
        if let primary {
            lines.append(primary)
        }
        if let subcaption, subcaption != primary {
            lines.append(subcaption)
        }
        return lines
    }

    func findMyProps(from payloadData: Any) -> MessagePatch {
        guard let payload = unwrapDictionary(payloadData) else {
            return MessagePatch(textHeading: "Find My")
        }
        let heading = pluginPayloadAppName(payload.string("an")) ?? "Find My"
        let footer = payload.string("ldtext").flatMap(\.nonEmpty)
        let location = findMyLocation(from: payload["URL"]).map { location in
            [
                "type": "LOCATION",
                "location": location.jsonObject,
            ]
        }
        return MessagePatch(textHeading: heading, textFooter: footer, extra: location)
    }

    func pollProps(from payloadData: Any) -> MessagePatch {
        guard let payload = unwrapDictionary(payloadData) else {
            return MessagePatch(textHeading: "Poll")
        }
        let text = pollText(from: pollPayload(from: payload["URL"]))
        return MessagePatch(
            text: text,
            textHeading: "Poll"
        )
    }

    func gamePigeonProps(from payloadData: Any) -> MessagePatch {
        guard let payload = unwrapDictionary(payloadData) else {
            return MessagePatch(textHeading: gamePigeonDisplayName)
        }
        let game = payload.string("ldtext")
        let caption = payload["userInfo"].flatMap(unwrapDictionary)?.string("caption")?.nonEmpty
        return MessagePatch(
            textHeading: gamePigeonHeading(for: game),
            textFooter: caption
        )
    }

    func parseSummaryInfo() -> JSONObject {
        guard let data = messageRow.messageSummaryInfo,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) else {
            return [:]
        }
        return normalizeFoundationObject(plist) as? JSONObject ?? [:]
    }

    private func availablePayloadAttachment(_ payloadAttachments: [PlatformSDK.Attachment], at index: Int?) -> PlatformSDK.Attachment? {
        guard let index,
              let attachment = payloadAttachments[safe: index],
              attachment.loading != true,
              let path = attachment.srcURL.flatMap(URL.init(string:))?.path,
              FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        return attachment
    }

    private func pluginPayloadAttachments(from attachments: [PlatformSDK.Attachment]) -> [PlatformSDK.Attachment] {
        attachments.filter {
            $0.fileName?.lowercased().hasSuffix(".pluginpayloadattachment") == true
        }
    }

    private func richLinkAttachments(
        richLinkMetadata: JSONObject,
        payloadAttachments: [PlatformSDK.Attachment]
    ) -> [PlatformSDK.Attachment] {
        let alternateImages = richLinkMetadata.dictionary("alternateImages")?.array("NS.objects") ?? []
        let alternates = alternateImages.compactMap { alternate -> PlatformSDK.Attachment? in
            guard let index = (alternate as? JSONObject)?.int("richLinkImageAttachmentSubstituteIndex") else {
                return nil
            }
            return availablePayloadAttachment(payloadAttachments, at: index)
        }
        guard let videos = richLinkMetadata["videos"] else {
            return alternates
        }
        return externalVideos(from: videos) + alternates
    }

    private func tweetProps(
        richLinkMetadata: JSONObject,
        payloadAttachments: [PlatformSDK.Attachment],
        attachments: [PlatformSDK.Attachment],
        originalURL: String?,
        parsedURL: String?
    ) -> MessagePatch? {
        let matchedTweet: (url: String, parsed: (username: String, tweetID: String))?
        if let originalURL, let parsed = parseTweetURL(originalURL) {
            matchedTweet = (originalURL, parsed)
        } else if let parsedURL, let parsed = parseTweetURL(parsedURL) {
            matchedTweet = (parsedURL, parsed)
        } else {
            matchedTweet = nil
        }
        guard let (tweetURL, parsedTweet) = matchedTweet else {
            return nil
        }
        let iconIndex = richLinkMetadata.dictionary("icon")?.int("richLinkImageAttachmentSubstituteIndex")
        let imgURL = availablePayloadAttachment(payloadAttachments, at: iconIndex)?.srcURL ?? ""
        let imageIndex = richLinkMetadata.dictionary("image")?.int("richLinkImageAttachmentSubstituteIndex")
        var tweetAttachments = availablePayloadAttachment(payloadAttachments, at: imageIndex).map { [$0] } ?? []
        tweetAttachments.append(contentsOf: attachments)
        let text = unquote(richLinkMetadata.string("summary") ?? "")
        guard !tweetAttachments.isEmpty || !text.isEmpty else {
            return nil
        }
        let user = PlatformSDK.Tweet.User(
            imgURL: imgURL,
            name: parseTweetAuthorName(from: richLinkMetadata.string("title"), username: parsedTweet.username),
            username: parsedTweet.username
        )
        return MessagePatch(
            tweets: [
                PlatformSDK.Tweet(
                    id: parsedTweet.tweetID,
                    user: user,
                    text: text,
                    url: tweetURL,
                    attachments: tweetAttachments
                ),
            ],
            links: []
        )
    }

    private func findMyLocation(from urlValue: Any?) -> FindMyLocation? {
        guard let url = relativeURL(urlValue),
              let encodedPayload = findMyQueryParameter("FindMyMessagePayloadZippedDataKey", in: url),
              let compressed = Data(base64Encoded: encodedPayload),
              let data = try? (compressed as NSData).decompressed(using: .zlib) as Data,
              let payload = try? JSONDecoder().decode(FindMyPayload.self, from: data) else {
            return nil
        }
        return payload.initialLocation
    }

    private func pollPayload(from urlValue: Any?) -> JSONObject? {
        guard let url = relativeURL(urlValue),
              let encodedPayload = dataURLPayload(from: url),
              let data = Data(base64Encoded: encodedPayload),
              let payload = try? JSONSerialization.jsonObject(with: data) as? JSONObject else {
            return nil
        }
        return payload
    }

    private func pollText(from payload: JSONObject?) -> String? {
        guard let item = payload?.dictionary("item") else {
            return nil
        }

        let title = item.string("title").flatMap(\.nonEmpty)
        let options = pollOptionLines(from: item)
        let optionList = options.isEmpty ? nil : options.joined(separator: "\n")
        let sections = [title, optionList].compactMap(\.self)

        guard !sections.isEmpty else {
            return nil
        }
        return sections.joined(separator: "\n\n")
    }

    private func pollOptionLines(from item: JSONObject) -> [String] {
        item.array("orderedPollOptions")
            .compactMap(pollOptionText)
            .enumerated()
            .map { offset, option in
                "\(offset + 1). \(option)"
            }
    }

    private func pollOptionText(from option: Any) -> String? {
        guard let option = option as? JSONObject else {
            return nil
        }
        return option.string("text").flatMap(\.nonEmpty)
            ?? option.string("attributedText").flatMap(\.nonEmpty)
    }

    func dataURLPayload(from url: String) -> String? {
        guard url.hasPrefix("data:"),
              let commaIndex = url.firstIndex(of: ",") else {
            return nil
        }
        let payloadStart = url.index(after: commaIndex)
        let payloadEnd = url[payloadStart...].firstIndex(of: "?") ?? url.endIndex
        let encoded = String(url[payloadStart ..< payloadEnd])
        return encoded.removingPercentEncoding ?? encoded
    }

    private func findMyQueryParameter(_ name: String, in url: String) -> String? {
        let componentsString = url.contains("?") ? url : "?\(url)"
        return URLComponents(string: componentsString)?
            .queryItems?
            .first { $0.name == name }?
            .value
    }
}

private struct FindMyPayload: Decodable {
    let initialLocation: FindMyLocation
}

private struct FindMyLocation: Decodable {
    let latitude: Double
    let longitude: Double

    var jsonObject: JSONObject {
        [
            "latitude": latitude,
            "longitude": longitude,
        ]
    }
}
