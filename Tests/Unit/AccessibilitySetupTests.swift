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
        let state = PermissionOnboardingState.initial(installLocation: .readOnlyVolume, isTrusted: true)
        XCTAssertEqual(state, .moveToApplications(.readOnlyVolume))
    }

    func testWaitingBecomesStalledAtEightSecondsAndGrantedWhenTrusted() {
        let waiting = PermissionOnboardingState.waiting
        XCTAssertEqual(waiting.updated(isTrusted: false, elapsed: 7.999, stallAfter: 8), .waiting)
        XCTAssertEqual(waiting.updated(isTrusted: false, elapsed: 8, stallAfter: 8), .stalled)
        XCTAssertEqual(waiting.updated(isTrusted: true, elapsed: 99, stallAfter: 8), .granted)
    }

    func testMoveToApplicationsNeverLeavesItsBranch() {
        let state = PermissionOnboardingState.moveToApplications(.appTranslocation)
        XCTAssertEqual(state.updated(isTrusted: true, elapsed: 99, stallAfter: 8), state)
    }

    func testTransientCopyNeverChecksOrRequestsPermission() {
        let spy = PermissionSpy(trusted: false)
        let model = AccessibilityPermissionModel(
            permissionService: spy.service,
            installLocation: .readOnlyVolume,
            initialTrusted: false,
            now: { 0 }
        )
        model.startPolling()
        model.requestSystemPromptIfNeeded()
        model.checkNow()

        XCTAssertEqual(spy.promptCount, 0)
        XCTAssertEqual(model.state, .moveToApplications(.readOnlyVolume))
    }

    func testStableCopyRequestsNativePromptAtMostOnce() {
        let spy = PermissionSpy(trusted: false)
        let model = AccessibilityPermissionModel(
            permissionService: spy.service,
            installLocation: .applications,
            initialTrusted: false,
            now: { 0 }
        )
        model.requestSystemPromptIfNeeded()
        model.requestSystemPromptIfNeeded()

        XCTAssertEqual(spy.promptCount, 1)
    }

    func testPollingTransitionsToStalledAfterEightSeconds() {
        let spy = PermissionSpy(trusted: false)
        var clock: TimeInterval = 0
        let model = AccessibilityPermissionModel(
            permissionService: spy.service,
            installLocation: .applications,
            initialTrusted: false,
            now: { clock },
            stallAfter: 8
        )
        model.startPolling()
        XCTAssertEqual(model.state, .waiting)

        clock = 7.999
        model.checkNow()
        XCTAssertEqual(model.state, .waiting)

        clock = 8
        model.checkNow()
        XCTAssertEqual(model.state, .stalled)
        model.stop()
    }

    func testActivationRechecksAndGrantCallbackIsOneShot() {
        let spy = PermissionSpy(trusted: false)
        let model = AccessibilityPermissionModel(
            permissionService: spy.service,
            installLocation: .applications,
            initialTrusted: false,
            now: { 0 }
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
        XCTAssertEqual(model.state, .granted)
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

    func testInitialUntrustedLaunchRequestsOnlyTheSystemPrompt() {
        for location: AppInstallLocation in [.applications, .other] {
            var machine = PermissionRecoveryMachine()
            let effects = machine.handle(.launched(location: location, trusted: false))
            guard case let .onboarding(episode) = machine.phase else { return XCTFail("expected onboarding") }
            XCTAssertEqual(effects, [
                .setActivationPolicy(.accessory),
                .startPermissionEpisode(purpose: .initialLaunch, episode: episode),
                .requestSystemPrompt,
            ])
            for state: PermissionOnboardingState in [.waiting, .stalled, .granted] {
                XCTAssertNil(PermissionRecoveryMachine.presentation(phase: machine.phase, onboarding: state))
            }
        }
    }

    func testMissingInitialGrantNeverOpensAnAppGuideOrRepeatsThePrompt() {
        var clock: TimeInterval = 0
        let spy = PermissionSpy(trusted: false)
        let handler = EffectSpy()
        let model = AccessibilityPermissionModel(permissionService: spy.service, installLocation: .applications, now: { clock })
        let coordinator = PermissionRecoveryCoordinator(handler: handler, permissionService: spy.service,
                                                        installLocation: .applications, makeModel: { _, _ in model })
        defer { coordinator.quit() }
        coordinator.launched(trusted: false)
        for elapsed: TimeInterval in [0, 8, 60, 86_400] {
            clock = elapsed
            model.checkNow()
            coordinator.applicationDidBecomeActive()
            coordinator.recheck()
            XCTAssertNil(coordinator.presentation)
            XCTAssertFalse(handler.calls.contains("showGuide"))
            XCTAssertFalse(handler.calls.contains("updateGuide"))
            XCTAssertFalse(handler.calls.contains("startApp"))
            XCTAssertEqual(spy.promptCount, 1)
        }
        XCTAssertEqual(handler.calls, ["policy:accessory"])
    }

    func testLateInitialGrantStartsTheTaskbarOnceWithoutEverOpeningTheGuide() {
        var clock: TimeInterval = 0
        let spy = PermissionSpy(trusted: false)
        let handler = EffectSpy()
        let model = AccessibilityPermissionModel(permissionService: spy.service, installLocation: .applications, now: { clock })
        let coordinator = PermissionRecoveryCoordinator(handler: handler, permissionService: spy.service,
                                                        installLocation: .applications, makeModel: { _, _ in model })
        defer { coordinator.quit() }
        coordinator.launched(trusted: false)
        clock = 120
        model.checkNow()
        spy.trusted = true
        coordinator.applicationDidBecomeActive()
        coordinator.recheck()
        model.checkNow()
        XCTAssertEqual(coordinator.phase, .running)
        XCTAssertNil(coordinator.presentation)
        XCTAssertEqual(handler.calls.filter { $0 == "startApp" }.count, 1)
        XCTAssertFalse(handler.calls.contains("showGuide"))
        XCTAssertFalse(handler.calls.contains("launchNewInstance"))
        XCTAssertEqual(spy.promptCount, 1)
    }

    func testGrantBetweenLaunchCheckAndPollingDoesNotFlashEitherPrompt() {
        let spy = PermissionSpy(trusted: true)
        let handler = EffectSpy()
        let coordinator = PermissionRecoveryCoordinator(handler: handler, permissionService: spy.service, installLocation: .applications)
        defer { coordinator.quit() }
        coordinator.launched(trusted: false)
        XCTAssertEqual(coordinator.phase, .running)
        XCTAssertNil(coordinator.presentation)
        XCTAssertFalse(handler.calls.contains("showGuide"))
        XCTAssertEqual(handler.calls.filter { $0 == "startApp" }.count, 1)
        XCTAssertEqual(spy.promptCount, 0)
    }

    func testQuittingWhileWaitingForInitialPermissionPreventsALateStartup() {
        let spy = PermissionSpy(trusted: false)
        let handler = EffectSpy()
        let model = AccessibilityPermissionModel(permissionService: spy.service, installLocation: .applications)
        let coordinator = PermissionRecoveryCoordinator(handler: handler, permissionService: spy.service,
                                                        installLocation: .applications, makeModel: { _, _ in model })
        coordinator.launched(trusted: false)
        coordinator.quit()
        spy.trusted = true
        model.checkNow()
        coordinator.applicationDidBecomeActive()
        XCTAssertEqual(coordinator.phase, .terminating)
        XCTAssertNil(coordinator.presentation)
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

        XCTAssertEqual(coordinator.presentation, .moveToApplications(.appTranslocation))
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
    var onGuideUpdate: (() -> Void)?

    func startApp() { calls.append("startApp") }
    func setActivationPolicy(_ policy: PermissionActivationPolicy) { calls.append("policy:\(policy)") }
    func showGuideWindow() { calls.append("showGuide") }
    func updateGuideWindow() { calls.append("updateGuide"); onGuideUpdate?() }
    func closeGuideWindow() { calls.append("closeGuide") }
    func openAccessibilitySettings() { calls.append("openSettings") }
    func openApplicationsFolder() { calls.append("openApplications") }
    func terminateSelf() { calls.append("terminateSelf") }
}

private final class PermissionSpy {
    var trusted: Bool
    private(set) var promptCount = 0

    init(trusted: Bool) {
        self.trusted = trusted
    }

    var service: PermissionService {
        PermissionService(
            trustCheck: { self.trusted },
            promptRequest: {
                self.promptCount += 1
                return self.trusted
            },
            readOnlyVolumeCheck: { _ in false }
        )
    }
}
