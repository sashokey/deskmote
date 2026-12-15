import Synchronization
import XCTest

@MainActor
final class PermissionOnboardingTests: XCTestCase {
    func testClassifiesStableLocations() {
        XCTAssertEqual(location("/Applications/DeskMote.app"), .applications)
        XCTAssertEqual(location("/Applications/AppTranslocation/DeskMote.app"), .applications)
        XCTAssertEqual(
            location(NSHomeDirectory() + "/Applications/DeskMote.app"),
            .applications
        )
        XCTAssertEqual(location("/Volumes/External SSD/DeskMote.app", readOnly: false), .other)
        XCTAssertEqual(location("/Users/someone/Downloads/DeskMote.app"), .other)
    }

    func testClassifiesTransientLocations() {
        XCTAssertEqual(location("/Volumes/DeskMote 0.7.0/DeskMote.app", readOnly: true), .readOnlyVolume)
        XCTAssertEqual(
            location("/private/var/folders/ab/AppTranslocation/XYZ/d/DeskMote.app", readOnly: true),
            .appTranslocation
        )
    }

    func testReadOnlyMountedVolumeInsideApplicationsRemainsTransient() {
        for path in ["/Applications/Mounted/DeskMote.app", NSHomeDirectory() + "/Applications/Mounted/DeskMote.app"] {
            XCTAssertEqual(location(path, readOnly: true), .readOnlyVolume)
        }
    }

    func testTranslocationRequiresACompatibleSystemMount() {
        XCTAssertEqual(
            location("/Volumes/Foo/AppTranslocation/XYZ/d/DeskMote.app", readOnly: false),
            .other
        )
        XCTAssertEqual(
            location("/Applications/AppTranslocation/Archive/d/DeskMote.app"),
            .applications
        )
        XCTAssertEqual(
            location("/private/var/folders/ab/AppTranslocation/XYZ/d/DeskMote.app", readOnly: nil),
            .appTranslocation
        )
    }

    func testUnknownVolumeReadabilityIsTreatedAsWritable() {
        XCTAssertEqual(location("/Volumes/Whatever/DeskMote.app", readOnly: nil), .other)
    }

    func testTransientLocationsRejectAccessibilityPrompt() {
        XCTAssertFalse(AppInstallLocation.readOnlyVolume.allowsAccessibilityPrompt)
        XCTAssertFalse(AppInstallLocation.appTranslocation.allowsAccessibilityPrompt)
        XCTAssertTrue(AppInstallLocation.applications.allowsAccessibilityPrompt)
        XCTAssertTrue(AppInstallLocation.other.allowsAccessibilityPrompt)
        XCTAssertTrue(AppInstallLocation.readOnlyVolume.isTransient)
        XCTAssertTrue(AppInstallLocation.appTranslocation.isTransient)
        XCTAssertFalse(AppInstallLocation.applications.isTransient)
    }

    func testRelocationWinsEvenWhenTransientCopyIsAlreadyTrusted() {
        var machine = PermissionRecoveryMachine()
        XCTAssertEqual(machine.handle(.launched(location: .readOnlyVolume, trusted: true)),
                       [.setActivationPolicy(.regular), .showGuide])
        XCTAssertTrue(machine.handle(.grantObserved(episode: 1)).isEmpty)
        XCTAssertEqual(machine.phase, .transientShell(.readOnlyVolume))
    }

    func testTransientCopyNeverChecksOrRequestsPermission() {
        let spy = PermissionSpy(trusted: false)
        let model = AccessibilityPermissionModel(
            permissionService: spy.service,
            installLocation: .readOnlyVolume
        )
        model.startPolling()
        model.requestSystemPromptIfNeeded()
        model.checkNow()

        XCTAssertEqual(spy.promptCount, 0)
        XCTAssertTrue(spy.settingsURLs.isEmpty)
        XCTAssertEqual(spy.checks, 0)
    }

    func testStableCopyOpensProtectionOverrideOncePerLaunch() {
        let spy = PermissionSpy(trusted: false)
        let destination = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        for launch in 1...2 {
            let model = AccessibilityPermissionModel(permissionService: spy.service, installLocation: .applications)
            model.requestSystemPromptIfNeeded()
            model.requestSystemPromptIfNeeded()
            XCTAssertEqual(spy.promptCount, launch)
            XCTAssertEqual(spy.settingsURLs.map(\.absoluteString), Array(repeating: destination, count: launch))
        }
    }

    func testGrantDuringNativeRequestSkipsSettings() {
        let service = PermissionService(
            trustCheck: { false },
            promptRequest: { true },
            openSettings: { _ in XCTFail("Already authorized") }
        )
        service.requestAccessibilityPermission()
    }

    func testActivationRechecksAndGrantCallbackIsOneShot() {
        let spy = PermissionSpy(trusted: false)
        let model = AccessibilityPermissionModel(
            permissionService: spy.service,
            installLocation: .applications
        )
        var grants = 0
        model.onGranted = { grants += 1 }
        model.startPolling()
        XCTAssertEqual(grants, 0)

        spy.trusted = true
        model.applicationDidBecomeActive()
        model.applicationDidBecomeActive()
        model.checkNow()

        XCTAssertEqual(grants, 1)
    }

    func testTransientLaunchNeverPromptsOrStartsApp() {
        var machine = PermissionRecoveryMachine()
        let effects = machine.handle(.launched(location: .readOnlyVolume, trusted: false))

        XCTAssertEqual(machine.phase, .transientShell(.readOnlyVolume))
        XCTAssertEqual(effects, [.setActivationPolicy(.regular), .showGuide])
        XCTAssertFalse(effects.contains(.requestSystemPrompt))
        XCTAssertFalse(effects.contains(.startApp))
    }

    func testTrustedLaunchStartsApp() {
        var machine = PermissionRecoveryMachine()
        let effects = machine.handle(.launched(location: .applications, trusted: true))

        XCTAssertEqual(machine.phase, .running)
        XCTAssertEqual(effects, [.setActivationPolicy(.accessory), .startApp])
    }

    func testInitialUntrustedLaunchStartsPollingAndRequestsPermission() {
        for location: AppInstallLocation in [.applications, .other] {
            var machine = PermissionRecoveryMachine()
            let effects = machine.handle(.launched(location: location, trusted: false))
            guard case let .onboarding(episode) = machine.phase else { return XCTFail("expected onboarding") }
            XCTAssertEqual(effects, [
                .setActivationPolicy(.accessory),
                .startPermissionEpisode(episode: episode),
                .requestSystemPrompt,
            ])
        }
    }

    func testLatePermissionGrantOnlyStartsRuntimeWithoutTouchingGuideWindows() {
        let spy = PermissionSpy(trusted: false)
        let handler = EffectSpy()
        let coordinator = PermissionRecoveryCoordinator(handler: handler, permissionService: spy.service,
                                                       installLocation: .applications)
        coordinator.launched(trusted: false)
        spy.trusted = true
        coordinator.applicationDidBecomeActive()
        XCTAssertEqual(handler.calls, ["policy:accessory", "policy:accessory", "startApp"])
    }

    func testMissingInitialGrantNeverOpensAnAppGuideOrRepeatsThePrompt() {
        let spy = PermissionSpy(trusted: false)
        let handler = EffectSpy()
        let model = AccessibilityPermissionModel(permissionService: spy.service, installLocation: .applications)
        let coordinator = PermissionRecoveryCoordinator(handler: handler, permissionService: spy.service,
                                                        installLocation: .applications, makeModel: { model })
        defer { coordinator.quit() }
        coordinator.launched(trusted: false)
        for _ in 0..<4 {
            model.checkNow()
            coordinator.applicationDidBecomeActive()
            XCTAssertFalse(handler.calls.contains("showGuide"))
            XCTAssertFalse(handler.calls.contains("startApp"))
            XCTAssertEqual(spy.promptCount, 1)
            XCTAssertEqual(spy.settingsURLs.count, 1)
        }
        XCTAssertEqual(handler.calls, ["policy:accessory"])
    }

    func testLateInitialGrantStartsTheTaskbarOnceWithoutEverOpeningTheGuide() {
        let spy = PermissionSpy(trusted: false)
        let handler = EffectSpy()
        let model = AccessibilityPermissionModel(permissionService: spy.service, installLocation: .applications)
        let coordinator = PermissionRecoveryCoordinator(handler: handler, permissionService: spy.service,
                                                        installLocation: .applications, makeModel: { model })
        defer { coordinator.quit() }
        coordinator.launched(trusted: false)
        model.checkNow()
        spy.trusted = true
        coordinator.applicationDidBecomeActive()
        model.checkNow()
        XCTAssertEqual(coordinator.phase, .running)
        XCTAssertEqual(handler.calls.filter { $0 == "startApp" }.count, 1)
        XCTAssertFalse(handler.calls.contains("showGuide"))
        XCTAssertFalse(handler.calls.contains("launchNewInstance"))
        XCTAssertEqual(spy.promptCount, 1)
        XCTAssertEqual(spy.settingsURLs.count, 1)
    }

    func testGrantBetweenLaunchCheckAndPollingDoesNotFlashEitherPrompt() {
        let spy = PermissionSpy(trusted: true)
        let handler = EffectSpy()
        let coordinator = PermissionRecoveryCoordinator(handler: handler, permissionService: spy.service, installLocation: .applications)
        defer { coordinator.quit() }
        coordinator.launched(trusted: false)
        XCTAssertEqual(coordinator.phase, .running)
        XCTAssertFalse(handler.calls.contains("showGuide"))
        XCTAssertEqual(handler.calls.filter { $0 == "startApp" }.count, 1)
        XCTAssertEqual(spy.promptCount, 0)
        XCTAssertTrue(spy.settingsURLs.isEmpty)
    }

    func testQuittingWhileWaitingForInitialPermissionPreventsALateStartup() {
        let spy = PermissionSpy(trusted: false)
        let handler = EffectSpy()
        let model = AccessibilityPermissionModel(permissionService: spy.service, installLocation: .applications)
        let coordinator = PermissionRecoveryCoordinator(handler: handler, permissionService: spy.service,
                                                        installLocation: .applications, makeModel: { model })
        coordinator.launched(trusted: false)
        coordinator.quit()
        spy.trusted = true
        model.checkNow()
        coordinator.applicationDidBecomeActive()
        XCTAssertEqual(coordinator.phase, .terminating)
        XCTAssertFalse(handler.calls.contains("showGuide"))
        XCTAssertFalse(handler.calls.contains("startApp"))
        XCTAssertEqual(handler.calls.filter { $0 == "terminateSelf" }.count, 1)
    }

    func testInitialGrantContinuesInProcessWithoutRelaunch() {
        var machine = PermissionRecoveryMachine()
        _ = machine.handle(.launched(location: .applications, trusted: false))
        guard case let .onboarding(episode) = machine.phase else { return XCTFail("expected onboarding") }

        let effects = machine.handle(.grantObserved(episode: episode))
        XCTAssertEqual(machine.phase, .running)
        XCTAssertTrue(effects.contains(.startApp))
    }

    func testTransientCopyCoordinatorNeitherTerminatesNorPrompts() {
        let spy = PermissionSpy(trusted: false)
        let handler = EffectSpy()
        let coordinator = PermissionRecoveryCoordinator(
            handler: handler,
            permissionService: spy.service,
            installLocation: .appTranslocation
        )

        coordinator.launched(trusted: false)

        XCTAssertEqual(coordinator.phase, .transientShell(.appTranslocation))
        XCTAssertEqual(handler.calls, ["policy:regular", "showGuide"])
        XCTAssertEqual(spy.promptCount, 0)
        XCTAssertFalse(handler.calls.contains("startApp"))
    }

    private func location(_ path: String, readOnly: Bool? = false) -> AppInstallLocation {
        AppInstallLocation(
            bundleURL: URL(fileURLWithPath: path, isDirectory: true),
            isReadOnlyVolume: { _ in readOnly }
        )
    }

}


@MainActor
private final class EffectSpy: PermissionEffectHandler {
    var calls: [String] = []

    func startApp() { calls.append("startApp") }
    func setActivationPolicy(_ policy: PermissionActivationPolicy) { calls.append("policy:\(policy)") }
    func showGuideWindow() { calls.append("showGuide") }
    func openApplicationsFolder() { calls.append("openApplications") }
    func terminateSelf() { calls.append("terminateSelf") }
}

@MainActor
private final class PermissionSpy {
    var trusted: Bool
    private(set) var checks = 0
    private(set) var promptCount = 0
    private(set) var settingsURLs: [URL] = []

    init(trusted: Bool) {
        self.trusted = trusted
    }

    var service: PermissionService {
        PermissionService(
            trustCheck: { self.checks += 1; return self.trusted },
            promptRequest: {
                self.promptCount += 1
                return self.trusted
            },
            openSettings: { self.settingsURLs.append($0) },
            readOnlyVolumeCheck: { _ in false }
        )
    }
}
