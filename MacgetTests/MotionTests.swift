import XCTest
import SwiftUI
@testable import Macget

/// Views never read Reduce Motion themselves; they ask `Motion` for a role. With
/// Reduce Motion on, nothing loops and nothing travels: every role is either a
/// short fade or no animation at all.
final class MotionTests: XCTestCase {

    func test_reduceMotion_disablesEveryLoop() {
        let motion = Motion(reduceMotion: true)
        for loop in MotionLoop.allCases {
            XCTAssertFalse(motion.allowsLoop(loop), "\(loop) still loops under Reduce Motion")
        }
    }

    func test_fullMotion_allowsEveryLoop() {
        let motion = Motion(reduceMotion: false)
        for loop in MotionLoop.allCases {
            XCTAssertTrue(motion.allowsLoop(loop), "\(loop)")
        }
    }

    func test_reduceMotion_keepsOnlyShortFadesOrNil() {
        let motion = Motion(reduceMotion: true)
        for role in MotionRole.allCases {
            if let d = motion.reducedDuration(role) {
                XCTAssertLessThanOrEqual(d, 0.2, "\(role) runs \(d) s under Reduce Motion")
            }
            XCTAssertEqual(motion.animation(role) == nil, motion.reducedDuration(role) == nil, "\(role)")
        }
        // Spot-check the table in the spec.
        XCTAssertEqual(motion.reducedDuration(.cardEnter), 0.15)
        XCTAssertEqual(motion.reducedDuration(.completionTravel), 0.2)
        XCTAssertEqual(motion.reducedDuration(.lensSelect), nil, "the chip moves instantly")
        XCTAssertEqual(motion.reducedDuration(.hoverLift), nil, "no lift")
        XCTAssertEqual(motion.reducedDuration(.deckFan), nil, "no fan")
        XCTAssertEqual(motion.reducedDuration(.windowStagger), nil)
        XCTAssertEqual(motion.reducedDuration(.numeric), nil, "plain swap")
        XCTAssertEqual(motion.reducedDuration(.failure), nil, "border colour only")
    }

    func test_fullMotion_returnsAnAnimationForEveryRole() {
        let motion = Motion(reduceMotion: false)
        for role in MotionRole.allCases {
            XCTAssertNotNil(motion.animation(role), "\(role)")
            XCTAssertNil(motion.reducedDuration(role), "\(role) is not reduced at full motion")
        }
    }
}
