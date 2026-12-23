@MainActor
public enum SystemSettingsOnboarding {
    static var onboardingManager: OnboardingManager?

    public static func start(for permission: MacPermissions.AuthType = .accessibility, text: [String: String] = [:]) {
        guard onboardingManager?.permission != permission else { return }
        stop()
        let onboardingManager = OnboardingManager(permission: permission, text: text)
        self.onboardingManager = onboardingManager
        onboardingManager.createWindow()
    }

    public static func stop() {
        onboardingManager?.closeWindow()
        onboardingManager = nil
    }
}
