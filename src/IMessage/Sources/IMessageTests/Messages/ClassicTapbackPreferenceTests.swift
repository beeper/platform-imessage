import Foundation
@testable import IMessage
import IMessageCore
import Testing

private let classicEmojis: [(emoji: String, id: String)] = [
    ("\u{2764}", "heart"), ("\u{2764}\u{fe0f}", "heart"),
    ("\u{1f44d}", "thumbsUp"), ("\u{1f44d}\u{fe0f}", "thumbsUp"),
    ("\u{1f44e}", "thumbsDown"), ("\u{1f44e}\u{fe0f}", "thumbsDown"),
    ("\u{1f602}", "ha"), ("\u{1f602}\u{fe0f}", "ha"),
    ("\u{203c}", "exclamation"), ("\u{203c}\u{fe0f}", "exclamation"),
    ("\u{2753}", "questionMark"), ("\u{2753}\u{fe0f}", "questionMark"),
]

private let otherEmojis = [
    "👍🏽", "👎🏻", "❤️‍🔥", "❤️‍🩹", "\u{2764}\u{fe0e}", "\u{203c}\u{fe0e}", "🤣", "🩷", "🧡", "💙", "🖤", "❣️", "❗", "❕", "❔", "⁉️", "🎉",
]

private let platformKeys = [
    ("heart", "heart"), ("like", "thumbsUp"), ("dislike", "thumbsDown"),
    ("laugh", "ha"), ("emphasize", "exclamation"), ("question", "questionMark"),
]

private func resolve(_ key: String, on: Bool, prefer: Bool, sequoia: Bool = true) -> ReactionRequest? {
    ReactionRequest(reactionKey: key, on: on, preferClassicTapbacks: prefer, supportsCustomEmojiReactions: sequoia)
}

// MARK: preference

/// Never reads or writes a real defaults domain.
private final class InMemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    private var registered: [String: Any] = [:]

    override func object(forKey key: String) -> Any? { values[key] ?? registered[key] }
    override func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func register(defaults: [String: Any]) { registered.merge(defaults) { $1 } }
}

@Test func classicTapbackPreferenceIsRegisteredOffAndReadLive() {
    let defaults = InMemoryDefaults()
    Defaults.registerDefaults(in: defaults)
    #expect(defaults.object(forKey: "BEEPPreferClassicTapbacks") as? Bool == false)
    #expect(!Defaults.prefersClassicTapbacks(in: defaults))
    defaults.set(true, forKey: "BEEPPreferClassicTapbacks")
    #expect(Defaults.prefersClassicTapbacks(in: defaults))
    defaults.set(false, forKey: "BEEPPreferClassicTapbacks")
    #expect(!Defaults.prefersClassicTapbacks(in: defaults))
}

// MARK: adding

@Test func addingClassicEmojiSendsTapbackOnlyWhenPreferred() {
    for (emoji, id) in classicEmojis {
        #expect(resolve(emoji, on: true, prefer: true)?.reaction.idOrEmoji == id)
        #expect(resolve(emoji, on: true, prefer: false)?.reaction.idOrEmoji == emoji)
    }
}

@Test(arguments: otherEmojis) func addingOtherEmojiStaysCustom(emoji: String) throws {
    for prefer in [true, false] {
        let reaction = try #require(resolve(emoji, on: true, prefer: prefer)).reaction
        #expect(reaction.id == nil)
        #expect(reaction.idOrEmoji == emoji)
    }
}

// MARK: unchanged behavior

@Test func platformKeysKeepTheirTapback() {
    for (key, id) in platformKeys {
        for on in [true, false] {
            for prefer in [true, false] {
                #expect(resolve(key, on: on, prefer: prefer)?.reaction.idOrEmoji == id)
            }
        }
    }
}

@Test func preferenceIsIgnoredWithoutCustomEmojiReactions() {
    for on in [true, false] {
        #expect(resolve("👍🏽", on: on, prefer: true, sequoia: false)?.reaction.id == "thumbsUp")
        #expect(resolve("❤️", on: on, prefer: true, sequoia: false)?.reaction.id == "heart")
        #expect(resolve("❤️", on: on, prefer: true, sequoia: false)?.removesSelectedOnly == false)
        #expect(resolve("heart", on: on, prefer: true, sequoia: false)?.removesSelectedOnly == false)
        #expect(resolve("🎉", on: on, prefer: true, sequoia: false) == nil)
    }
}

@Test func removingIsUnchangedWhenNotPreferred() throws {
    for emoji in classicEmojis.map(\.emoji) + otherEmojis {
        let request = try #require(resolve(emoji, on: false, prefer: false))
        #expect(request.reaction.id == nil)
        #expect(request.reaction.idOrEmoji == emoji)
        #expect(!request.removesSelectedOnly)
    }
    for (key, _) in platformKeys {
        #expect(resolve(key, on: false, prefer: false)?.removesSelectedOnly == false)
    }
}

// MARK: matching removals

@Test func onlyRemovalsArePickerOnlyWhenPreferred() {
    for key in platformKeys.map(\.0) + classicEmojis.map(\.emoji) + otherEmojis {
        #expect(resolve(key, on: false, prefer: true)?.removesSelectedOnly == true)
        #expect(resolve(key, on: true, prefer: true)?.removesSelectedOnly == false)
    }
}

@Test func removingClassicEmojiMatchesEitherKindOfThatReactionOnly() throws {
    for (emoji, id) in classicEmojis {
        let request = try #require(resolve(emoji, on: false, prefer: true))
        for (_, otherID) in platformKeys {
            #expect(request.removes(tapbackIdentifier: otherID) == (otherID == id))
        }
        for (other, otherID) in classicEmojis {
            #expect(request.removes(tapbackIdentifier: other) == (otherID == id))
        }
        // Includes skin tones, ZWJ sequences and U+FE0E text presentation.
        for other in otherEmojis {
            #expect(!request.removes(tapbackIdentifier: other), "\(emoji) must not remove \(other)")
        }
    }
}

@Test func removingPlatformKeyMatchesOnlyThatTapback() throws {
    for (key, id) in platformKeys {
        let request = try #require(resolve(key, on: false, prefer: true))
        for (_, otherID) in platformKeys {
            #expect(request.removes(tapbackIdentifier: otherID) == (otherID == id))
        }
        for emoji in classicEmojis.map(\.emoji) + otherEmojis {
            #expect(!request.removes(tapbackIdentifier: emoji))
        }
    }
}

@Test func removingOtherEmojiKeepsExistingMatching() {
    #expect(resolve("🎉", on: false, prefer: true)?.removes(tapbackIdentifier: "🎉") == true)
    #expect(resolve("🎉", on: false, prefer: true)?.removes(tapbackIdentifier: "🧡") == false)
    // Messages may have saved another skin tone than the one requested.
    #expect(resolve("👍🏽", on: false, prefer: true)?.removes(tapbackIdentifier: "👍🏿") == true)
    #expect(resolve("👍🏽", on: false, prefer: true)?.removes(tapbackIdentifier: "thumbsUp") == false)
}

// MARK: pressing

/// A picker whose buttons toggle like ChatKit's: pressing an unselected one adds a reaction.
private final class FakePicker {
    var selected: String?
    var isOpen = true
    var presses: [String] = []
    /// How often a pressed button still reads as selected.
    var staleReads = 0
    var pressError: Error?
    var onPress: (FakePicker) -> Void = { _ in }
    let identifiers = ["heart", "thumbsUp", "thumbsDown", "ha", "exclamation", "questionMark", "❤️", "👍🏽", "🎉"]

    init(selected: String?) { self.selected = selected }

    func isSelected(_ identifier: String) throws -> Bool {
        guard isOpen else { throw ErrorMessage("Invalid element") }
        if !presses.isEmpty, staleReads > 0 {
            staleReads -= 1
            return true
        }
        return selected == identifier
    }

    func press(_ identifier: String) throws {
        presses.append(identifier)
        if let pressError { throw pressError }
        selected = selected == identifier ? nil : identifier
        onPress(self)
    }

    func remove(_ key: String, willPress: () -> Void = {}) async throws {
        try await #require(resolve(key, on: false, prefer: true)).removeSelected(
            from: {
                guard self.isOpen else { throw ErrorMessage("Picker not found") }
                return self.identifiers
            },
            identifier: { $0 },
            isSelected: isSelected,
            press: press,
            isPickerOpen: { self.isOpen },
            willPress: willPress,
            lookupTimeout: 0,
            observationTimeout: 0.35
        )
    }
}

@Test(arguments: [("❤️", "heart"), ("\u{2764}", "❤️"), ("heart", "heart"), ("🎉", "🎉"), ("👍🏽", "👍🏽")])
func removalPressesTheSelectedButtonOnce(key: String, selected: String) async throws {
    let picker = FakePicker(selected: selected)
    try await picker.remove(key)
    #expect(picker.presses == [selected])
    #expect(picker.selected == nil)
}

@Test(arguments: [("❤️", nil), ("heart", nil), ("🎉", nil), ("heart", "❤️"), ("👍", "👍🏽"), ("👍", "heart")] as [(String, String?)])
func removingInactiveReactionNeverPresses(key: String, selected: String?) async {
    let picker = FakePicker(selected: selected)
    var willPress = false
    await #expect(throws: ReactionNotActiveError.self) { try await picker.remove(key) { willPress = true } }
    #expect(picker.presses.isEmpty)
    #expect(picker.selected == selected)
    #expect(!willPress)
}

@Test func delayedDeselectionIsObservedWithoutPressingAgain() async throws {
    let picker = FakePicker(selected: "heart")
    picker.staleReads = 2
    try await picker.remove("❤️")
    #expect(picker.presses == ["heart"])
    #expect(picker.staleReads == 0)
    #expect(picker.selected == nil)
}

@Test func pickerDismissalOnPressCountsAsRemoved() async throws {
    let picker = FakePicker(selected: "heart")
    picker.onPress = { $0.isOpen = false }
    try await picker.remove("❤️")
    #expect(picker.presses == ["heart"])
}

// MARK: retrying

/// Attempts a removal the way `PlatformAPI` does.
private func removeWithRetries(
    _ key: String,
    from picker: FakePicker,
    beforeAttempt: (Int) throws -> Void = { _ in },
    afterAttempt: () throws -> Void = {}
) async throws -> Int {
    var removalPressed = false
    var attempts = 0
    do {
        try await retry(retries: 2) { attempt in
            attempts += 1
            try beforeAttempt(attempt)
            try await picker.remove(key) { removalPressed = true }
            try afterAttempt()
        } shouldRetry: { shouldRetryReaction(after: $0, removalPressed: removalPressed) }
    } catch {
        guard removalPressed || error is ReactionNotActiveError else { throw error }
    }
    return attempts
}

@Test func uncertainRemovalIsNeverReplayed() async throws {
    let unobserved = FakePicker(selected: "heart")
    unobserved.staleReads = .max
    #expect(try await removeWithRetries("❤️", from: unobserved) == 1)
    #expect(unobserved.presses == ["heart"])

    let failedPress = FakePicker(selected: "heart")
    failedPress.pressError = ErrorMessage("Cannot complete")
    #expect(try await removeWithRetries("❤️", from: failedPress) == 1)
    #expect(failedPress.presses == ["heart"])

    let unconfirmed = FakePicker(selected: "heart")
    #expect(try await removeWithRetries("❤️", from: unconfirmed, afterAttempt: { throw ErrorMessage("Timed out") }) == 1)
    #expect(unconfirmed.presses == ["heart"])
    #expect(unconfirmed.selected == nil)
}

@Test func inactiveRemovalIsNotRetried() async throws {
    #expect(try await removeWithRetries("heart", from: FakePicker(selected: nil)) == 1)
}

@Test func failureBeforePressingStillRetries() async throws {
    let picker = FakePicker(selected: "heart")
    let attempts = try await removeWithRetries("❤️", from: picker, beforeAttempt: { picker.isOpen = $0 > 0 })
    #expect(attempts == 2)
    #expect(picker.presses == ["heart"])
    #expect(picker.selected == nil)
}

@Test func reactionRetryPredicate() {
    let transient = ErrorMessage("Transient accessibility failure")
    #expect(shouldRetryReaction(after: transient, removalPressed: false))
    #expect(!shouldRetryReaction(after: transient, removalPressed: true))
    #expect(!shouldRetryReaction(after: ReactionNotActiveError(reactionKey: "heart"), removalPressed: false))
    #expect(!shouldRetryReaction(after: ReactionSearchError(emoji: "🎉", underlying: transient), removalPressed: false))
}
