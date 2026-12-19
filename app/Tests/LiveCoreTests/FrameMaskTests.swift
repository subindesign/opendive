import XCTest
import LiveCore
import CoreGraphics

final class FrameMaskTests: XCTestCase {
    func testAScreenRectMapsIntoTheFramePixelGrid() {
        let rect = CGRect(x: 110, y: 80, width: 200, height: 40)
        let out = FrameMask.pixelRect(
            rect, displayOrigin: CGPoint(x: 100, y: 70), displayWidth: 400, displayHeight: 300,
            frameWidth: 800, frameHeight: 600)
        XCTAssertEqual(out, CGRect(x: 20, y: 20, width: 400, height: 80))
    }

    func testARectFullyOutsideTheFrameIsDropped() {
        let rect = CGRect(x: 600, y: 500, width: 50, height: 20)
        XCTAssertNil(
            FrameMask.pixelRect(
                rect, displayOrigin: .zero, displayWidth: 400, displayHeight: 300,
                frameWidth: 800, frameHeight: 600))
    }

    func testADegenerateRectIsDropped() {
        XCTAssertNil(
            FrameMask.pixelRect(
                CGRect(x: 10, y: 10, width: 0, height: 20), displayOrigin: .zero,
                displayWidth: 400, displayHeight: 300, frameWidth: 800, frameHeight: 600))
    }
}
