import AppKit
import ApplicationServices
import Contacts
import Darwin
import Foundation
import IMDatabase
import IMessageCore
import Logging
import WindowControl

private let log = Logger(imessageLabel: "mac-permissions")
private let accessibilityPromptBundleID = "com.apple.accessibility.universalAccessAuthWarn"

public enum MacPermissionAuthStatus: String, Sendable {
    case authorized
    case denied
    case restricted
    case notDetermined = "not determined"
}

struct MessagesControlPermissionError: Error, CustomStringConvertible {
    let description = AXIsProcessTrusted()
        ? "Beeper isn't allowed to control \(LocalizedStrings.messagesAppName)"
        : "Beeper does not have \(LocalizedStrings.accessibilityPermissionLabel) permission"
}

public enum MacPermissions {
    private static let accessManager = MessagesAccessManager()
    private static let lastFullDiskAccessFailure = Protected<String?>()
    private static let promptedForMissingAccessibility = Protected(false)
    private static let promptedForMessagesControl = Protected(false)
    private static let targetBundleIdentifierOption = dlsym(dlopen(nil, RTLD_NOW), "kAXTrustedCheckOptionTargetBundleIdentifier")
        .map { $0.assumingMemoryBound(to: CFString.self).pointee as String }

    static var supportsPerAppControl: Bool { targetBundleIdentifierOption != nil }

    public static var requiresFullDiskAccess: Bool {
        if #available(macOS 27, *) { return true }
        return false
    }

    public enum AuthType: String {
        case accessibility
        case contacts
        case fullDiskAccess = "full-disk-access"
        case automation

        /// The service's title in System Settings > Privacy & Security, in System Settings' language.
        public var label: String {
            switch self {
            case .accessibility: LocalizedStrings.accessibilityPermissionLabel
            case .contacts: LocalizedStrings.contactsPermissionLabel
            case .fullDiskAccess: LocalizedStrings.fullDiskAccessPermissionLabel
            case .automation: LocalizedStrings.automationPermissionLabel
            }
        }
    }

    /// Names the setup steps mention, as macOS shows them.
    public enum SetupLabel: String {
        case messagesApp = "messages-app"
        case alwaysAllow = "always-allow"
        case bypassSystemProtections = "bypass-system-protections"
        case chooseApps = "choose-apps"
        case systemSettingsApp = "system-settings-app"
        case beeperApp = "beeper-app"

        public var label: String {
            switch self {
            case .messagesApp: LocalizedStrings.messagesAppName
            case .alwaysAllow: LocalizedStrings.alwaysAllowOption
            case .bypassSystemProtections: LocalizedStrings.bypassSystemProtectionsButton
            case .chooseApps: LocalizedStrings.chooseAppsButton
            case .systemSettingsApp: LocalizedStrings.systemSettingsAppName
            case .beeperApp: PermissionsAppName.current
            }
        }
    }

    public static func getAuthStatus(_ type: AuthType) -> MacPermissionAuthStatus {
        switch type {
        case .accessibility:
            return canControl(messagesBundleID) ? .authorized : .denied
        case .contacts:
            return contactsAuthStatus()
        case .fullDiskAccess:
            return fullDiskAccessAuthStatus()
        case .automation:
            return automationAuthStatus()
        }
    }

    static func canControl(_ bundleID: String, prompting: Bool = false) -> Bool {
        var options: [String: Any] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompting]
        if let targetBundleIdentifierOption { options[targetBundleIdentifierOption] = bundleID }
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    static func isAccessibilityTrustedPromptingOncePerLoss() async -> Bool {
        guard AXIsProcessTrusted() else {
            let shouldPrompt = promptedForMissingAccessibility.withLock { prompted in
                let shouldPrompt = !prompted
                prompted = true
                return shouldPrompt
            }
            if shouldPrompt {
                log.warning("\(LocalizedStrings.accessibilityPermissionLabel) permission is missing, asking macOS to prompt")
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
            return false
        }
        promptedForMissingAccessibility.withLock { $0 = false }
        guard !canControl(messagesBundleID) else {
            promptedForMessagesControl.withLock { $0 = false }
            return true
        }
        let shouldPrompt = promptedForMessagesControl.withLock { prompted in
            let shouldPrompt = !prompted
            prompted = true
            return shouldPrompt
        }
        if shouldPrompt {
            log.warning("Messages isn't set to Always, asking macOS to prompt")
            _ = canControl(messagesBundleID, prompting: true)
            await waitForAccessibilityPrompt(visible: true, timeout: 1)
        }
        await waitForAccessibilityPrompt(visible: false, timeout: 30)
        return canControl(messagesBundleID)
    }

    private static func waitForAccessibilityPrompt(visible: Bool, timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while isAccessibilityPromptVisible != visible, Date() < deadline {
            guard (try? await Task.sleep(forTimeInterval: 0.1)) != nil else { return }
        }
    }

    private static var isAccessibilityPromptVisible: Bool {
        let pids = NSRunningApplication.runningApplications(withBundleIdentifier: accessibilityPromptBundleID).map(\.processIdentifier)
        guard !pids.isEmpty, let windows = try? Window.listDescriptions(.onScreen, excludeDesktopElements: true) else { return false }
        return windows.contains { pids.contains($0.owner) }
    }

    public static func askForAccessibilityAccess(guideText: [String: String] = [:]) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if !canControl(messagesBundleID) {
            openSystemSecurityPrefs("Privacy_Accessibility")
            guideThroughSystemSettings(for: .accessibility, text: guideText)
        }
    }

    public static func askForContactsAccess() async throws -> MacPermissionAuthStatus {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        guard status == .notDetermined else {
            return contactsAuthStatus(status)
        }

        let granted = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
            CNContactStore().requestAccess(for: .contacts) { granted, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: granted)
                }
            }
        }
        return granted ? .authorized : .denied
    }

    public static func askForFullDiskAccess(guideText: [String: String] = [:]) {
        openSystemSecurityPrefs("Privacy_AllFiles")
        guideThroughSystemSettings(for: .fullDiskAccess, text: guideText)
    }

    private static func guideThroughSystemSettings(for permission: AuthType, text: [String: String]) {
        guard supportsPerAppControl else { return }
        Task { @MainActor in SystemSettingsOnboarding.start(for: permission, text: text) }
    }

    /// macOS won't prompt again once Automation is denied, so the user must re-enable it here.
    public static func openAutomationSettings() {
        openSystemSecurityPrefs("Privacy_Automation")
    }

    public static func askForMessagesDirAccess() async throws {
        try await accessManager.requestAccess()
    }

    public static func canAccessMessagesDir() async throws -> Bool {
        try await Task.detached(priority: .userInitiated) {
            _ = try IMDatabase()
            return true
        }.value
    }

    public static func validateDatabaseAccess() async throws {
        try await Task.detached(priority: .userInitiated) {
            _ = try IMDatabase(createIndexes: true)
        }.value
    }

    public static func askForAutomationAccess() async throws {
        // Automation's TCC prompt is unreliable when OSA runs off the main actor.
        try await MainActor.run {
            try OSA.promptAutomationAccess()
        }
    }

    private static func automationAuthStatus() -> MacPermissionAuthStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: messagesBundleID)
        switch AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) {
        case noErr:
            return .authorized
        case OSStatus(errAEEventNotPermitted):
            return .denied
        default:
            return .notDetermined
        }
    }

    private static func contactsAuthStatus(_ status: CNAuthorizationStatus = CNContactStore.authorizationStatus(for: .contacts)) -> MacPermissionAuthStatus {
        switch status {
        case .authorized:
            return .authorized
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .notDetermined
        }
    }

    private static func fullDiskAccessAuthStatus() -> MacPermissionAuthStatus {
        let home = NSHomeDirectory()
        let messagesDatabase = "\(home)/Library/Messages/chat.db"
        let paths = fileAccessStatus(messagesDatabase).0 == .denied ? [messagesDatabase] : [
            "\(home)/Library/Safari/Bookmarks.plist",
            "/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Preferences/com.apple.TimeMachine.plist",
        ]

        var sawDenied = false
        var failures = [String]()
        for path in paths {
            let (status, errorCode) = fileAccessStatus(path)
            switch status {
            case .authorized:
                let wasFailing = lastFullDiskAccessFailure.withLock { last in
                    let wasFailing = last != nil
                    last = nil
                    return wasFailing
                }
                if wasFailing {
                    log.info("full disk access probe is now authorized via \(loggablePath(path, home: home))")
                }
                return .authorized
            case .denied:
                sawDenied = true
            case .restricted, .notDetermined:
                break
            }
            if let errorCode {
                failures.append("\(loggablePath(path, home: home)): \(String(cString: strerror(errorCode))) (errno \(errorCode))")
            }
        }

        let result: MacPermissionAuthStatus = sawDenied ? .denied : .notDetermined
        let summary = "full disk access probe is \(result.rawValue): \(failures.joined(separator: "; "))"
        let changed = lastFullDiskAccessFailure.withLock { last in
            let changed = last != summary
            last = summary
            return changed
        }
        if changed {
            log.warning("\(summary)")
        }
        return result
    }

    private static func loggablePath(_ path: String, home: String) -> String {
        path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private static func fileAccessStatus(_ path: String) -> (MacPermissionAuthStatus, Int32?) {
        var errorCode: Int32 = 0
        let fd = path.withCString { cPath -> Int32 in
            let fd = Darwin.open(cPath, O_RDONLY)
            errorCode = errno
            return fd
        }
        if fd != -1 {
            Darwin.close(fd)
            return (.authorized, nil)
        }

        switch errorCode {
        case ENOENT:
            return (.notDetermined, errorCode)
        case EPERM, EACCES:
            return (.denied, errorCode)
        default:
            return (.notDetermined, errorCode)
        }
    }

    private static func openSystemSecurityPrefs(_ prefPath: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(prefPath)") else { return }
        NSWorkspace.shared.open(url)
    }
}
