public struct CharacterPickerSearch {
    public var emoji: Character

    public var baseEmoji: Character

    public var query: String

    /// zero-indexed
    public var position: Int

    public init(finding emoji: Character) throws {
        let baseEmoji = Self.resolveBaseEmoji(for: emoji)
        let baseString = String(baseEmoji)
        let candidateStrings = baseString.contains("\u{fe0f}") ? [baseString] : [baseString + "\u{fe0f}", baseString]
        var localizedNames: [String] = []
        for candidate in candidateStrings {
            if let name = try CPKDefaultDataSource.localizedName(for: candidate),
               !localizedNames.contains(name) {
                localizedNames.append(name)
            }
        }
        guard !localizedNames.isEmpty else {
            throw Error.noLocalizedName
        }

        var queriesToAttempt: [String] = []
        for localizedName in localizedNames {
            for query in [
                localizedName,
                // these would only work on english locales:
                localizedName.replacingOccurrences(of: "flag of ", with: ""),
                localizedName.split(separator: " ").first.map(String.init),
            ].compactMap({ $0 }) where !queriesToAttempt.contains(query) {
                queriesToAttempt.append(query)
            }
        }
        if !queriesToAttempt.contains("flag") {
            queriesToAttempt.append("flag")
        }

        let firstSuceedingQuery = try queriesToAttempt
            .lazy
            .compactMap { query -> (String, Int)? in
                let results = try CPKDefaultDataSource.query(query)
                guard !results.isEmpty,
                      let position = results.firstIndex(where: { Self.matchesBase(baseEmoji, $0) })
                else { return nil }
                return (query, position)
            }
            .first

        guard let firstSuceedingQuery else {
            // exhausted all queries, couldn't find where the emoji is in the picker
            throw Error.noSucceedingQuery
        }

        self.emoji = emoji
        self.baseEmoji = baseEmoji
        (query, position) = firstSuceedingQuery
    }

    public func matches(_ result: String) -> Bool {
        Self.matchesBase(baseEmoji, result)
    }

    public func matchesExact(_ result: String) -> Bool {
        Self.matchesExact(emoji, result)
    }

    public static func matchesExact(_ emoji: Character, _ result: String) -> Bool {
        guard result.count == 1 else { return false }
        return strippingVariantSelectors(result) == strippingVariantSelectors(String(emoji))
    }

    public static func matchesBase(_ emoji: Character, _ result: String) -> Bool {
        guard result.count == 1, let candidate = result.first else { return false }
        let target = normalizedBaseString(String(resolveBaseEmoji(for: emoji)))
        if normalizedBaseString(result) == target {
            return true
        }
        guard containsSkinToneModifier(result),
              let resolvedBase = try? EMFEmojiToken(character: candidate).baseString
        else { return false }
        return strippingVariantSelectors(resolvedBase) == target
    }

    public static func strippingSkinToneModifiers(_ string: String) -> String {
        String(string.unicodeScalars.filter { !(0x1F3FB...0x1F3FF).contains($0.value) })
    }

    private static func resolveBaseEmoji(for emoji: Character) -> Character {
        if let base = try? EMFEmojiToken(character: emoji).baseString,
           base.count == 1,
           let first = base.first {
            return first
        }
        let stripped = strippingSkinToneModifiers(String(emoji))
        return stripped.count == 1 ? stripped.first! : emoji
    }

    private static func containsSkinToneModifier(_ string: String) -> Bool {
        string.unicodeScalars.contains { (0x1F3FB...0x1F3FF).contains($0.value) }
    }

    private static func strippingVariantSelectors(_ string: String) -> String {
        // U+FE0F = "emoji variant, please"
        // U+FE0E = "text variant, please"
        String(string.unicodeScalars.filter { $0 != "\u{fe0f}" && $0 != "\u{fe0e}" })
    }

    private static func normalizedBaseString(_ string: String) -> String {
        strippingVariantSelectors(strippingSkinToneModifiers(string))
    }

    public enum Error: Swift.Error, Hashable {
        case noLocalizedName
        case noEmojiSearchEngine
        case noSucceedingQuery
    }
}
