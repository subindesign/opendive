import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// App-side capture settings: `--exclude-app <bundle id>` or `OPENDIVE_EXCLUDE_APP`.
enum CaptureConfig {
    /// Bundle id of an app to leave out of every frame (e.g. a password manager).
    static var excludeApp: String? = AppEnv.value("OPENDIVE_EXCLUDE_APP")
    /// Longest edge of a streamed frame in pixels (the brain's `max_edge`).
    static var maxEdge: Int = Int(AppEnv.value("OPENDIVE_CAPTURE_MAX_EDGE") ?? "") ?? 1280
    /// Frames per second asked of ScreenCaptureKit (the brain wants ≥ 2).
    static var fps: Double = Double(AppEnv.value("OPENDIVE_CAPTURE_FPS") ?? "") ?? 2.0
    /// Mean 64×64-thumbnail difference (0–255) a frame needs to be sent.
    static var threshold: Double = 1.5
    /// JPEG quality.
    static var quality: Double = 0.7
}

/// The 13-byte binary frame header the brain expects: `>BdI` (kind, ts, seq).
func frameHeader(kind: UInt8, ts: Double, seq: UInt32) -> Data {
    var data = Data(capacity: 13)
    data.append(kind)
    var time = ts.bitPattern.bigEndian
    withUnsafeBytes(of: &time) { data.append(contentsOf: $0) }
    var number = seq.bigEndian
    withUnsafeBytes(of: &number) { data.append(contentsOf: $0) }
    return data
}

/// P4: streams the display (ScreenCaptureKit) to the brain. Frames are scaled
/// to `CaptureConfig.maxEdge`, change-gated on a 64×64 greyscale thumbnail
/// (the same mean-difference gate as the brain's `capture.changed`) and
/// JPEG-encoded; each kept frame is handed to `onFrame`, which sends
/// `media.frame.meta` + one binary frame (kind 1).
final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    /// UserDefaults key for the private-mode target app (bundle id, empty = off).
    static let privateAppKey = "opendive.privateApp"
    /// (jpeg, width, height, capturedAt) for every frame that passed the gate.
    var onFrame: ((Data, Int, Int, Double) -> Void)?
    /// A capture failure, on the main queue.
    var onError: ((String) -> Void)?
    /// The private app's window union in frame pixels `[x0, y0, x1, y1]` (the
    /// same grid as the streamed JPEG); nil when private mode is off or the
    /// app has no on-screen windows. Written on the capture path, read safely.
    var privacyBox: [Int]? {
        get {
            boxLock.lock()
            defer { boxLock.unlock() }
            return storedPrivacyBox
        }
        set {
            boxLock.lock()
            defer { boxLock.unlock() }
            storedPrivacyBox = newValue
        }
    }

    private let queue = DispatchQueue(label: "ai.opendive.screenstream")
    private let context = CIContext()
    private let boxLock = NSLock()
    private var storedPrivacyBox: [Int]?
    private var stream: SCStream?
    private var display: SCDisplay?
    private var maskPIDs: [pid_t] = []
    private var running = false
    private var previous: [UInt8] = []

    func start() {
        queue.async { [weak self] in
            guard let self, !self.running else { return }
            self.running = true
            self.previous = []
            Task { await self.begin() }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.running = false
            self.previous = []
            self.privacyBox = nil
            self.display = nil
            self.maskPIDs = []
            guard let stream = self.stream else { return }
            self.stream = nil
            Task { try? await stream.stopCapture() }
        }
    }

    /// Send the next sampled frame even if the screen is unchanged — a new
    /// session must not wait for the screen to change before its first frame.
    func refresh() {
        queue.async { [weak self] in self?.previous = [] }
    }

    private func begin() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true)
            guard running else { return }
            guard let display = ScreenStreamer.targetDisplay(in: content.displays) else {
                throw StreamError.noDisplay
            }
            let filter: SCContentFilter
            let privateApp = ScreenStreamer.privateAppBundleID()
            if privateApp.isEmpty {
                privacyBox = nil
                filter = ScreenStreamer.filter(for: display, in: content)
            } else {
                // Private mode: capture only this app's windows and record the
                // box around them for the brain's lit-outside guard.
                let windows = ScreenStreamer.privateWindows(for: privateApp, in: content)
                guard !windows.isEmpty else {
                    throw StreamError.noPrivateWindows(privateApp)
                }
                privacyBox = ScreenStreamer.box(windows: windows, display: display)
                AppLog.log(
                    "stream: private mode \(privateApp) — \(windows.count) window(s), box "
                        + (privacyBox.map { "\($0)" } ?? "none"))
                filter = SCContentFilter(display: display, including: windows)
            }
            let configuration = ScreenStreamer.configuration(for: display)
            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            // The mask needs the display and the on-screen apps BEFORE the
            // first frame can arrive: setting them after startCapture let an
            // early frame go out unmasked.
            self.display = display
            self.maskPIDs = ScreenStreamer.onScreenPIDs(
                applications: content.applications.map(\.processID),
                windows: content.windows.compactMap { $0.owningApplication?.processID },
                excluding: ProcessInfo.processInfo.processIdentifier)
            try await stream.startCapture()
            guard running else {
                try? await stream.stopCapture()
                self.display = nil
                self.maskPIDs = []
                return
            }
            self.stream = stream
        } catch {
            running = false
            display = nil
            maskPIDs = []
            privacyBox = nil
            DispatchQueue.main.async { [onError] in
                onError?("screen stream: \(error.localizedDescription)")
            }
        }
    }

    // MARK: frames

    func stream(
        _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, running, sampleBuffer.isValid else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
            let raw = attachments.first?[SCStreamFrameInfo.status] as? Int,
            let status = SCFrameStatus(rawValue: raw), status != .complete
        {
            return  // idle/blank/started frames are not a picture yet
        }
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        guard let cgImage = context.createCGImage(image, from: image.extent) else { return }
        // Password fields (AXSecureTextField) are painted black before the
        // frame is gated or sent: no model ever sees what was typed in them.
        // The mask covers every on-screen app, not only the frontmost one,
        // and a frame is DROPPED when it cannot be computed (no display, no
        // Accessibility tree, or the mask image failed) — never sent raw.
        guard let display else { return }
        let onScreen = ScreenStreamer.onScreenPIDs()
        let allPIDs = Array(Set(maskPIDs + onScreen))
        guard let rects = SecureFieldMask.secureRects(
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            appPIDs: allPIDs),
            let masked = SecureFieldMask.mask(cgImage, rects: rects, display: display)
        else {
            return
        }
        let thumb = ScreenStreamer.thumbnail(masked)
        if !previous.isEmpty,
            ScreenStreamer.difference(previous, thumb) < CaptureConfig.threshold
        {
            return  // static screen: the change gate drops it
        }
        guard let jpeg = ScreenStreamer.jpeg(masked, quality: CaptureConfig.quality) else { return }
        previous = thumb
        onFrame?(jpeg, masked.width, masked.height, Date().timeIntervalSince1970)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in self?.running = false }
        DispatchQueue.main.async { [onError] in
            onError?("screen stream stopped: \(error.localizedDescription)")
        }
    }

    // MARK: display, filter, configuration

    /// Pids that own at least one on-screen window, from
    /// `CGWindowListCopyWindowInfo` rows (the own pid is left out), sorted.
    static func onScreenPIDs(from rows: [[String: Any]], excluding own: pid_t? = nil) -> [pid_t] {
        var seen = Set<pid_t>()
        var out: [pid_t] = []
        for row in rows {
            guard let number = row[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let pid = number.int32Value
            guard pid > 0, pid != own, seen.insert(pid).inserted else { continue }
            out.append(pid)
        }
        return out.sorted()
    }

    /// Union of the apps from ScreenCaptureKit (`applications`, `windows`),
    /// deduped and sorted; the app's own pid is dropped.
    static func onScreenPIDs(
        applications: [pid_t], windows: [pid_t], excluding own: pid_t? = nil
    ) -> [pid_t] {
        var seen = Set<pid_t>()
        var out: [pid_t] = []
        for pid in applications + windows where pid > 0 && pid != own && seen.insert(pid).inserted {
            out.append(pid)
        }
        return out.sorted()
    }

    /// Pids owning an on-screen window right now (main + every Space's
    /// visible apps), read fresh so a newly opened app is masked too.
    static func onScreenPIDs() -> [pid_t] {
        guard let rows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        return onScreenPIDs(from: rows, excluding: ProcessInfo.processInfo.processIdentifier)
    }

    /// The display under the pointer, else the main one, else the first.
    static func targetDisplay(in displays: [SCDisplay]) -> SCDisplay? {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
            as? NSNumber,
            let match = displays.first(where: { $0.displayID == number.uint32Value })
        {
            return match
        }
        return displays.first
    }

    /// The display, minus this app's own windows and `CaptureConfig.excludeApp`.
    static func filter(for display: SCDisplay, in content: SCShareableContent) -> SCContentFilter {
        let own = ProcessInfo.processInfo.processIdentifier
        let excluded = content.applications.filter { application in
            application.processID == own
                || (application.bundleIdentifier == Bundle.main.bundleIdentifier)
                || (CaptureConfig.excludeApp.map { application.bundleIdentifier == $0 } ?? false)
        }
        return SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
    }

    // MARK: private mode

    /// The chosen private-mode app's bundle id, or "" when private mode is off.
    static func privateAppBundleID() -> String {
        (UserDefaults.standard.string(forKey: privateAppKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// On-screen windows owned by `bundleID`.
    static func privateWindows(for bundleID: String, in content: SCShareableContent) -> [SCWindow] {
        content.windows.filter { $0.owningApplication?.bundleIdentifier == bundleID }
    }

    /// The NSScreen behind a ScreenCaptureKit display (for its backing scale).
    static func screen(for display: SCDisplay) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
                .uint32Value == display.displayID
        }
    }

    static func scale(for display: SCDisplay) -> Double {
        Double(screen(for: display)?.backingScaleFactor ?? 1.0)
    }

    /// Union of `windows` frames (Quartz global points, top-left origin)
    /// converted to the streamed frame's pixel grid `[x0, y0, x1, y1]`: local
    /// to `display`'s `CGDisplayBounds` origin, scaled by the same factor as
    /// `pixelSize(for:scale:)`, rounded outwards and clamped to the frame.
    /// nil when the union has no area on the display.
    static func box(
        windows: [SCWindow], display: SCDisplay, scale: Double? = nil
    ) -> [Int]? {
        guard let first = windows.first else { return nil }
        var union = first.frame
        for window in windows.dropFirst() { union = union.union(window.frame) }
        guard !union.isNull, union.minX.isFinite, union.minY.isFinite,
            union.maxX.isFinite, union.maxY.isFinite
        else { return nil }
        let bounds = CGDisplayBounds(display.displayID)
        let size = pixelSize(for: display, scale: scale ?? ScreenStreamer.scale(for: display))
        let sx = Double(size.width) / Double(max(1, display.width))
        let sy = Double(size.height) / Double(max(1, display.height))
        let x0 = Int((Double(union.minX - bounds.minX) * sx).rounded(.down))
        let y0 = Int((Double(union.minY - bounds.minY) * sy).rounded(.down))
        let x1 = Int((Double(union.maxX - bounds.minX) * sx).rounded(.up))
        let y1 = Int((Double(union.maxY - bounds.minY) * sy).rounded(.up))
        let clamped = [
            max(0, min(size.width, x0)), max(0, min(size.height, y0)),
            max(0, min(size.width, x1)), max(0, min(size.height, y1)),
        ]
        guard clamped[2] > clamped[0], clamped[3] > clamped[1] else { return nil }
        return clamped
    }

    /// Recompute the private app's privacy box from ScreenCaptureKit for the
    /// `session.create` that precedes streaming (same display choice as
    /// `begin()`). nil when the app has no on-screen windows on that display.
    static func privateBox(bundleID: String) async -> [Int]? {
        let target = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true)
            guard let display = targetDisplay(in: content.displays) else {
                AppLog.log("private box: no display")
                return nil
            }
            let windows = privateWindows(for: target, in: content)
            guard !windows.isEmpty else {
                AppLog.log("private box: no on-screen windows for \(target)")
                return nil
            }
            return box(windows: windows, display: display)
        } catch {
            AppLog.log("private box: \(error.localizedDescription)")
            return nil
        }
    }

    /// Retina pixels of the display, capped at `maxEdge` on the longest side.
    static func pixelSize(for display: SCDisplay, scale: Double) -> (width: Int, height: Int) {
        let wide = Double(display.width) * scale
        let tall = Double(display.height) * scale
        let longest = max(wide, tall)
        let factor = longest > 0 ? min(1.0, Double(CaptureConfig.maxEdge) / longest) : 1.0
        return (max(1, Int((wide * factor).rounded())), max(1, Int((tall * factor).rounded())))
    }

    static func configuration(for display: SCDisplay) -> SCStreamConfiguration {
        let size = pixelSize(for: display, scale: scale(for: display))
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.minimumFrameInterval = CMTime(
            value: 1, timescale: CMTimeScale(max(1, Int(CaptureConfig.fps.rounded()))))
        configuration.queueDepth = 2
        configuration.showsCursor = true
        return configuration
    }

    // MARK: image helpers

    /// 64×64 greyscale thumbnail, 8-bit, for the change gate.
    static func thumbnail(_ image: CGImage) -> [UInt8] {
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side)
        pixels.withUnsafeMutableBytes { buffer in
            guard
                let context = CGContext(
                    data: buffer.baseAddress,
                    width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                )
            else { return }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return pixels
    }

    /// Mean absolute difference (0–255) between two thumbnails.
    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard !a.isEmpty, a.count == b.count else { return 255 }
        var total = 0
        for index in 0..<a.count {
            total += abs(Int(a[index]) - Int(b[index]))
        }
        return Double(total) / Double(a.count)
    }

    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                data, UTType.jpeg.identifier as CFString, 1, nil
            )
        else { return nil }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

enum StreamError: LocalizedError {
    case noDisplay
    case noPrivateWindows(String)

    var errorDescription: String? {
        switch self {
        case .noDisplay: return "no display to capture"
        case .noPrivateWindows(let bundleID):
            return "private mode: no on-screen windows for \(bundleID) — open the app, or pick another in Settings > Privacy"
        }
    }
}
