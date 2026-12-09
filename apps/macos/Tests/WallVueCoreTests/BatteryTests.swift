import XCTest
@testable import WallVueCore

final class PlayOnBatteryAnywayTests: XCTestCase {
    func testPlayAnywayLiftsTheBatteryAndLowPowerRules() {
        var rules = PlaybackRules()
        rules.pauseOnBattery = true

        var env = PlaybackEnvironment()
        env.onBattery = true
        XCTAssertEqual(PlaybackPolicy.decide(env, rules: rules), .pause(.battery))
        env.lowPowerMode = true
        XCTAssertEqual(PlaybackPolicy.decide(env, rules: rules), .pause(.lowPowerMode))

        env.playOnBatteryAnyway = true
        XCTAssertEqual(PlaybackPolicy.decide(env, rules: rules), .play)
    }

    func testPlayAnywayLeavesEveryOtherReasonAlone() {
        var env = PlaybackEnvironment()
        env.onBattery = true
        env.playOnBatteryAnyway = true

        var hot = env
        hot.thermallyConstrained = true
        XCTAssertEqual(PlaybackPolicy.decide(hot, rules: PlaybackRules()), .pause(.thermal))

        var covered = env
        covered.desktopVisible = false
        XCTAssertEqual(PlaybackPolicy.decide(covered, rules: PlaybackRules()), .pause(.covered))

        var paused = env
        paused.userPaused = true
        XCTAssertEqual(PlaybackPolicy.decide(paused, rules: PlaybackRules()), .pause(.user))

        var locked = env
        locked.sessionLocked = true
        XCTAssertEqual(PlaybackPolicy.decide(locked, rules: PlaybackRules()), .pause(.locked))
    }
}

final class BatteryImpactTests: XCTestCase {
    func testBiggerAndFasterVideosCostMore() {
        let hd30 = BatteryImpact.extraWatts(width: 1920, height: 1080, frameRate: 30)
        let uhd30 = BatteryImpact.extraWatts(width: 3840, height: 2160, frameRate: 30)
        let uhd60 = BatteryImpact.extraWatts(width: 3840, height: 2160, frameRate: 60)
        XCTAssertLessThan(hd30, uhd30)
        XCTAssertLessThan(uhd30, uhd60)
        XCTAssertEqual(uhd30, BatteryImpact.baseWatts + BatteryImpact.wattsPer4K30, accuracy: 0.0001)
    }

    func testUnknownSizeCountsAs4K30() {
        XCTAssertEqual(
            BatteryImpact.extraWatts(width: 0, height: 0, frameRate: 0),
            BatteryImpact.extraWatts(width: 3840, height: 2160, frameRate: 30),
            accuracy: 0.0001
        )
    }

    func testPercentPerHour() {
        // 1.5 W from a 72 Wh battery is a little over 2% an hour.
        XCTAssertEqual(BatteryImpact.percentPerHour(extraWatts: 1.5, batteryWattHours: 72), 3)
        XCTAssertEqual(BatteryImpact.percentPerHour(extraWatts: 0.1, batteryWattHours: 100), 1)
        XCTAssertNil(BatteryImpact.percentPerHour(extraWatts: 1.5, batteryWattHours: nil))
        XCTAssertNil(BatteryImpact.percentPerHour(extraWatts: 1.5, batteryWattHours: 0))
    }

    func testTimeLeftLabel() {
        XCTAssertEqual(BatteryImpact.timeLeftLabel(seconds: 7500), "2 h 05 min")
        XCTAssertEqual(BatteryImpact.timeLeftLabel(seconds: 1800), "30 min")
        XCTAssertNil(BatteryImpact.timeLeftLabel(seconds: 30))
        XCTAssertNil(BatteryImpact.timeLeftLabel(seconds: .infinity))
    }
}
