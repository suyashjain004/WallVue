import AppKit
import UniformTypeIdentifiers
import WallVueCore

/// A plain-text report of what WallVue is doing on this Mac, for when
/// something doesn't work: the app and macOS versions, how the app was
/// opened, displays, settings, the library, the engine's state and the
/// recent log. It holds no video or picture, and nothing leaves the Mac
/// unless the person sends the file to someone.
@MainActor
enum Diagnostics {
    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    static var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }

    static var hardwareModel: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return String(cString: model)
    }

    static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    static var macOSVersion: String {
        ProcessInfo.processInfo.operatingSystemVersionString
    }

    /// macOS runs a downloaded app from a hidden read-only copy until it has
    /// been moved out of the folder it was downloaded to.
    static var isTranslocated: Bool {
        Bundle.main.bundlePath.contains("/AppTranslocation/")
    }

    /// The quarantine mark macOS puts on downloaded files, if still present.
    static var quarantine: String? {
        let path = Bundle.main.bundlePath
        let size = getxattr(path, "com.apple.quarantine", nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size + 1)
        guard getxattr(path, "com.apple.quarantine", &buffer, size, 0, 0) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// One line written to the log at every launch.
    static var launchSummary: String {
        var parts = [
            "\(AppInfo.name) \(appVersion) (build \(buildNumber))",
            "macOS \(macOSVersion)",
            "\(hardwareModel) \(architecture)",
            "from \(Bundle.main.bundlePath)",
        ]
        if isTranslocated { parts.append("TRANSLOCATED") }
        if quarantine != nil { parts.append("quarantined") }
        return "Launch: " + parts.joined(separator: " · ")
    }

    static func report(for model: AppModel) -> String {
        var lines: [String] = []
        func section(_ title: String) {
            lines.append("")
            lines.append("== \(title) ==")
        }

        let created = ISO8601DateFormatter().string(from: Date())
        lines.append("WallVue diagnostics, created \(created)")
        lines.append("Nothing in this file is sent anywhere unless you send it.")

        section("App")
        lines.append("Version \(appVersion) (build \(buildNumber)), \(architecture)")
        lines.append("Running from: \(Bundle.main.bundlePath)")
        lines.append("Translocated: \(isTranslocated ? "yes (move WallVue to Applications and open it from there)" : "no")")
        lines.append("Quarantine: \(quarantine ?? "none")")
        lines.append("Open windows: \(NSApp.windows.filter(\.isVisible).count) · background mode: \(model.isInBackground)")

        section("Mac")
        lines.append("macOS \(macOSVersion) · \(hardwareModel)")
        lines.append("Memory: \(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) GB · processors: \(ProcessInfo.processInfo.activeProcessorCount)")
        lines.append("Thermal state: \(ProcessInfo.processInfo.thermalState.rawValue) · Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled)")
        for screen in NSScreen.screens {
            lines.append("Screen: \(screen.localizedName) \(Int(screen.frame.width))×\(Int(screen.frame.height)) @\(screen.backingScaleFactor)x \(screen.maximumFramesPerSecond) Hz")
        }

        section("Playback")
        lines += model.engine.diagnostics()

        section("Settings")
        let defaults = UserDefaults.standard
        for key in SettingsDefaults.values.keys.sorted() {
            lines.append("\(key) = \(defaults.object(forKey: key).map { "\($0)" } ?? "nil")")
        }
        if let override = defaults.string(forKey: SettingsKey.catalogueURL) {
            lines.append("catalogueURL = \(override)")
        }

        section("Library (\(model.library.wallpapers.count))")
        for wallpaper in model.library.wallpapers {
            var info = "\(wallpaper.fileName) · \(wallpaper.kind.rawValue) · \(wallpaper.origin.rawValue)"
            info += " · \(wallpaper.width)×\(wallpaper.height) · \(wallpaper.sizeLabel)"
            if wallpaper.kind == .video { info += " · \(wallpaper.durationLabel) at \(Int(wallpaper.frameRate)) fps" }
            info += " · on disk: \(wallpaper.isOnDisk)"
            if let id = wallpaper.catalogueID { info += " · catalogue \(id)" }
            lines.append(info)
        }

        section("Catalogue")
        lines.append("Entries: \(model.catalogue.entries.count) · last refresh: \(model.catalogue.lastRefresh.map { ISO8601DateFormatter().string(from: $0) } ?? "never") · last refresh failed: \(model.catalogue.refreshFailed)")
        lines.append("Downloading now: \(model.catalogue.progress.keys.sorted().joined(separator: ", ").ifEmpty("nothing"))")

        section("Folders")
        lines.append("Library: \(AppPaths.support.path)")
        lines.append("Wallpaper files: \(Format.bytes(AppPaths.size(of: AppPaths.media)))")
        lines.append("Log: \(Log.fileURL.path)")

        let log = Log.recentLines(limit: 400)
        section("Recent log (\(log.count) lines)")
        lines += log

        return lines.joined(separator: "\n") + "\n"
    }

    /// Asks where to save the report, writes it, and shows it in Finder.
    static func export(for model: AppModel) {
        Log.info(.app, "Exporting diagnostics")
        let text = report(for: model)
        let panel = NSSavePanel()
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HH.mm"
        panel.nameFieldStringValue = "WallVue Diagnostics \(stamp.string(from: Date())).txt"
        panel.allowedContentTypes = [.plainText]
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        panel.message = "The report lists your settings, displays and wallpapers, and WallVue's recent log."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            Log.error(.app, "Couldn't save diagnostics: \(Log.describe(error))")
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    static func showLogInFinder() {
        let url = Log.fileURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }
}

private extension String {
    func ifEmpty(_ replacement: String) -> String { isEmpty ? replacement : self }
}
