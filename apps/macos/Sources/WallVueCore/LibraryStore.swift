import Foundation
import ImageIO
import Observation

/// The user's collection of wallpapers. Files are copied into the app's own
/// folder on import, so the library keeps working if the original is moved.
@MainActor
@Observable
public final class LibraryStore {
    public private(set) var wallpapers: [Wallpaper] = []
    /// Number of files currently being imported (drives the progress UI).
    public private(set) var importsInProgress = 0
    /// Last user-facing import problem; the UI shows and clears it.
    public var lastError: String?

    private let fileURL: URL

    public static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    public static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "tiff", "tif"]
    /// MacWall's limit; keeps a careless drop of a whole folder manageable.
    public static let maxImportBatch = 10

    public init(fileURL: URL = AppPaths.libraryFile) {
        self.fileURL = fileURL
        AppPaths.ensureDirectories()
        load()
    }

    public var videos: [Wallpaper] { wallpapers.filter { $0.kind == .video } }
    public var stills: [Wallpaper] { wallpapers.filter { $0.kind == .still } }
    public var favorites: [Wallpaper] { wallpapers.filter(\.isFavorite) }
    /// Wallpapers that came from the catalogue.
    public var downloaded: [Wallpaper] { wallpapers.filter { $0.origin == .catalogue } }

    public func wallpaper(catalogueID: String) -> Wallpaper? {
        wallpapers.first { $0.catalogueID == catalogueID }
    }

    public func wallpaper(id: UUID?) -> Wallpaper? {
        guard let id else { return nil }
        return wallpapers.first { $0.id == id }
    }

    /// Other wallpapers that resemble `wallpaper`: same category first.
    public func similar(to wallpaper: Wallpaper, limit: Int = 14) -> [Wallpaper] {
        let others = wallpapers.filter { $0.id != wallpaper.id && $0.kind == wallpaper.kind }
        let same = others.filter { $0.category == wallpaper.category }
        let rest = others.filter { $0.category != wallpaper.category }
        return Array((same + rest).prefix(limit))
    }

    // MARK: Importing

    /// Imports supported videos and images. Returns the new wallpapers;
    /// skipped or broken files are reported through `lastError`.
    @discardableResult
    public func importFiles(_ urls: [URL]) async -> [Wallpaper] {
        let supported = urls.filter {
            let ext = $0.pathExtension.lowercased()
            return Self.videoExtensions.contains(ext) || Self.imageExtensions.contains(ext)
        }
        if supported.isEmpty, !urls.isEmpty {
            lastError = "Only MP4, MOV and M4V videos, or JPEG, PNG and HEIC images, can be added."
            return []
        }
        let batch = Array(supported.prefix(Self.maxImportBatch))
        var failures: [String] = []
        if supported.count > batch.count {
            failures.append("Only the first \(Self.maxImportBatch) files were added. Add the rest in another batch.")
        }

        importsInProgress += batch.count
        var added: [Wallpaper] = []
        for url in batch {
            do {
                let wallpaper = try await importOne(url)
                wallpapers.insert(wallpaper, at: 0)
                added.append(wallpaper)
                save()
            } catch {
                failures.append(error.localizedDescription)
            }
            importsInProgress -= 1
        }
        for wallpaper in added {
            Log.info(.library, "Imported \(wallpaper.kind.rawValue) \(wallpaper.width)×\(wallpaper.height), \(wallpaper.sizeLabel)")
        }
        if !failures.isEmpty {
            lastError = failures.joined(separator: "\n")
            Log.warning(.library, "Import problems: \(failures.joined(separator: " | "))")
        }
        return added
    }

    private func importOne(_ source: URL) async throws -> Wallpaper {
        let ext = source.pathExtension.lowercased()
        let isVideo = Self.videoExtensions.contains(ext)
        let id = UUID()
        let fileName = "\(id.uuidString).\(ext)"
        let destination = AppPaths.media.appendingPathComponent(fileName)

        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        var wallpaper: Wallpaper
        if isVideo {
            let info = try await MediaTools.inspect(source)
            try FileManager.default.copyItem(at: source, to: destination)
            wallpaper = Wallpaper(
                id: id, title: Self.prettyTitle(from: source), fileName: fileName, kind: .video,
                width: info.width, height: info.height, duration: info.duration,
                frameRate: info.frameRate, hasAudio: info.hasAudio
            )
            // A missing thumbnail is cosmetic; never fail the import over it.
            let previewTime = min(1.0, info.duration / 2)
            if let image = try? await MediaTools.frame(of: destination, at: previewTime, maxDimension: 960) {
                try? MediaTools.writeJPEG(image, to: wallpaper.thumbnailURL, quality: 0.82)
            }
        } else {
            let size = try MediaTools.imageSize(of: source)
            try FileManager.default.copyItem(at: source, to: destination)
            wallpaper = Wallpaper(
                id: id, title: Self.prettyTitle(from: source), fileName: fileName, kind: .still,
                width: size.width, height: size.height
            )
            if let image = MediaTools.imageThumbnail(of: destination, maxDimension: 960) {
                try? MediaTools.writeJPEG(image, to: wallpaper.thumbnailURL, quality: 0.82)
            }
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
        wallpaper.fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        return wallpaper
    }

    // MARK: Catalogue downloads

    /// Moves a file downloaded from the catalogue into the library, keeping
    /// the entry's title, category, licence and credit.
    public func addDownloaded(_ entry: CatalogueEntry, file: URL, thumbnail: URL?) async throws -> Wallpaper {
        var ext = file.pathExtension.lowercased()
        let known = entry.kind == .video ? Self.videoExtensions : Self.imageExtensions
        if !known.contains(ext) { ext = entry.kind == .video ? "mp4" : "jpg" }
        let id = UUID()
        let fileName = "\(id.uuidString).\(ext)"
        let destination = AppPaths.media.appendingPathComponent(fileName)
        try FileManager.default.moveItem(at: file, to: destination)

        var wallpaper: Wallpaper
        do {
            if entry.kind == .video {
                let info = try await MediaTools.inspect(destination)
                wallpaper = Wallpaper(
                    id: id, title: entry.title, fileName: fileName, kind: .video, origin: .catalogue,
                    category: entry.category, width: info.width, height: info.height, duration: info.duration,
                    frameRate: info.frameRate, hasAudio: info.hasAudio
                )
            } else {
                let size = try MediaTools.imageSize(of: destination)
                wallpaper = Wallpaper(
                    id: id, title: entry.title, fileName: fileName, kind: .still, origin: .catalogue,
                    category: entry.category, width: size.width, height: size.height
                )
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        wallpaper.catalogueID = entry.id
        wallpaper.license = entry.license
        wallpaper.credit = entry.credit
        wallpaper.sourceURL = entry.source

        // Prefer the catalogue's own thumbnail; fall back to a frame.
        if let thumbnail, (try? FileManager.default.copyItem(at: thumbnail, to: wallpaper.thumbnailURL)) != nil {
            // copied
        } else if entry.kind == .video,
                  let image = try? await MediaTools.frame(of: destination, at: min(1.0, wallpaper.duration / 2), maxDimension: 960) {
            try? MediaTools.writeJPEG(image, to: wallpaper.thumbnailURL, quality: 0.82)
        } else if let image = MediaTools.imageThumbnail(of: destination, maxDimension: 960) {
            try? MediaTools.writeJPEG(image, to: wallpaper.thumbnailURL, quality: 0.82)
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
        wallpaper.fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? entry.size
        wallpapers.insert(wallpaper, at: 0)
        save()
        return wallpaper
    }

    // MARK: Loops

    /// Adds a seamlessly looping copy of a video wallpaper to the library.
    /// The original is left as it is. Problems are reported through
    /// `lastError`.
    @discardableResult
    public func addLoop(of wallpaper: Wallpaper, plan: LoopPlan) async -> Wallpaper? {
        guard wallpaper.kind == .video else { return nil }
        let id = UUID()
        let fileName = "\(id.uuidString).mov"
        let destination = AppPaths.media.appendingPathComponent(fileName)
        let partial = AppPaths.media.appendingPathComponent("\(id.uuidString).partial.mov")

        importsInProgress += 1
        defer { importsInProgress -= 1 }
        do {
            try await LoopMaker.makeLoop(from: wallpaper.fileURL, to: partial, plan: plan)
            try FileManager.default.moveItem(at: partial, to: destination)
            let info = try await MediaTools.inspect(destination)
            var loop = Wallpaper(
                id: id, title: "\(wallpaper.title) Loop", fileName: fileName, kind: .video,
                category: wallpaper.category,
                width: info.width, height: info.height, duration: info.duration,
                frameRate: info.frameRate, hasAudio: info.hasAudio
            )
            let previewTime = min(1.0, info.duration / 2)
            if let image = try? await MediaTools.frame(of: destination, at: previewTime, maxDimension: 960) {
                try? MediaTools.writeJPEG(image, to: loop.thumbnailURL, quality: 0.82)
            }
            let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
            loop.fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            wallpapers.insert(loop, at: 0)
            save()
            return loop
        } catch {
            try? FileManager.default.removeItem(at: partial)
            try? FileManager.default.removeItem(at: destination)
            lastError = "Couldn't make a loop from “\(wallpaper.title)”. \(error.localizedDescription)"
            Log.error(.library, "Loop maker failed: \(Log.describe(error))")
            return nil
        }
    }

    static func prettyTitle(from url: URL) -> String {
        let raw = url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        let collapsed = raw.split(separator: " ").joined(separator: " ")
        return collapsed.isEmpty ? "Untitled" : collapsed
    }

    // MARK: Editing

    public func toggleFavorite(_ wallpaper: Wallpaper) {
        update(wallpaper.id) { $0.isFavorite.toggle() }
    }

    public func rename(_ wallpaper: Wallpaper, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update(wallpaper.id) { $0.title = trimmed }
    }

    public func setCategory(_ category: String, for wallpaper: Wallpaper) {
        update(wallpaper.id) { $0.category = category }
    }

    public func markPlayed(_ id: UUID) {
        update(id) {
            $0.playCount += 1
            $0.lastPlayed = Date()
        }
    }

    /// Removes the wallpaper and the files the app created for it.
    public func remove(_ wallpaper: Wallpaper) {
        wallpapers.removeAll { $0.id == wallpaper.id }
        var files = [wallpaper.fileURL, wallpaper.thumbnailURL]
        if wallpaper.kind == .video { files.append(wallpaper.stillURL) }
        for url in files { try? FileManager.default.removeItem(at: url) }
        save()
    }

    /// Removes every wallpaper and every file the app created for them.
    public func removeAll() {
        for wallpaper in wallpapers { remove(wallpaper) }
    }

    private func update(_ id: UUID, _ change: (inout Wallpaper) -> Void) {
        guard let index = wallpapers.firstIndex(where: { $0.id == id }) else { return }
        change(&wallpapers[index])
        save()
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        wallpapers = (try? decoder.decode([Wallpaper].self, from: data)) ?? []
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(wallpapers) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
