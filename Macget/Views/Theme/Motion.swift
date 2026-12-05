import SwiftUI

/// Every animated moment in the window, by what it means rather than how it
/// moves. Views ask `Motion` for a role and never read Reduce Motion themselves.
enum MotionRole: CaseIterable {
    case cardEnter, heroExpand, heroPromote, completionTravel, railWidth, numeric, lensSelect,
         libraryReflow, hoverLift, deckFan, deckLift, detectionChip, toast, dropZone, pillChange,
         pauseResume, windowStagger, failure, appearance
}

/// Repeating animations. Each one runs only while something is actually
/// happening (bytes moving, a drag in progress); an idle window is still.
enum MotionLoop: CaseIterable {
    case railHeadGlow, indeterminateSweep, dotBreathe, tickPulse, dropBreathe
}

struct Motion: Equatable {
    let reduceMotion: Bool

    /// The animation for a role, or nil for no animation.
    func animation(_ role: MotionRole) -> Animation? {
        if reduceMotion {
            return reducedDuration(role).map { .easeInOut(duration: $0) }
        }
        switch role {
        case .cardEnter:        return .spring(duration: 0.45, bounce: 0.25)
        case .heroExpand:       return .spring(duration: 0.40, bounce: 0.12)
        case .heroPromote:      return .spring(duration: 0.40, bounce: 0.12)
        case .completionTravel: return .spring(duration: 0.55, bounce: 0.15)
        case .railWidth:        return .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.35)
        case .numeric:          return .snappy(duration: 0.25)
        case .lensSelect:       return .snappy(duration: 0.28)
        case .libraryReflow:    return .easeOut(duration: 0.12)
        case .hoverLift:        return .easeOut(duration: 0.12)
        case .deckFan:          return .easeOut(duration: 0.18)
        case .deckLift:         return .spring(duration: 0.45, bounce: 0.2)
        case .detectionChip:    return .easeOut(duration: 0.25)
        case .toast:            return .easeOut(duration: 0.25)
        case .dropZone:         return .easeOut(duration: 0.25)
        case .pillChange:       return .easeInOut(duration: 0.2)
        case .pauseResume:      return .easeInOut(duration: 0.2)
        case .windowStagger:    return .spring(duration: 0.40, bounce: 0.10)
        case .failure:          return .easeInOut(duration: 0.35)
        case .appearance:       return .easeInOut(duration: 0.35)
        }
    }

    /// Under Reduce Motion, the length of the cross-fade that replaces a role's
    /// motion, or nil when the change is instant. Always nil at full motion.
    func reducedDuration(_ role: MotionRole) -> Double? {
        guard reduceMotion else { return nil }
        switch role {
        case .cardEnter, .heroExpand, .heroPromote, .deckLift, .toast, .appearance:
            return 0.15
        case .completionTravel, .railWidth, .pillChange, .pauseResume:
            return 0.2
        case .libraryReflow, .detectionChip:
            return 0.12
        case .lensSelect, .numeric, .hoverLift, .deckFan, .windowStagger, .failure, .dropZone:
            return nil
        }
    }

    func allowsLoop(_ loop: MotionLoop) -> Bool { !reduceMotion }

    /// The Reduce Motion rail eases linearly rather than on a curve.
    var railAnimation: Animation? {
        reduceMotion ? .linear(duration: 0.2) : animation(.railWidth)
    }
}

extension EnvironmentValues {
    /// Set once in `ThemedRoot` from `accessibilityReduceMotion`.
    @Entry var motion = Motion(reduceMotion: false)
}
