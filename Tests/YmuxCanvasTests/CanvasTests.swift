import XCTest
import CoreGraphics
@testable import YmuxCanvas

final class CanvasTests: XCTestCase {
    func assertPoint(_ actual: CGPoint, _ expected: CGPoint, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.x, expected.x, accuracy: 0.00001, file: file, line: line)
        XCTAssertEqual(actual.y, expected.y, accuracy: 0.00001, file: file, line: line)
    }
    func testZoomKeepsPointerWorldPositionAtBothLimits() {
        var camera = CanvasCamera(offset: CGPoint(x: 300, y: -500))
        let pointer = CGPoint(x: 73, y: 240), world = camera.world(CGPoint(x: 73, y: 240))
        for zoom in [0.001, 0.5, 2, 100, 1] {
            camera.zoom(to: zoom, at: pointer)
            assertPoint(camera.screen(world), pointer)
            XCTAssertTrue(CanvasCamera.zoomRange.contains(camera.zoom))
        }
    }
    func testPanDoesNotChangeWorldCoordinatesOrScale() {
        var camera = CanvasCamera(zoom: 0.7)
        let world = CGPoint(x: -70, y: 150), before = camera.screen(CGPoint(x: -70, y: 150))
        camera.pan(by: CGSize(width: 400, height: -250))
        assertPoint(camera.screen(world), CGPoint(x: before.x + 400, y: before.y - 250))
        assertPoint(camera.world(camera.screen(world)), world)
        XCTAssertEqual(camera.zoom, 0.7)
    }
    func testFitAndFocusRecoverDistantSessions() {
        var camera = CanvasCamera()
        let bounds = CGRect(x: -1000, y: 2000, width: 1500, height: 1200)
        let viewport = CGSize(width: 800, height: 600)
        camera.fit(bounds, viewport: viewport)
        let top = camera.screen(bounds.origin), bottom = camera.screen(CGPoint(x: bounds.maxX, y: bounds.maxY))
        XCTAssertGreaterThanOrEqual(top.x, 39.99); XCTAssertGreaterThanOrEqual(top.y, 39.99)
        XCTAssertLessThanOrEqual(bottom.x, 760.01); XCTAssertLessThanOrEqual(bottom.y, 560.01)
        camera.center(on: CGPoint(x: -10000, y: -20000), viewport: viewport)
        assertPoint(camera.screen(CGPoint(x: -10000, y: -20000)), CGPoint(x: 400, y: 300))
    }
    func testWheelDownZoomsOutAndUpZoomsInAroundPointer() {
        var camera = CanvasCamera(offset: CGPoint(x: -50, y: 80))
        let pointer = CGPoint(x: 210, y: 170), world = camera.world(CGPoint(x: 210, y: 170))
        camera.zoomWheel(deltaY: -20, at: pointer)
        XCTAssertLessThan(camera.zoom, 1)
        assertPoint(camera.screen(world), pointer)
        camera.zoomWheel(deltaY: 40, at: pointer)
        XCTAssertGreaterThan(camera.zoom, 1)
        assertPoint(camera.screen(world), pointer)
        camera.zoomWheel(deltaY: -10000, at: pointer)
        XCTAssertEqual(camera.zoom, CanvasCamera.zoomRange.lowerBound)
        camera.zoomWheel(deltaY: 10000, at: pointer)
        XCTAssertEqual(camera.zoom, CanvasCamera.zoomRange.upperBound)
        assertPoint(camera.screen(world), pointer)
    }
    func testEmptyFitLeavesCameraAlone() {
        var camera = CanvasCamera(offset: CGPoint(x: 50, y: 30), zoom: 0.7)
        let before = camera
        camera.fit(.null, viewport: CGSize(width: 500, height: 500))
        XCTAssertEqual(camera, before)
    }
}
