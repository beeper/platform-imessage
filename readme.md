# platform-imessage

A standalone Swift library and CLI that lets you and your agents send/receive messages and fully automate iMessage locally on your Mac.

Reads `chat.db` and works with automation and accessibility APIs – similar to [Codex Computer Use](https://learn.chatgpt.com/docs/computer-use) but surgical and faster. Designed to run with the normal macOS security model ([System Integrity Protection (SIP)](https://en.wikipedia.org/wiki/System_Integrity_Protection) enabled) since it does not hook into low-level private APIs or make any network calls. Uses your Apple ID logged in to Messages.app. ~95% feature parity on macOS Tahoe.

This library powers the iMessage integration on [Beeper](https://www.beeper.com/download) for macOS. N-API bindings for Node/Electron are powered by [node-swift](https://github.com/kabiroberai/node-swift).

**What it won't do**: expose more features if you disable SIP, allow automating multiple iMessage accounts, work on Windows/Linux. Also see [TODOs](./todos.md).

## Features

| Feature | platform-imessage | BlueBubbles (SIP enabled) |
| --- | --- | --- |
| Read chats and messages from `chat.db` | ✅ | ✅ |
| Realtime message updates | ✅ | ✅ |
| Receive tapbacks, stickers, mentions, replies | ✅ | ✅ |
| Send text messages | ✅ | ✅ |
| Send attachments | ✅ | ✅ |
| Create 1:1 chats | ✅ | ✅ |
| Create group chats | ✅ | ❌<sup>*</sup> |
| Send replies / quoted messages | ✅ | ❌<sup>*</sup> |
| Send / remove tapbacks/reactions | ✅ | ❌<sup>*</sup> |
| Edit sent messages | ✅ | ❌<sup>*</sup> |
| Undo send | ✅ | ❌<sup>*</sup> |
| Mark chats read / unread in Messages.app | ✅ | ❌<sup>*</sup> |
| Send typing indicators | ✅ | ❌<sup>*</sup> |
| Notify anyway / Focus bypass | ✅ | ❌<sup>*</sup> |
| Search messages | ✅ | Partial<sup>*</sup> |
| Group management: rename, add/remove members, leave, update photo | [Experimental on Tahoe](#group-management) | ❌<sup>*</sup> |
| Rich sends: effects, subjects, attachment captions | Planned | ❌<sup>*</sup> |
| Self-hosted relay, REST API, push notifications | No | ✅ |

<sup>*</sup> BlueBubbles supports this through its Private API helper, which requires disabling SIP.

## Usage

1. Install:
```sh
brew install beeper/tap/imessage-cli
```

2. Or build from source:
```sh
git clone https://github.com/beeper/platform-imessage
cd platform-imessage
swift run imessage-cli # builds the Swift CLI if needed, launches authorization flow (Accessibility, Contacts, Messages data access, Automation), then opens the REPL
```

Messages data access requires Full Disk Access on macOS 27 and later. On macOS 26 and earlier, setup requests access to the Messages folder, with Full Disk Access available as a fallback.

3. Run one-off commands:
```sh
swift run imessage-cli current-user                                                                   # fetch logged-in user
swift run imessage-cli chats                                                                          # fetch chats as YAML by default
swift run imessage-cli --json chats                                                                   # fetch chats as JSON (also: --yaml, --format json/yaml/yml)
swift run imessage-cli messages sjobs@apple.com                                                       # fetch messages for an existing chat

swift run imessage-cli send 'any;-;sjobs@apple.com' "hello from shell"                                # text an email
swift run imessage-cli send sjobs@apple.com "hello from shell"                                        # text an existing email chat by address
swift run imessage-cli send +14155551234 "hello from shell"                                           # text an existing phone chat by number

swift run imessage-cli send-file +14155551234 ./image.png                                             # send a file

swift run imessage-cli create-chat +14155551234 --message "hey this is steve"                         # start a new chat with a number or email
swift run imessage-cli create-chat +15551234567 +15557654321 --message "new group"                    # create a group chat
swift run imessage-cli reply C0FFEE12-CAFE-4BAD-8ACE-1234FACE5678 "sounds good"                       # reply to an existing message
swift run imessage-cli reply latest "sounds good"                                                     # reply to the latest message (also: latest-1, last-message, lastMessage, latestMessage)
swift run imessage-cli reply latest-1 "sounds good"                                                   # reply to the message before the latest message
swift run imessage-cli reply +14155551234 latest "sounds good"                                        # reply to the latest message in a chat
swift run imessage-cli reply +14155551234 latest-1 "sounds good"                                      # reply to the message before the latest message in a chat
swift run imessage-cli reply-file C0FFEE12-CAFE-4BAD-8ACE-1234FACE5678 ./doc.pdf                       # send a file as a reply
swift run imessage-cli react C0FFEE12-CAFE-4BAD-8ACE-1234FACE5678 laugh                               # haha react to a message
swift run imessage-cli react C0FFEE12-CAFE-4BAD-8ACE-1234FACE5678 heart                               # heart a message
swift run imessage-cli react +14155551234 latest heart                                                # heart the latest message in a chat
swift run imessage-cli react +14155551234 latest-1 heart                                              # heart the message before the latest message in a chat
swift run imessage-cli unreact C0FFEE12-CAFE-4BAD-8ACE-1234FACE5678 laugh                             # remove laugh from message

swift run imessage-cli edit C0FFEE12-CAFE-4BAD-8ACE-1234FACE5678 "updated text"                       # edit a message

swift run imessage-cli search "project status"                                                        # search messages

swift run imessage-cli select-chat sjobs@apple.com                                                    # select chat in messages.app
swift run imessage-cli activity-status sjobs@apple.com                                                # print typing and DND/notify-anyway status
swift run imessage-cli typing sjobs@apple.com on                                                      # send typing indicator

swift run imessage-cli mark-read sjobs@apple.com
swift run imessage-cli mark-unread sjobs@apple.com
swift run imessage-cli mute sjobs@apple.com
swift run imessage-cli unmute sjobs@apple.com
swift run imessage-cli notify-anyway sjobs@apple.com                                                  # if the recipient is on DND, hit the "notify anyway" button if present
swift run imessage-cli delete-chat sjobs@apple.com                                                    # delete the entire chat
```

Or continue in the `swift run imessage-cli` shell:

```sh
imessage> messages sjobs@apple.com
imessage> send sjobs@apple.com "hello from shell"
imessage> help
imessage> help create-chat
imessage> quit
```

The shell will automatically subscribe to real-time events (incoming messages, etc.) unless you pass `--no-events`.

> [!NOTE]
> For arrow-up recall, in development, commands you run are recorded in plain text to `.cli.history.json` at the repo root. This includes the plaintext of any messages sent via `send`/`reply`/`edit`. Released builds do not persist shell history unless `IMESSAGE_CLI_HISTORY_FILE` is set.

## Group management

On macOS 26, `PlatformAPI.changeGroup(threadID:change:)` uses a temporary Messages instance and Accessibility. Use the exact group ID from `chats`. The examples below use a placeholder ID. Group edits are visible to the participants. Test in a disposable group.

```sh
swift run imessage-cli group 'any;+;chat123' rename "Weekend Plans"
swift run imessage-cli group 'any;+;chat123' add +12025550123
swift run imessage-cli group 'any;+;chat123' remove +12025550123
swift run imessage-cli group 'any;+;chat123' photo 🧪 "test tube" green
swift run imessage-cli group 'any;+;chat123' preview-leave
```

The photo command uses the native emoji picker and a background color. Supply one emoji, its lowercase English search phrase, and one of `green`, `pink`, `purple`, `red`, `orange` or `cyan`. The picker must expose the exact emoji and confirm the selected swatch. No Photos library access is required.

This experimental implementation targets English Messages and a US keyboard layout. Member changes currently support +1 phone numbers. Removal and leaving require at least four people including you. The preview cancels at the leave prompt. An actual departure requires `group CHAT_ID leave --confirm-leave` or Swift's `.leave`. Someone else must invite you back.

Leave the Mac unlocked and avoid interacting with the temporary window. The editor checks the selected group and reads back local changes from the Messages database. Unexpected UI, unavailable controls or a delayed sync can leave an operation unconfirmed. Inspect the group before retrying. The library never resubmits a group change automatically.

## Swift Package Manager

Requirements: macOS 11 or later, Swift 6.1 (Xcode 16.3, macOS 15.4 SDK) or later

```swift
dependencies: [
    .package(url: "https://github.com/beeper/platform-imessage.git", from: "0.1.0"),
]
```

```swift
targets: [
    .target(
        name: "YourTarget",
        dependencies: [
            .product(name: "IMessage", package: "platform-imessage"),
        ]
    ),
]
```

## JavaScript/TypeScript Usage

1. Set up with:
```
yarn
yarn build:swift --debug --standalone
yarn build:cli:js
```

2. Run with `yarn cli:js`. Also see [`src/cli/main.ts`](./src/cli/main.ts)

## License

[MIT](./license.txt)

## Related

- [beeper/imessage](https://github.com/beeper/imessage) – Matrix bridge that connects to Apple servers directly by identifying as an iMessage-capable Apple device
- [mautrix/imessage](https://github.com/mautrix/imessage) – Matrix bridge that has a few different backends (SIP-disabled private APIs, BlueBubbles server, etc.)
- [pypush](https://github.com/JJTech0130/pypush) – Original tech behind beeper/imessage
- [rustpush](https://github.com/OpenBubbles/rustpush) – Rust port of pypush
