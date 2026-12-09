import AppKit
import AVFoundation
import CoreImage
import WallVueCore

extension NSScreen {
    /// A stable identifier for this physical display (survives reboots and
    /// re-plugging, unlike the numeric display ID).
    var displayKey: String {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue(),
              let string = CFUUIDCreateString(nil, uuid)
        else { return localizedName }
        return string as String
    }
}

/// One looping video: a queue player, its looper and the layer that shows it.
@MainActor
final class VideoSurface {
    let player = AVQueuePlayer()
    let layer: AVPlayerLayer
    private(set) var looper: AVPlayerLooper?
    let url: URL
    let createdAt = Date()

    init(url: URL) {
        self.url = url
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false
        // A wallpaper must never keep the display awake.
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.allowsExternalPlayback = false
        looper = AVPlayerLooper(player: player, templateItem: item)
        layer = AVPlayerLayer(player: player)
    }

    /// What AVFoundation says about this surface, for the log.
    var stateDescription: String {
        var parts = [
            "player=\(Self.name(player.status))",
            "rate=\(player.rate)",
            "ready=\(layer.isReadyForDisplay)",
            "items=\(player.items().count)",
        ]
        if let item = player.currentItem {
            parts.append("item=\(Self.name(item.status))")
            if let error = item.error { parts.append("itemError=\(Log.describe(error))") }
            if let last = item.errorLog()?.events.last {
                parts.append("errorLog=\(last.errorDomain) \(last.errorStatusCode) \(last.errorComment ?? "")")
            }
        }
        if let error = player.error { parts.append("playerError=\(Log.describe(error))") }
        if let looper {
            parts.append("looper=\(looper.status == .failed ? "failed" : looper.status == .ready ? "ready" : "unknown")")
            if let error = looper.error { parts.append("looperError=\(Log.describe(error))") }
        }
        return parts.joined(separator: " ")
    }

    private static func name(_ status: AVPlayer.Status) -> String {
        switch status {
        case .readyToPlay: return "ready"
        case .failed: return "failed"
        default: return "unknown"
        }
    }

    private static func name(_ status: AVPlayerItem.Status) -> String {
        switch status {
        case .readyToPlay: return "ready"
        case .failed: return "failed"
        default: return "unknown"
        }
    }

    func tearDown() {
        player.pause()
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
        layer.player = nil
        layer.removeFromSuperlayer()
    }
}

/// A borderless window pinned just above the system wallpaper and below the
/// desktop icons, on one display, showing one video.
@MainActor
final class DesktopWindowController {
    let displayKey: String
    private(set) var wallpaperID: UUID?
    /// Called when the desktop on this display becomes covered or uncovered.
    var onVisibilityChange: (() -> Void)?

    private let window: NSWindow
    private let rootLayer = CALayer()
    /// Sits above the video: darkens it and blurs what is behind it, so
    /// desktop icons and widgets stay readable over a busy wallpaper.
    private let dimLayer = CALayer()
    private var appliedDim = -1.0
    private var appliedBlur = -1.0
    private var surface: VideoSurface?
    private var readyObservation: NSKeyValueObservation?
    private var occlusionObserver: NSObjectProtocol?
    private var lastLoggedVisible: Bool?
    private var stallCheck: Task<Void, Never>?
    private var lastPlaying: Bool?

    /// False when other windows completely cover this display's desktop.
    var isDesktopVisible: Bool { window.occlusionState.contains(.visible) }

    init(screen: NSScreen) {
        displayKey = screen.displayKey
        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        window.ignoresMouseEvents = true
        window.isOpaque = true
        window.hasShadow = false
        window.backgroundColor = .black
        window.animationBehavior = .none
        window.isExcludedFromWindowsMenu = true

        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        rootLayer.backgroundColor = NSColor.black.cgColor
        view.layer = rootLayer
        view.wantsLayer = true
        view.layerUsesCoreImageFilters = true
        window.contentView = view

        dimLayer.frame = rootLayer.bounds
        dimLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        dimLayer.zPosition = 10
        dimLayer.backgroundColor = NSColor.clear.cgColor
        rootLayer.addSublayer(dimLayer)

        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let visible = self.isDesktopVisible
                if visible != self.lastLoggedVisible {
                    self.lastLoggedVisible = visible
                    Log.info(.playback, "Desktop \(visible ? "visible" : "covered") on \(self.displayKey.prefix(8))")
                }
                self.onVisibilityChange?()
            }
        }
        Log.info(.playback, "Desktop window for \(screen.localizedName) \(Int(screen.frame.width))×\(Int(screen.frame.height)) at level \(window.level.rawValue)")
    }

    /// For diagnostics: what this display's window and video are doing.
    var diagnosticsLine: String {
        var parts = [
            "window: onScreen=\(window.isVisible) occlusionVisible=\(isDesktopVisible) level=\(window.level.rawValue) frame=\(Int(window.frame.width))×\(Int(window.frame.height))",
        ]
        if let surface {
            parts.append("video: \(surface.url.lastPathComponent) \(surface.stateDescription)")
        } else {
            parts.append("video: none")
        }
        return parts.joined(separator: " · ")
    }

    func update(screen: NSScreen) {
        if window.frame != screen.frame {
            window.setFrame(screen.frame, display: true)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.contentsScale = screen.backingScaleFactor
        surface?.layer.frame = rootLayer.bounds
        dimLayer.frame = rootLayer.bounds
        CATransaction.commit()
    }

    /// Switches to `url`, cross-fading from whatever was showing. No-op when
    /// the same wallpaper is already up.
    func show(wallpaperID id: UUID, url: URL) {
        if wallpaperID == id, surface != nil { return }
        wallpaperID = id

        let previous = surface
        let exists = FileManager.default.fileExists(atPath: url.path)
        Log.info(.playback, "Showing \(url.lastPathComponent) on \(displayKey.prefix(8))\(exists ? "" : " — FILE MISSING")")
        let next = VideoSurface(url: url)
        next.layer.frame = rootLayer.bounds
        next.layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        next.layer.opacity = 0
        rootLayer.addSublayer(next.layer)
        surface = next

        // Fade in only once the first frame is decoded, so there is never a
        // black flash between wallpapers.
        readyObservation = next.layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            Task { @MainActor in
                guard let self, self.surface === next else { return }
                self.readyObservation = nil
                self.stallCheck?.cancel()
                Log.info(.playback, String(format: "First frame of %@ after %.2f s", next.url.lastPathComponent, Date().timeIntervalSince(next.createdAt)))
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.6)
                CATransaction.setCompletionBlock {
                    Task { @MainActor in previous?.tearDown() }
                }
                next.layer.opacity = 1
                CATransaction.commit()
            }
        }

        window.orderFront(nil)

        // If nothing shows up, say why in the log.
        stallCheck?.cancel()
        stallCheck = Task { [weak self, weak next] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self, let next, self.surface === next, !next.layer.isReadyForDisplay else { return }
            Log.error(.playback, "No frame of \(next.url.lastPathComponent) after 10 s: \(next.stateDescription)")
        }
    }

    func apply(
        playing: Bool, rate: Float, muted: Bool, volume: Float,
        scaling: ScalingMode, dim: Double, blur: Double
    ) {
        if dim != appliedDim || blur != appliedBlur {
            appliedDim = dim
            appliedBlur = blur
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dimLayer.backgroundColor = NSColor.black.withAlphaComponent(dim).cgColor
            if blur > 0.01, let filter = CIFilter(name: "CIGaussianBlur") {
                filter.setValue(blur * 40, forKey: kCIInputRadiusKey)
                dimLayer.backgroundFilters = [filter]
            } else {
                dimLayer.backgroundFilters = []
            }
            CATransaction.commit()
        }
        guard let surface else { return }
        switch scaling {
        case .fill: surface.layer.videoGravity = .resizeAspectFill
        case .fit: surface.layer.videoGravity = .resizeAspect
        case .stretch: surface.layer.videoGravity = .resize
        }
        surface.player.isMuted = muted
        surface.player.volume = volume
        if playing != lastPlaying {
            lastPlaying = playing
            Log.info(.playback, "\(playing ? "Playing" : "Paused") on \(displayKey.prefix(8))")
        }
        if playing {
            if surface.player.rate != rate { surface.player.rate = rate }
        } else if surface.player.rate != 0 {
            surface.player.pause()
        }
    }

    func close() {
        stallCheck?.cancel()
        Log.info(.playback, "Desktop window closed on \(displayKey.prefix(8))")
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = nil
        readyObservation = nil
        surface?.tearDown()
        surface = nil
        wallpaperID = nil
        window.orderOut(nil)
        window.close()
    }
}
