import Foundation

/// A rough estimate of how much battery a video wallpaper uses, for the
/// warning shown when someone plays one while the Mac is on battery.
///
/// The cost has two parts: a fixed one for keeping a full-screen video
/// layer updating on screen, and one that grows with the number of pixels
/// decoded per second. Measured on a 14-inch MacBook Pro (M3 Max, macOS 27,
/// 120 Hz display) from the battery's own power readings: playing a 1080p
/// 60 fps wallpaper drew roughly 1.5 to 3 W more than the same wallpaper
/// paused. Readings move with everything else the Mac is doing, so these
/// constants sit in the middle of that range, and the warning says "about".
public enum BatteryImpact {
    /// Watts for showing any video wallpaper at all.
    public static let baseWatts = 1.0
    /// Extra watts for decoding 3840×2160 at 30 frames a second.
    public static let wattsPer4K30 = 1.0

    /// Estimated extra power draw, in watts, for a video of this size and
    /// frame rate. Unknown sizes or rates count as 4K at 30 fps.
    public static func extraWatts(width: Int, height: Int, frameRate: Double) -> Double {
        let pixels = width > 0 && height > 0 ? Double(width * height) : 3840 * 2160
        let rate = frameRate > 0 ? min(frameRate, 120) : 30
        let load = (pixels * rate) / (3840 * 2160 * 30)
        return baseWatts + wattsPer4K30 * load
    }

    /// Percentage of a full battery used per hour, rounded up to a whole
    /// number and at least 1. Nil when the battery size is unknown.
    public static func percentPerHour(extraWatts: Double, batteryWattHours: Double?) -> Int? {
        guard let capacity = batteryWattHours, capacity > 1, extraWatts > 0 else { return nil }
        return max(1, Int((extraWatts / capacity * 100).rounded(.up)))
    }

    /// "2 h 05 min", for macOS's own estimate of time left.
    public static func timeLeftLabel(seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 60 else { return nil }
        let minutes = Int(seconds / 60)
        return minutes >= 60 ? String(format: "%d h %02d min", minutes / 60, minutes % 60) : "\(minutes) min"
    }
}

/// The words of the question asked before playing on battery.
public struct BatteryWarning: Equatable, Sendable {
    public let title: String
    public let message: String

    /// - Parameters:
    ///   - level: battery charge in percent, if known.
    ///   - percentPerHour: estimated battery use of the wallpaper, if known.
    ///   - timeLeft: macOS's estimate of time left, already formatted.
    public static func make(
        level: Int?, lowPowerMode: Bool, wallpaperTitle: String?, percentPerHour: Int?, timeLeft: String?
    ) -> BatteryWarning {
        let title: String
        if let level, level <= 20 {
            title = "Your battery is low (\(level)%)"
        } else if lowPowerMode {
            title = "Low Power Mode is on"
        } else if let level {
            title = "Your Mac is on battery (\(level)%)"
        } else {
            title = "Your Mac is on battery"
        }

        var message: String
        if let percentPerHour {
            let name = wallpaperTitle.map { "“\($0)”" } ?? "the wallpaper"
            message = "Playing \(name) uses about \(percentPerHour)% of your battery an hour, so your Mac will run down faster."
        } else {
            message = "Playing the wallpaper makes your Mac run down faster."
        }
        if let timeLeft {
            message += " macOS expects about \(timeLeft) left right now."
        }
        message += "\n\nIf you play it, it keeps playing until you plug in or pause it."
        return BatteryWarning(title: title, message: message)
    }
}
