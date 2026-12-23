@MainActor
public enum SystemSettingsOnboarding {
    static var onboardingManager: OnboardingManager?

    public static func start(for permission: MacPermissions.AuthType = .accessibility) {
        guard onboardingManager?.permission != permission else { return }
        stop()
        let onboardingManager = OnboardingManager(permission: permission)
        self.onboardingManager = onboardingManager
        onboardingManager.createWindow()
    }

    public static func stop() {
        onboardingManager?.closeWindow()
        onboardingManager = nil
    }
}
