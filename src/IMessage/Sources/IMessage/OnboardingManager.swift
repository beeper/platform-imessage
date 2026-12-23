import SwiftUI
import AppKit
import IMessageCore
import Logging
import WindowControl

private let log = Logger(imessageLabel: "onboarding-manager")

@MainActor
final class OnboardingManager {
    let permission: MacPermissions.AuthType
    private let text: [String: String]
    private var onboardingWindow: NSWindow?
    private var pollingTimer: Timer?
    private var initialWidth: CGFloat?
    private var step: OnboardingStep?

    init(permission: MacPermissions.AuthType, text: [String: String]) {
        self.permission = permission
        self.text = text
    }

    private static var sysPrefsApp: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: systemSettingsBundleID).first
    }

    static func isPrefsFocused() -> Bool {
        sysPrefsApp?.isActive == true
    }

    private static func getPrefsWindows() -> [WindowControl.Window.Description] {
        guard let pid = sysPrefsApp?.processIdentifier,
              let windowDescriptions = try? Window.listDescriptions(.onScreen, excludeDesktopElements: true)
        else {
            return []
        }

        return windowDescriptions.filter { $0.owner == pid }
    }

    static func getPrefsWindowBounds() -> CGRect? {
        getPrefsWindows().first?.bounds
    }

    private func updateGuidedWindow() {
        guard onboardingWindow == nil || Self.sysPrefsApp != nil else {
            SystemSettingsOnboarding.stop()
            return
        }
        let windows = Self.getPrefsWindows().filter { $0.layer == 0 }
        guard let main = windows.last else {
            onboardingWindow?.setIsVisible(false)
            return
        }
        let sheets = windows.dropLast()
        createOrUpdateWindow(main.bounds)

        let step = OnboardingStep.current(for: permission, sheetShown: !sheets.isEmpty)
        if self.step != step {
            self.step = step
            onboardingWindow?.contentView = NSHostingView(rootView: OnboardingStepView(text: step.text(from: text)))
        }
        let authPromptShown = sheets.count > 1
        if authPromptShown || sheets.contains(where: { $0.bounds.maxY > main.bounds.maxY }) {
            onboardingWindow?.setIsVisible(false)
        }
    }

    func createOrUpdateWindow(_ bounds: CGRect) {
        // `bounds` is in screen/AX space (CGWindow bounds); NSWindow wants Cocoa space.
        let rect = NSRectFromCGRect(bounds).flippedBetweenCocoaAndScreenSpace()

        let authPromptShown = initialWidth ?? bounds.width > bounds.width
        if onboardingWindow == nil {
            log.info("OnboardingManager: creating window")
            onboardingWindow = NSWindow(
                contentRect: rect,
                styleMask: [.fullSizeContentView],
                backing: .buffered, defer: false
            )

            onboardingWindow?.contentView = NSHostingView(rootView: OnboardingView(text: text))
            onboardingWindow?.isOpaque = false
            onboardingWindow?.isMovableByWindowBackground = false
            onboardingWindow?.isReleasedWhenClosed = false
            onboardingWindow?.isMovable = false
            onboardingWindow?.ignoresMouseEvents = true
            onboardingWindow?.backgroundColor = NSColor(calibratedHue: 0, saturation: 1.0, brightness: 0, alpha: 0)
            onboardingWindow?.level = .floating
            onboardingWindow?.makeKeyAndOrderFront(nil)

            initialWidth = onboardingWindow?.frame.width
        } else {
            log.debug("OnboardingManager: setting window frame")
            onboardingWindow?.setFrame(rect, display: true, animate: !authPromptShown)
        }
        onboardingWindow?.setIsVisible(Self.isPrefsFocused() && !authPromptShown)
    }

    func createWindow() {
        // Timer callbacks run on the main run loop.
        pollingTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard MacPermissions.getAuthStatus(self.permission) != .authorized else {
                    SystemSettingsOnboarding.stop()
                    return
                }
                guard !MacPermissions.supportsPerAppControl else {
                    self.updateGuidedWindow()
                    return
                }
                guard let bounds = Self.getPrefsWindowBounds() else {
                    self.onboardingWindow?.setIsVisible(false)
                    return
                }
                self.createOrUpdateWindow(bounds)
            }
        }
        pollingTimer?.fire()
    }

    func closeWindow() {
        log.info("OnboardingManager: closing window")

        onboardingWindow?.close()
        onboardingWindow = nil
        initialWidth = nil
        pollingTimer?.invalidate()
        pollingTimer = nil
    }

    deinit {
        log.debug("OnboardingManager: deinit")
        let onboardingWindow = onboardingWindow
        let pollingTimer = pollingTimer
        Task { @MainActor in
            onboardingWindow?.close()
            pollingTimer?.invalidate()
        }
    }
}
