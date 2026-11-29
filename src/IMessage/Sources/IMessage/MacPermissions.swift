import AppKit
import ApplicationServices
import Contacts
import Darwin
import Foundation
import IMDatabase
import IMessageCore

public enum MacPermissionAuthStatus: String, Sendable {
    case authorized
    case denied
    case restricted
    case notDetermined = "not determined"
}

public enum MacPermissions {
    private static let accessManager = MessagesAccessManager()

    public static var requiresFullDiskAccess: Bool {
        if #available(macOS 27, *) { return true }
        return false
    }

    public enum AuthType: String {
        case accessibility
        case contacts
        case fullDiskAccess = "full-disk-access"
        case automation
    }

    public static func getAuthStatus(_ type: AuthType) -> MacPermissionAuthStatus {
        switch type {
        case .accessibility:
            return AXIsProcessTrusted() ? .authorized : .denied
        case .contacts:
            return contactsAuthStatus()
        case .fullDiskAccess:
            return fullDiskAccessAuthStatus()
        case .automation:
            return automationAuthStatus()
        }
    }

    public static func askForAccessibilityAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            openSystemSecurityPrefs("Privacy_Accessibility")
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

    public static func askForFullDiskAccess() {
        openSystemSecurityPrefs("Privacy_AllFiles")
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
        var paths = [
            "\(home)/Library/Safari/Bookmarks.plist",
            "/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Preferences/com.apple.TimeMachine.plist",
        ]

        var sawDenied = false
        for path in paths {
            switch fileAccessStatus(path) {
            case .authorized:
                return .authorized
            case .denied:
                sawDenied = true
            case .restricted, .notDetermined:
                continue
            }
        }
        return sawDenied ? .denied : .notDetermined
    }

    private static func fileAccessStatus(_ path: String) -> MacPermissionAuthStatus {
        let fd = path.withCString { Darwin.open($0, O_RDONLY) }
        if fd != -1 {
            Darwin.close(fd)
            return .authorized
        }

        switch errno {
        case ENOENT:
            return .notDetermined
        case EPERM, EACCES:
            return .denied
        default:
            return .notDetermined
        }
    }

    private static func openSystemSecurityPrefs(_ prefPath: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(prefPath)") else { return }
        NSWorkspace.shared.open(url)
    }
}
