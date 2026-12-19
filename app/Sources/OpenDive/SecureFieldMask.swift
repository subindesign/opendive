import ApplicationServices
import CoreGraphics
import Foundation
import LiveCore
import ScreenCaptureKit

/// Masks password fields (`AXSecureTextField`) out of every streamed frame.
///
/// The accessibility API gives the secure fields of the running apps in screen
/// points (Quartz global, top-left origin). The same mapping as
/// `ScreenStreamer.box` turns them into the frame's pixel grid, and the
/// regions are painted solid black before the frame leaves the device — the
/// brain and any model never see what was typed into a password box.
enum SecureFieldMask {
    /// Depth bound for the element walk (a deep web view still fits).
    private static let maxDepth = 12

    /// Screen-point rects of every `AXSecureTextField` in the windows of the
    /// frontmost app and every on-screen app (`appPIDs`). nil when the
    /// accessibility API cannot answer (no permission): the caller must drop
    /// the frame rather than send it unmasked. Tests inject `windowRects`.
    static func secureRects(
        frontmostPID: pid_t?, appPIDs: [pid_t] = [], trusted: Bool = AXIsProcessTrusted(),
        windowRects: (pid_t) -> [CGRect] = SecureFieldMask.windowRects
    ) -> [CGRect]? {
        guard trusted else { return nil }
        var out: [CGRect] = []
        var seen: Set<pid_t> = []
        for pid in ([frontmostPID].compactMap { $0 } + appPIDs) where seen.insert(pid).inserted {
            out.append(contentsOf: windowRects(pid))
        }
        return out
    }

    /// The secure-field rects in the windows of one app (AX walk).
    static func windowRects(pid: pid_t) -> [CGRect] {
        let app = AXUIElementCreateApplication(pid)
        let windows = copy(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var out: [CGRect] = []
        for window in windows { collect(window, depth: 0, into: &out) }
        return out
    }

    private static func copy(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return error == .success ? value : nil
    }

    private static func collect(_ element: AXUIElement, depth: Int, into out: inout [CGRect]) {
        guard depth < maxDepth else { return }
        let role = copy(element, kAXRoleAttribute) as? String ?? ""
        if role == "AXSecureTextField", let rect = frame(of: element) {
            out.append(rect)
        }
        if let children = copy(element, kAXChildrenAttribute) as? [AXUIElement] {
            for child in children { collect(child, depth: depth + 1, into: &out) }
        }
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let positionValue = copy(element, kAXPositionAttribute),
            let sizeValue = copy(element, kAXSizeAttribute)
        else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard CFGetTypeID(positionValue) == AXValueGetTypeID(),
            CFGetTypeID(sizeValue) == AXValueGetTypeID(),
            AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
            AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
            size.width > 0, size.height > 0
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// `image` with every rect in `rects` (screen points) painted black, or
    /// nil when the mask could not be drawn (never the raw image: the caller
    /// drops the frame instead of leaking a password field).
    ///
    /// `display` supplies the frame's origin and size so the screen points map
    /// to the same pixel grid as `ScreenStreamer.box`: subtract the display
    /// bounds' origin, scale by width / display.width (top-left grid, CGContext
    /// y flipped to the image's bottom-left origin).
    static func mask(_ image: CGImage, rects: [CGRect], display: SCDisplay) -> CGImage? {
        guard !rects.isEmpty else { return image }
        let bounds = CGDisplayBounds(display.displayID)
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        for rect in rects {
            guard let pixel = FrameMask.pixelRect(
                rect, displayOrigin: bounds.origin, displayWidth: Double(display.width),
                displayHeight: Double(display.height), frameWidth: Double(image.width),
                frameHeight: Double(image.height)
            ) else { continue }
            // the frame's pixel grid is top-left; CGContext draws from bottom-left
            let y = Double(image.height) - pixel.minY - pixel.height
            context.fill(CGRect(x: pixel.minX, y: y, width: pixel.width, height: pixel.height))
        }
        return context.makeImage()
    }
}
