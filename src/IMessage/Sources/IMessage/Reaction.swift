import EmojiSPI
import Foundation
import IMessageCore

struct ReactionSearchError: Error, CustomStringConvertible {
    let emoji: Character
    let underlying: Error

    var description: String { "Can't react with \"\(emoji)\": \(underlying)" }
}

struct ReactionNotActiveError: Error, CustomStringConvertible {
    let reactionKey: String

    var description: String { "Can't remove \"\(reactionKey)\": it isn't your current reaction on this message" }
}

enum Reaction {
    case heart
    case like
    case dislike
    case laugh
    case emphasize
    case question
    case custom(emoji: Character)

    /// returns nil for custom emojis
    var index: Int? {
        switch self {
        case .heart: 0
        case .like: 1
        case .dislike: 2
        case .laugh: 3
        case .emphasize: 4
        case .question: 5
        default: nil
        }
    }

    /// (sequoia and up) returns nil for custom emojis
    var id: String? {
        switch self {
        case .heart: "heart"
        case .like: "thumbsUp"
        case .dislike: "thumbsDown"
        case .laugh: "ha"
        case .emphasize: "exclamation"
        case .question: "questionMark"
        default: nil
        }
    }

    var idOrEmoji: String {
        switch self {
        case let .custom(emoji): String(emoji)
        default: id!
        }
    }

    var directActionTitle: String {
        switch self {
        case .heart: LocalizedStrings.reactionHeart
        case .like: LocalizedStrings.reactionThumbsUp
        case .dislike: LocalizedStrings.reactionThumbsDown
        case .laugh: LocalizedStrings.reactionHa
        case .emphasize: LocalizedStrings.reactionExclamation
        case .question: LocalizedStrings.reactionQuestionMark
        case let .custom(emoji): String(emoji)
        }
    }

    /// Creates a reaction from a reaction key (as vended to clients via the object keys in `PlatformInfo.reactions`).
    ///
    /// These are only effectively used when running under macOS Sonoma and earlier, because Sequoia introduces
    /// support for arbitrary emojis. This results in `canReactWithAllEmojis` being set to `true` in the platform info.
    init?(platformSDKReactionKey key: String) {
        switch key {
        case "heart": self = .heart
        case "like": self = .like
        case "dislike": self = .dislike
        case "laugh": self = .laugh
        case "emphasize": self = .emphasize
        case "question": self = .question
        default: return nil
        }
    }

    /// Creates a classic Tapback from exactly the six emojis that depict one, with or without U+FE0F.
    /// Skin tones, ZWJ sequences, and text presentation (U+FE0E) are different emojis and return nil.
    init?(classicTapbackEmoji emoji: String) {
        switch emoji {
        /* ❤️ */ case "\u{2764}", "\u{2764}\u{fe0f}": self = .heart
        /* 👍 */ case "\u{1f44d}", "\u{1f44d}\u{fe0f}": self = .like
        /* 👎 */ case "\u{1f44e}", "\u{1f44e}\u{fe0f}": self = .dislike
        /* 😂 */ case "\u{1f602}", "\u{1f602}\u{fe0f}": self = .laugh
        /* ‼️ */ case "\u{203c}", "\u{203c}\u{fe0f}": self = .emphasize
        /* ❓ */ case "\u{2753}", "\u{2753}\u{fe0f}": self = .question
        default: return nil
        }
    }

    /// Creates a reaction from an arbitrary emoji character.
    ///
    /// Support for arbitrary emojis was added in macOS Sequoia.
    init?(emoji: Character) {
        self.init(emoji: emoji, supportsCustomEmojiReactions: isSequoiaOrUp)
    }

    func matches(tapbackIdentifier identifier: String, allowBaseFallback: Bool = false) -> Bool {
        switch self {
        case let .custom(emoji):
            CharacterPickerSearch.matchesExact(emoji, identifier)
                || (allowBaseFallback && CharacterPickerSearch.matchesBase(emoji, identifier))
        default:
            identifier == id
        }
    }

    init?(emoji: Character, supportsCustomEmojiReactions: Bool) {
        if supportsCustomEmojiReactions {
            self = .custom(emoji: emoji)
            return
        }

        // Fall back to traditional Tapbacks on macOS versions that cannot
        // send custom emoji reactions.
        let base = String(emoji).withoutSkinToneModifiers.first ?? emoji
        switch base {
        /* ❤️ */ case "\u{2764}", "\u{2764}\u{fe0f}": self = .heart
        /* 👍 */ case "\u{1f44d}": self = .like
        /* 👎 */ case "\u{1f44e}": self = .dislike
        /* 😂 */ case "\u{1f602}": self = .laugh
        /* ‼️ */ case "\u{203c}", "\u{203c}\u{fe0f}": self = .emphasize
        /* ❓ */ case "\u{2753}": self = .question
        default: return nil
        }
    }
}

/// What to do in Messages for a reaction key passed by a client.
struct ReactionRequest {
    let reaction: Reaction
    /// Whether to remove through the tapback picker's selected button only. Everything else that
    /// can remove a reaction toggles it, so would add one that isn't on the message.
    let removesSelectedOnly: Bool
    /// Whether `reaction` was requested by its emoji, which removes the custom emoji reaction too.
    private let isClassicEmoji: Bool

    init?(
        reactionKey: String,
        on: Bool,
        preferClassicTapbacks: Bool,
        supportsCustomEmojiReactions: Bool = isSequoiaOrUp
    ) {
        let preferClassicTapbacks = preferClassicTapbacks && supportsCustomEmojiReactions
        removesSelectedOnly = !on && preferClassicTapbacks

        if let reaction = Reaction(platformSDKReactionKey: reactionKey) {
            // try the "legacy" reactions first (keyed by `supported` in platform info)
            self.reaction = reaction
            isClassicEmoji = false
        } else if preferClassicTapbacks, let tapback = Reaction(classicTapbackEmoji: reactionKey) {
            reaction = tapback
            isClassicEmoji = true
        } else if let emoji = reactionKey.first,
                  let reaction = Reaction(emoji: emoji, supportsCustomEmojiReactions: supportsCustomEmojiReactions) {
            // assume an emoji itself was passed (beeper desktop)
            self.reaction = reaction
            isClassicEmoji = false
        } else {
            return nil
        }
    }

    /// Whether removing this reaction should remove the selected picker button with this identifier.
    func removes(tapbackIdentifier identifier: String) -> Bool {
        reaction.matches(tapbackIdentifier: identifier, allowBaseFallback: true)
            || (isClassicEmoji && Reaction(classicTapbackEmoji: identifier)?.id == reaction.id)
    }

    /// Removes the reaction by pressing its selected picker button at most once.
    ///
    /// ChatKit's `collectionView:didSelectItemAt:` deselects a selected button before sending the
    /// removal, and may dismiss the picker. Pressing it again would add the reaction back, so only
    /// observation is retried. `willPress` runs right before the press, after which callers must not retry.
    func removeSelected<Button>(
        from buttons: () async throws -> [Button],
        identifier: (Button) throws -> String,
        isSelected: (Button) throws -> Bool,
        press: (Button) throws -> Void,
        isPickerOpen: () async -> Bool,
        willPress: () -> Void,
        lookupTimeout: TimeInterval = 0.5,
        observationTimeout: TimeInterval = 1.2
    ) async throws {
        let button = try await retry(withTimeout: lookupTimeout, interval: 0.1) { () async throws in
            try await buttons().first {
                guard let identifier = try? identifier($0) else { return false }
                return try removes(tapbackIdentifier: identifier) && isSelected($0)
            }.orThrow(ReactionNotActiveError(reactionKey: reaction.idOrEmoji))
        }
        willPress()
        try press(button)
        try await retry(withTimeout: observationTimeout, interval: 0.1) { () async throws in
            // The button is unreadable once the picker is gone.
            guard (try? isSelected(button)) == true, await isPickerOpen() else { return }
            throw ErrorMessage("Could not unreact")
        }
    }
}

/// Whether a failed reaction may be attempted again. Once a removal was pressed it may have gone
/// through, so replaying it could add the reaction back.
func shouldRetryReaction(after error: Error, removalPressed: Bool) -> Bool {
    !removalPressed && !(error is ReactionSearchError || error is ReactionNotActiveError)
}

extension String {
    var withoutSkinToneModifiers: String {
        CharacterPickerSearch.strippingSkinToneModifiers(self)
    }
}
