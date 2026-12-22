import Foundation
import IMDatabase
import IMessageCore
import PlatformSDK

func appleDateMilliseconds(_ appleDate: Int?) -> Int64? {
    guard let appleDate, appleDate > 0 else {
        return nil
    }
    return (Int64(appleDate) / 1_000_000) + coreFoundationReferenceDateMilliseconds
}

extension MappedMessageRow {
    var isOutgoingSendCandidate: Bool {
        isFromMe == 1
            && itemType == 0
            && scheduleType == 0
            && associatedMessageGUID?.nonEmpty == nil
    }
}

func appleDateIsTruthy(_ appleDate: Int?) -> Bool {
    appleDate.flatMap(appleDateMilliseconds) != nil
}

func removeObjectReplacementCharacter(_ text: String) -> String {
    guard text.contains(objectReplacementCharacter) else {
        return text
    }
    return text.replacingOccurrences(of: objectReplacementCharacter, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
}

// IMDB stores account logins as `E:foo@bar.com` / `P:+15551234`.
func mapAccountLogin(_ accountLogin: String) -> String {
    switch accountLogin {
    case let value where value.hasPrefix("E:") || value.hasPrefix("P:"):
        return String(value.dropFirst(2))
    default:
        return accountLogin
    }
}

func stringFromDataSlice(_ data: Data, start: Int, length: Int) -> String? {
    guard start >= 0, length >= 0, start + length <= data.count else {
        return nil
    }
    return String(data: data[start ..< start + length], encoding: .utf8)
}

func isUUID(_ string: String) -> Bool {
    UUID(uuidString: string) != nil
}

func parseSize(_ size: String?) -> PlatformSDK.Size? {
    guard let size else {
        return nil
    }
    let trimmed = size.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.first == "{", trimmed.last == "}" else {
        return nil
    }
    let numbers = trimmed.dropFirst().dropLast().split(separator: ",", maxSplits: 1).map {
        $0.trimmingCharacters(in: .whitespaces)
    }
    guard let widthString = numbers[safe: 0],
          let heightString = numbers[safe: 1],
          let width = Int(widthString),
          let height = Int(heightString),
          width > 0,
          height > 0 else {
        return nil
    }
    return PlatformSDK.Size(width: Double(width), height: Double(height))
}

func relativeURL(_ value: Any?) -> String? {
    switch value {
    case let string as String:
        return string
    case let url as URL:
        return url.absoluteString
    case let url as NSURL:
        return url.absoluteString
    case let object as JSONObject:
        return object.string("NS.relative") ?? object.string("relative") ?? object.string("url")
    default:
        return nil
    }
}

func unquote(_ string: String) -> String {
    if string.first == "“", string.last == "”" {
        return String(string.dropFirst().dropLast())
    }
    return string
}

private let tweetURLRegex = try! NSRegularExpression(
    pattern: #"^https?://(?:(?:www|mobile|m)\.)?(?:twitter|x)\.com/([^/?#]+)/status(?:es)?/(\d+)(?:[/?#]|$)"#,
    options: [.caseInsensitive]
)

func parseTweetURL(_ url: String) -> (username: String, tweetID: String)? {
    guard let match = url.firstMatch(against: tweetURLRegex) else {
        return nil
    }
    let username = match[1]
    guard username.lowercased() != "i" else {
        return nil
    }
    return (username: username, tweetID: match[2])
}

private let tweetAuthorPlaceholderNames: Set<String> = [
    "x",
    "twitter",
    "x (formerly twitter)",
]

private let tweetTitleSuffixRegex = try! NSRegularExpression(
    pattern: #"\s+on\s+(?:x|twitter)(?::.*)?$"#,
    options: [.caseInsensitive]
)

func parseTweetAuthorName(from title: String?, username: String) -> String {
    guard let firstLine = title?
        .split(whereSeparator: \.isNewline)
        .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        .first(where: { !$0.isEmpty }) else {
        return ""
    }
    var name = tweetTitleSuffixRegex.stringByReplacingMatches(
        in: firstLine,
        range: NSRange(firstLine.startIndex ..< firstLine.endIndex, in: firstLine),
        withTemplate: ""
    ).trimmingCharacters(in: .whitespacesAndNewlines)
    let handleToken = "(@\(username))"
    if !username.isEmpty,
       let range = name.range(of: handleToken, options: [.caseInsensitive, .backwards]),
       range.upperBound == name.endIndex || name[range.upperBound].isWhitespace {
        name = String(name[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let lowered = name.lowercased()
    if tweetAuthorPlaceholderNames.contains(lowered) || lowered == "@\(username.lowercased())" {
        return ""
    }
    return name
}

private let legacyAssetAccountPlaceholder = "$accountID"

private func legacyAssetURLString(path: String) -> String {
    "asset://\(legacyAssetAccountPlaceholder)/\(path)"
}

struct PluginPayloadAssetRoute {
    enum Kind: String {
        case digitalTouch = "dt"
        case handwriting = "hw"

        var fileExtension: String {
            switch self {
            case .digitalTouch:
                return "mov"
            case .handwriting:
                return "png"
            }
        }

        var assetDescription: String {
            switch self {
            case .digitalTouch:
                return "digital touch"
            case .handwriting:
                return "handwriting"
            }
        }
    }

    let kind: Kind
    let uuid: String
    let rowID: Int

    init(kind: Kind, uuid: String, rowID: Int) {
        self.kind = kind
        self.uuid = uuid
        self.rowID = rowID
    }

    init(kind: Kind, methodName: String) throws {
        let suffix = ".\(kind.fileExtension)"
        let stem = methodName.hasSuffix(suffix)
            ? String(methodName.dropLast(suffix.count))
            : methodName
        let parts = stem.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let rawUUID = parts.first, !rawUUID.isEmpty else {
            throw ErrorMessage("Couldn't fetch \(kind.assetDescription) asset: missing UUID")
        }

        uuid = String(rawUUID)
        self.kind = kind
        guard parts.count > 1, !parts[1].isEmpty else {
            throw ErrorMessage("Couldn't fetch \(kind.assetDescription) asset: missing row ID")
        }
        guard let rowID = Int(parts[1]) else {
            throw ErrorMessage("Couldn't fetch \(kind.assetDescription) asset: invalid row ID")
        }
        self.rowID = rowID
    }

    var fileName: String {
        "\(uuid).\(rowID).\(kind.fileExtension)"
    }

    var legacyAssetPath: String {
        "\(kind.rawValue)/\(fileName)"
    }

    var legacyAssetURL: String {
        legacyAssetURLString(path: legacyAssetPath)
    }
}

func fileAttachmentAssetURL(filePath: String) -> String {
    legacyAssetURLString(path: Array(filePath.utf8).hexString())
}

func digitalTouchAssetURL(uuid: String, rowID: Int) -> String {
    PluginPayloadAssetRoute(kind: .digitalTouch, uuid: uuid, rowID: rowID).legacyAssetURL
}

func handwritingAssetURL(uuid: String, rowID: Int) -> String {
    PluginPayloadAssetRoute(kind: .handwriting, uuid: uuid, rowID: rowID).legacyAssetURL
}

extension String {
    func matches(against regex: NSRegularExpression) -> Bool {
        let range = NSRange(startIndex ..< endIndex, in: self)
        return regex.firstMatch(in: self, range: range) != nil
    }

    func firstMatch(against regex: NSRegularExpression) -> [String]? {
        let range = NSRange(startIndex ..< endIndex, in: self)
        guard let match = regex.firstMatch(in: self, range: range) else {
            return nil
        }
        return (0 ..< match.numberOfRanges).map { index in
            guard let range = Range(match.range(at: index), in: self) else {
                return ""
            }
            return String(self[range])
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension PlatformSDK.TextEntity {
    func offsetting(by offset: Int) -> PlatformSDK.TextEntity {
        PlatformSDK.TextEntity(
            from: from + offset,
            to: to + offset,
            bold: bold,
            italic: italic,
            underline: underline,
            strikethrough: strikethrough,
            quote: quote,
            spoiler: spoiler,
            code: code,
            pre: pre,
            codeLanguage: codeLanguage,
            markdown: markdown,
            replaceWith: replaceWith,
            replaceWithMedia: replaceWithMedia,
            link: link,
            mentionedUser: mentionedUser
        )
    }
}
