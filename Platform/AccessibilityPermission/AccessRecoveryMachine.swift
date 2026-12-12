import Foundation

enum PermissionActivationPolicy: Equatable {
    case accessory
    case regular
}

enum PermissionPhase: Equatable {
    case idle
    case transientShell(AppInstallLocation)
    case onboarding(episode: UInt64)
    case running
    case terminating
}

enum PermissionEvent: Equatable {
    case launched(location: AppInstallLocation, trusted: Bool)
    case grantObserved(episode: UInt64)
    case quitRequested
    case terminationRequested
}

enum PermissionEffect: Equatable {
    case startApp
    case setActivationPolicy(PermissionActivationPolicy)
    case showGuide
    case startPermissionEpisode(episode: UInt64)
    case stopPermissionEpisode
    case requestSystemPrompt
    case terminateSelf
}

struct PermissionRecoveryMachine: Equatable {
    private(set) var phase: PermissionPhase = .idle
    private var episodeCounter: UInt64 = 0

    init() {}

    mutating func handle(_ event: PermissionEvent) -> [PermissionEffect] {
        guard phase != .terminating else { return [] }
        switch event {
        case .terminationRequested:
            phase = .terminating
            return [.stopPermissionEpisode]
        case .quitRequested:
            phase = .terminating
            return [.stopPermissionEpisode, .terminateSelf]
        case let .launched(location, trusted):
            guard phase == .idle else { return [] }
            if location.isTransient {
                phase = .transientShell(location)
                return [.setActivationPolicy(.regular), .showGuide]
            }
            if trusted {
                phase = .running
                return [.setActivationPolicy(.accessory), .startApp]
            }
            episodeCounter &+= 1
            phase = .onboarding(episode: episodeCounter)
            return [.setActivationPolicy(.accessory),
                    .startPermissionEpisode(episode: episodeCounter), .requestSystemPrompt]
        case let .grantObserved(episode):
            guard phase == .onboarding(episode: episode) else { return [] }
            phase = .running
            return [.stopPermissionEpisode, .setActivationPolicy(.accessory), .startApp]
        }
    }
}
