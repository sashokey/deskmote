import Foundation

#if !DESKMOTE_BASE && !DESKMOTE_TEST
import CommandShift
import FnCommand
import NaturalSwitch
#endif

@MainActor
enum DeskMoteModuleRegistry {
    static func makeLeadingSlotFactory(
        makeFull: (@MainActor () -> TaskbarLeadingSlotFactory)? = nil
    ) -> TaskbarLeadingSlotFactory? {
        #if DESKMOTE_BASE
        nil
        #elseif DESKMOTE_TEST
        makeFull?()
        #else
        makeFull?() ?? makeProductionLeadingSlotFactory()
        #endif
    }

    static func production() -> [DeskMoteModuleToggle] {
        #if DESKMOTE_BASE || DESKMOTE_TEST
        []
        #else
        [commandShift(), naturalSwitch(), fnCommand()]
        #endif
    }

    #if !DESKMOTE_BASE && !DESKMOTE_TEST
    private static func commandShift() -> DeskMoteModuleToggle {
        let service = CommandShiftModule()
        let toggle = DeskMoteModuleToggle(
            id: "command-shift", title: String(localized: "Use Shift–Command to Switch Input Sources"),
            defaults: .standard, requiresAccessibility: true,
            start: { prompt in
                switch service.start(requestPermission: prompt) {
                case .running: .running
                case .permissionRequired: .permissionRequired
                case .unavailable: .unavailable
                }
            }, stop: service.stop
        )
        service.onInterruption = { [weak toggle] permissionRequired in
            toggle?.moduleStopped(permissionRequired ? .permissionRequired : .unavailable)
        }
        return toggle
    }

    private static func naturalSwitch() -> DeskMoteModuleToggle {
        let service = NaturalSwitchModule()
        let toggle = DeskMoteModuleToggle(
            id: "natural-switch", title: String(localized: "Auto-Switch Scroll Direction"), defaults: .standard,
            start: { prompt in service.start(presentStartupError: prompt) ? .running : .unavailable },
            stop: service.stop
        )
        service.onInterruption = { [weak toggle] in toggle?.moduleStopped(.unavailable) }
        return toggle
    }

    private static func fnCommand() -> DeskMoteModuleToggle {
        let service = FnCommandModule()
        let toggle = DeskMoteModuleToggle(
            id: "fn-command", title: String(localized: "Use Fn as Command"), defaults: .standard,
            requiresActiveSession: true,
            startAction: .deferred { prompt in
                switch await service.start(requestPermission: prompt) {
                case .running: .running
                case .permissionRequired, .unavailable: .unavailable
                }
            }, stop: service.stop
        )
        service.onInterruption = { [weak toggle] _ in toggle?.moduleStopped(.unavailable) }
        return toggle
    }
    #endif
}
