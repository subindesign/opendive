import AppKit
import Foundation

/// The brain's `frame` event size (screenshot pixels) as a `Mapping` onto this
/// Mac's screens: the app-side twin of the brain's own mapping
/// (`python/opendive/act/mapping.py` + `capture.display_size()`), so a
/// `computer.execute` plan written in frame pixels lands where the model saw
/// it. Pure math over the screen list; `displays()` reads `NSScreen` (main
/// thread only).
public enum FrameMapping {
    /// One screen in Quartz global points: origin at the primary display's
    /// top-left, Y down (`DisplayGeometry`'s convention), from AppKit's
    /// bottom-left `NSScreen.frame`.
    public static func geometry(for screen: NSScreen, mainHeight: Double) -> DisplayGeometry {
        let number =
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
            .uint32Value ?? 0
        let frame = screen.frame
        return DisplayGeometry(
            id: number,
            x: Double(frame.origin.x),
            y: Double(mainHeight - frame.maxY),
            widthPt: Double(frame.width),
            heightPt: Double(frame.height),
            scale: Double(screen.backingScaleFactor))
    }

    /// Every attached screen, the primary one (origin zero, which owns the
    /// Quartz origin) first.
    public static func displays() -> [DisplayGeometry] {
        let screens = NSScreen.screens
        guard
            let primary = screens.first(where: { $0.frame.origin == .zero }) ?? screens.first
        else { return [] }
        let mainHeight = Double(primary.frame.height)
        let ordered = [primary] + screens.filter { $0 !== primary }
        return ordered.map { geometry(for: $0, mainHeight: mainHeight) }
    }

    /// The mapping for a frame of `frameWidth`×`frameHeight` pixels: the
    /// screen whose capped frame (`Mapping.frameSize`, the same long-edge cap
    /// the app's streamer and the brain's capture use) has exactly that size,
    /// else a screen of the same aspect ratio, else the primary screen. nil
    /// without a frame size or a screen — a plan with pointer events then
    /// fails closed with `no_frame_mapping`.
    public static func mapping(
        frameWidth: Int, frameHeight: Int, displays: [DisplayGeometry], maxEdge: Int = 1280
    ) -> Mapping? {
        guard frameWidth > 0, frameHeight > 0, let primary = displays.first else { return nil }
        var display = primary
        var exact = false
        for candidate in displays where candidate.widthPt > 0 && candidate.heightPt > 0 {
            let size = Mapping.frameSize(
                widthPt: candidate.widthPt, heightPt: candidate.heightPt, scale: candidate.scale,
                maxEdge: maxEdge)
            if size.0 == frameWidth && size.1 == frameHeight {
                display = candidate
                exact = true
                break
            }
        }
        if !exact {
            // Another max edge (or a frame from a differently sized grab) still
            // maps pixel-for-pixel on a screen of the same shape.
            let ratio = Double(frameWidth) / Double(frameHeight)
            if let same = displays.first(where: { candidate in
                guard candidate.widthPt > 0, candidate.heightPt > 0 else { return false }
                let r = candidate.widthPt / candidate.heightPt
                return abs(r - ratio) <= 0.01 * max(r, ratio)
            }) {
                display = same
            }
        }
        return Mapping(shotW: frameWidth, shotH: frameHeight, display: display)
    }
}
