import AppKit
import Foundation
import Security

struct ApplicationOwnership: Sendable {
    let applications: @Sendable () -> [ApplicationOwnerRead]
    let identity: @Sendable (pid_t, String?) -> ScanAdmissionDecision.ProcessIdentity
    let signingTeam: @Sendable (pid_t, String) -> String?

    init(applications: @escaping @Sendable () -> [ApplicationOwnerRead] = ApplicationOwnership.runningApplications,
         identity: @escaping @Sendable (pid_t, String?) -> ScanAdmissionDecision.ProcessIdentity = {
             LiveAppTrackerProcessProvider().identity(pid: $0, bundleID: $1)
         }, signingTeam: @escaping @Sendable (pid_t, String) -> String? = {
             ApplicationOwnership.verifiedSigningTeam(pid: $0, identifier: $1)
         }) {
        self.applications = applications
        self.identity = identity
        self.signingTeam = signingTeam
    }

    func owner(for pid: pid_t) -> ApplicationOwnerRead? {
        guard pid > 0 else { return nil }
        return owner(for: pid, applications: applications())
    }

    private func owner(for pid: pid_t, applications: [ApplicationOwnerRead],
                       cancellation: OperationCancellation? = nil) -> ApplicationOwnerRead? {
        guard let helper = applications.first(where: { $0.identity.pid == pid }),
              helper.application.activationPolicy == .accessory, let helperBundle = bundleComponents(helper.application),
              helperBundle.last?.lowercased().hasSuffix(".app") == true,
              let helperID = helper.application.bundleIdentifier,
              !ApplicationIdentity.isDeskMote(helperID),
              isCurrent(helper) else { return nil }
        let candidates = applications.filter { candidate in
            guard candidate.identity.pid != pid, candidate.application.activationPolicy == .regular,
                  candidate.application.canOwnTaskbarWindows, let parent = bundleComponents(candidate.application),
                  helperBundle.count > parent.count + 1, helperBundle.starts(with: parent),
                  helperBundle[parent.count] == "Contents", isCurrent(candidate) else { return false }
            return true
        }
        guard candidates.count == 1, let candidate = candidates.first,
              let candidateID = candidate.application.bundleIdentifier,
              cancellation?.isCancelled != true,
              let helperTeam = signingTeam(pid, helperID), !helperTeam.isEmpty,
              cancellation?.isCancelled != true,
              let parentTeam = signingTeam(candidate.identity.pid, candidateID), parentTeam == helperTeam,
              cancellation?.isCancelled != true,
              isCurrent(helper), isCurrent(candidate) else { return nil }
        return candidate
    }

    func owners(for pids: Set<pid_t>, cancellation: OperationCancellation = OperationCancellation()) -> [pid_t: ApplicationOwnerRead] {
        let pids = pids.filter { $0 > 0 }
        guard !pids.isEmpty, !cancellation.isCancelled else { return [:] }
        let applications = applications()
        var result: [pid_t: ApplicationOwnerRead] = [:]
        for pid in pids {
            guard !cancellation.isCancelled else { break }
            result[pid] = owner(for: pid, applications: applications, cancellation: cancellation)
        }
        return result
    }

    private func isCurrent(_ application: ApplicationOwnerRead) -> Bool {
        guard application.identity.bundleID == application.application.bundleIdentifier else { return false }
        return ScanAdmissionDecision.ProcessIdentity.matches(probed: application.identity,
            current: identity(application.identity.pid, application.application.bundleIdentifier))
    }

    private func bundleComponents(_ application: AppTrackerWindowEligibility.Application) -> [String]? {
        guard let origin = ApplicationOrigin(bundleURL: application.bundleURL),
              let executablePath = application.executablePath, executablePath.hasPrefix("/") else { return nil }
        let bundle = URL(fileURLWithPath: origin.bundlePath).pathComponents
        let executable = URL(fileURLWithPath: executablePath).standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let directory = bundle + ["Contents", "MacOS"]
        guard executable.count > directory.count, executable.starts(with: directory) else { return nil }
        return bundle
    }

    private static func runningApplications() -> [ApplicationOwnerRead] {
        let process = LiveAppTrackerProcessProvider()
        return NSWorkspace.shared.runningApplications.compactMap { application in
            guard !application.isTerminated else { return nil }
            let profile = AppTrackerWindowEligibility.Application(bundleIdentifier: application.bundleIdentifier,
                appName: application.localizedName ?? application.bundleIdentifier ?? "",
                activationPolicy: application.activationPolicy, executablePath: application.executableURL?.path,
                bundleURL: application.bundleURL)
            return (process.identity(pid: application.processIdentifier, bundleID: profile.bundleIdentifier), profile)
        }
    }

    static func verifiedSigningTeam(
        pid: pid_t, identifier: String,
        validate: @Sendable (SecCode, SecCSFlags, SecRequirement) -> OSStatus = { SecCodeCheckValidity($0, $1, $2) }
    ) -> String? {
        guard pid > 0, !identifier.isEmpty else { return nil }
        var code: SecCode?
        guard unsafe SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
              let code else { return nil }
        var requirement: SecRequirement?
        guard unsafe SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement) == errSecSuccess,
              let requirement, validate(code, .noNetworkAccess, requirement) == errSecSuccess else { return nil }
        var staticCode: SecStaticCode?
        guard unsafe SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard unsafe SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let information = information as? [String: Any],
              information[kSecCodeInfoIdentifier as String] as? String == identifier,
              let team = information[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty else { return nil }
        return team
    }
}
