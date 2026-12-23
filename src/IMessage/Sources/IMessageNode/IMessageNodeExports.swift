import Foundation
import NodeAPI
import IMessage
import IMessageCore

enum IMessageNodeExports {
    @NodeActor
    static let reportErrorMessage: @Sendable (String) -> Void = {
        let sentryQueue = try? NodeAsyncQueue(label: "imessage-node-sentry")
        return { message in
            try? sentryQueue?.run {
                try Node.texts.Sentry.captureMessage(message)
            }
        }
    }()

    static func guideText(_ json: String?) -> [String: String] {
        json.flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
    }
}

#NodeModule {
    IMessageHost.bootstrap()

    var dict: [String: NodePropertyConvertible] = try [
        "isNotificationsEnabledForMessages": NodeProperty { _ in
            IMessageHost.isNotificationsEnabledForMessages
        },

        "enabledExperiments": NodeProperty { _ in
            IMessageHost.enabledExperiments
        } set: { args in
            IMessageHost.enabledExperiments = try args.first?.as(String.self) ?? ""
        },

        "useSecondaryMessagesInstance": NodeProperty { _ in
            IMessageHost.useSecondaryMessagesInstance
        } set: { args in
            IMessageHost.useSecondaryMessagesInstance = try args.first?.as(Bool.self) ?? false
        },

        "isLoggingEnabled": NodeProperty { _ in
            IMessageHost.isLoggingEnabled
        } set: { args in
            IMessageHost.isLoggingEnabled = try args.first?.as(Bool.self) ?? false
        },

        "confirmUNCPrompt": NodeFunction {
            try await IMessageHost.confirmUNCPrompt()
        },

        "disableMessagesNotifications": NodeFunction {
            try await IMessageHost.disableMessagesNotifications()
        },

        "revealSettings": NodeFunction {
            IMessageHost.revealSettings()
            return undefined
        }
    ]

    dict["SystemSettingsOnboarding"] = try [
        "start": NodeFunction { (guideText: String?) async in
            await SystemSettingsOnboarding.start(text: IMessageNodeExports.guideText(guideText))
        },
        "stop": NodeFunction { () async in
            await SystemSettingsOnboarding.stop()
        },
    ]
    dict["MacPermissions"] = try [
        // The first read loads the Privacy & Security loctable; do it off the Node actor (JS thread).
        "getPermissionLabel": NodeFunction { (type: String) async throws -> String in
            guard let authType = MacPermissions.AuthType(rawValue: type) else {
                throw ErrorMessage("unknown macOS permission type: \(type)")
            }
            return await Task.detached { authType.label }.value
        },
        "getSetupLabel": NodeFunction { (name: String) async throws -> String in
            guard let setupLabel = MacPermissions.SetupLabel(rawValue: name) else {
                throw ErrorMessage("unknown setup label: \(name)")
            }
            return await Task.detached { setupLabel.label }.value
        },
        "getAuthStatus": NodeFunction { (type: String) in
            guard let authType = MacPermissions.AuthType(rawValue: type) else {
                throw ErrorMessage("unknown macOS permission type: \(type)")
            }
            return MacPermissions.getAuthStatus(authType).rawValue
        },
        "askForAccessibilityAccess": NodeFunction { (guideText: String?) in
            MacPermissions.askForAccessibilityAccess(guideText: IMessageNodeExports.guideText(guideText))
            return undefined
        },
        "askForContactsAccess": NodeFunction { () async throws in
            try await MacPermissions.askForContactsAccess().rawValue
        },
        "askForFullDiskAccess": NodeFunction { (guideText: String?) in
            MacPermissions.askForFullDiskAccess(guideText: IMessageNodeExports.guideText(guideText))
            return undefined
        },
        "askForMessagesDirAccess": NodeFunction {
            try await MacPermissions.askForMessagesDirAccess()
        },
        "canAccessMessagesDir": NodeFunction {
            try await MacPermissions.canAccessMessagesDir()
        },
        "validateDatabaseAccess": NodeFunction {
            try await MacPermissions.validateDatabaseAccess()
        },
        "askForAutomationAccess": NodeFunction {
            try await MacPermissions.askForAutomationAccess()
        },
    ]
    dict["PlatformAPI"] = try PlatformAPINodeWrapper.constructor()

    return dict
}
