import Foundation
import os

/// WallVue's log: a plain text file at `~/Library/Logs/WallVue/WallVue.log`
/// that a person can open, attach to an issue or include in a diagnostics
/// report, plus the same lines in the system log (Console.app, subsystem
/// `io.github.wallvue`). It records what the app did and what went wrong,
/// never the contents of anyone's files.
public enum Log {
    public enum Area: String, Sendable {
        case app, playback, lockScreen = "lock-screen", catalogue, library, system
    }

    public enum Level: String, Sendable {
        case info = "INFO", warning = "WARN", error = "ERROR"
    }

    /// The live log file. When it passes `maximumBytes` it becomes
    /// `WallVue.previous.log` and a new one starts.
    public static var fileURL: URL { writer.fileURL }
    public static var previousFileURL: URL { writer.previousURL }
    public static let maximumBytes = 1_000_000

    public static func info(_ area: Area, _ message: String) { write(.info, area, message) }
    public static func warning(_ area: Area, _ message: String) { write(.warning, area, message) }
    public static func error(_ area: Area, _ message: String) { write(.error, area, message) }

    public static func write(_ level: Level, _ area: Area, _ message: String) {
        let logger = Logger(subsystem: AppInfo.bundleID, category: area.rawValue)
        switch level {
        case .info: logger.info("\(message, privacy: .public)")
        case .warning: logger.warning("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        }
        writer.append(line(level, area, message, at: Date()))
    }

    /// An error with its domain and code, and the underlying one if any, so
    /// a log line says more than "the operation couldn't be completed".
    public static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var text = "\(ns.localizedDescription) [\(ns.domain) \(ns.code)]"
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += " ← \(underlying.localizedDescription) [\(underlying.domain) \(underlying.code)]"
        }
        return text
    }

    /// The last `limit` lines, oldest first, from the previous file and the
    /// current one. Waits for lines still being written.
    public static func recentLines(limit: Int = 400) -> [String] {
        writer.recentLines(limit: limit)
    }

    static func line(_ level: Level, _ area: Area, _ message: String, at date: Date) -> String {
        let flat = message.replacingOccurrences(of: "\n", with: " ⏎ ")
        return "\(timestamp.string(from: date)) \(level.rawValue.padding(toLength: 5, withPad: " ", startingAt: 0)) [\(area.rawValue)] \(flat)"
    }

    private static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS ZZZZZ"
        return formatter
    }()

    /// Unit tests write to a temporary folder, so they never fill a real log.
    private static let writer: LogWriter = {
        let testing = NSClassFromString("XCTestCase") != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let folder = testing
            ? FileManager.default.temporaryDirectory.appendingPathComponent("WallVueTestLogs", isDirectory: true)
            : FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Logs/\(AppInfo.name)", isDirectory: true)
        return LogWriter(folder: folder)
    }()
}

/// Appends lines to the log file on a background queue, rotating it when
/// it grows past the limit. Writing never throws: a log that can't be
/// written must not break the app.
final class LogWriter: @unchecked Sendable {
    let fileURL: URL
    let previousURL: URL
    private let queue = DispatchQueue(label: "io.github.wallvue.log", qos: .utility)
    private let limit: Int

    init(folder: URL, limit: Int = Log.maximumBytes) {
        fileURL = folder.appendingPathComponent("\(AppInfo.name).log")
        previousURL = folder.appendingPathComponent("\(AppInfo.name).previous.log")
        self.limit = limit
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func append(_ line: String) {
        queue.async { [self] in
            let data = Data((line + "\n").utf8)
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber,
               size.intValue + data.count > limit {
                try? fm.removeItem(at: previousURL)
                try? fm.moveItem(at: fileURL, to: previousURL)
            }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    func recentLines(limit: Int) -> [String] {
        queue.sync {
            var lines: [String] = []
            for url in [previousURL, fileURL] {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                lines += text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            }
            return Array(lines.suffix(limit))
        }
    }
}
