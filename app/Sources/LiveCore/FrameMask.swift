import CoreGraphics

/// Pure geometry for masking password fields out of streamed frames,
/// tested offline (no accessibility API, no capture).
public enum FrameMask {
    /// A screen-point rect → the frame's pixel grid (top-left origin), the same
    /// mapping as the privacy box: relative to the display's origin, scaled by
    /// `frameWidth / displayWidth`; nil when it has no area inside the frame.
    public static func pixelRect(
        _ rect: CGRect, displayOrigin: CGPoint, displayWidth: Double, displayHeight: Double,
        frameWidth: Double, frameHeight: Double
    ) -> CGRect? {
        guard displayWidth > 0, displayHeight > 0, frameWidth > 0, frameHeight > 0 else {
            return nil
        }
        let sx = frameWidth / displayWidth
        let sy = frameHeight / displayHeight
        let x = Double(rect.minX - displayOrigin.x) * sx
        let y = Double(rect.minY - displayOrigin.y) * sy
        let width = Double(rect.width) * sx
        let height = Double(rect.height) * sy
        guard width > 0, height > 0, x < frameWidth, y < frameHeight, x + width > 0, y + height > 0
        else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
