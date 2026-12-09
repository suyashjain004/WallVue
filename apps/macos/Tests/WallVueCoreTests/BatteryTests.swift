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

final class BatteryWarningTests: XCTestCase {
    func testTitleSaysWhyInOrderOfUrgency() {
        func title(_ level: Int?, _ lowPower: Bool) -> String {
            BatteryWarning.make(level: level, lowPowerMode: lowPower, wallpaperTitle: nil, percentPerHour: nil, timeLeft: nil).title
        }
        XCTAssertEqual(title(20, false), "Your battery is low (20%)")
        XCTAssertEqual(title(12, true), "Your battery is low (12%)")
        XCTAssertEqual(title(21, true), "Low Power Mode is on")
        XCTAssertEqual(title(87, false), "Your Mac is on battery (87%)")
        XCTAssertEqual(title(nil, false), "Your Mac is on battery")
        XCTAssertEqual(title(nil, true), "Low Power Mode is on")
    }

    func testMessageNamesTheWallpaperTheCostAndTimeLeft() {
        let warning = BatteryWarning.make(
            level: 63, lowPowerMode: false, wallpaperTitle: "Aurora Veil", percentPerHour: 3, timeLeft: "2 h 05 min"
        )
        XCTAssertTrue(warning.message.hasPrefix("Playing “Aurora Veil” uses about 3% of your battery an hour"), warning.message)
        XCTAssertTrue(warning.message.contains("macOS expects about 2 h 05 min left right now."))
        XCTAssertTrue(warning.message.hasSuffix("until you plug in or pause it."))
    }

    func testMessageWithoutAnEstimateStaysGeneral() {
        let warning = BatteryWarning.make(level: 50, lowPowerMode: false, wallpaperTitle: "X", percentPerHour: nil, timeLeft: nil)
        XCTAssertTrue(warning.message.hasPrefix("Playing the wallpaper makes your Mac run down faster."))
        XCTAssertFalse(warning.message.contains("macOS expects"))
    }
}
