import CoreGraphics
import Foundation

private enum NativeTabOwner {
    case none
    case unique(CGWindowID)
    case ambiguous

    static func resolve<Seat>(_ seats: [Seat], matching predicate: (Seat) -> Bool,
                              id: (Seat) -> CGWindowID) -> Self {
        var owner = Self.none
        for seat in seats where predicate(seat) {
            if case .none = owner {
                owner = .unique(id(seat))
            } else {
                owner = .ambiguous
            }
        }
        return owner
    }
}

enum TabFoldDecision {
    enum Verdict: Equatable {
        case fold(ownerActiveCgID: CGWindowID?, reason: Reason)
        case newSeat
    }

    enum Reason: String {
        case membership
    }

    static func decisionFromEvidence(candidateCgID: CGWindowID, candidateIsMinimized: Bool, placedSeats: [PlacedSeat]) -> Verdict {
        guard candidateIsMinimized else { return .newSeat }
        let owner = NativeTabOwner.resolve(placedSeats, matching: { $0.priorTabWindowNumbers.contains(candidateCgID) },
                                           id: \.seatActiveWindowNumber)
        switch owner {
        case .none: return .newSeat
        case let .unique(id): return .fold(ownerActiveCgID: id, reason: .membership)
        case .ambiguous: return .fold(ownerActiveCgID: nil, reason: .membership)
        }
    }

    struct PlacedSeat {
        let seatActiveWindowNumber: CGWindowID
        let priorTabWindowNumbers: Set<CGWindowID>
    }
}

enum TabMergeDecision {
    static func decisionFromEvidence(
        candidateIsConfirmedDormant: Bool,
        candidateIsOnScreen: Bool,
        candidateCGBounds: CGRect?,
        candidateSeatBounds: CGRect?,
        axPresentSeats: [AXPresentSeat],
        frameKey: (CGRect?) -> String?
    ) -> Verdict {
        guard candidateIsConfirmedDormant, !candidateIsOnScreen,
              let key = frameKey(candidateCGBounds ?? candidateSeatBounds) else { return .retain }

        let owner = NativeTabOwner.resolve(axPresentSeats, matching: { seat in
            !seat.isMinimized && frameKey(seat.bounds) == key
        }, id: \.seatActiveWindowNumber)
        switch owner {
        case .none: return .retain
        case let .unique(id): return .release(ownerActiveCgID: id)
        case .ambiguous: return .release(ownerActiveCgID: nil)
        }
    }

    enum Verdict: Equatable {
        case release(ownerActiveCgID: CGWindowID?)
        case retain
    }

    struct AXPresentSeat {
        let seatActiveWindowNumber: CGWindowID
        let bounds: CGRect?
        let isMinimized: Bool
    }
}

enum PhantomSeatDecision {
    static func permitsSeatRelease(
        everSeenVisible: Bool,
        axAbsentFor: TimeInterval,
        threshold: TimeInterval,
        cgStillPresent: Bool,
        axReadSawWindows: Bool,
        axPresentSiblingCount: Int,
        confirmedDormantWindow: Bool,
        hasCoframedAXSibling: Bool
    ) -> Bool {
        !everSeenVisible && axAbsentFor >= threshold && cgStillPresent && axReadSawWindows
            && axPresentSiblingCount > 0 && confirmedDormantWindow && hasCoframedAXSibling
    }
}
