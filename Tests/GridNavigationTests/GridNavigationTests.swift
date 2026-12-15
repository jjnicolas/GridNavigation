import XCTest
@testable import GridNavigation

final class GridNavigationTests: XCTestCase {
    struct TestItem: GridNavigable {
        let id = UUID()
        let title: String
    }

    func testGridNavigableProtocol() {
        let item = TestItem(title: "Test Item")

        XCTAssertNotNil(item.id)
        XCTAssertEqual(item.title, "Test Item")
    }

    func testGridNavigableHashable() {
        let item1 = TestItem(title: "Test Item 1")
        let item2 = TestItem(title: "Test Item 2")

        XCTAssertNotEqual(item1, item2)
        XCTAssertNotEqual(item1.hashValue, item2.hashValue)
    }

    func testGridNavigableIdentifiable() {
        let item = TestItem(title: "Test Item")

        XCTAssertEqual(item.id, item.id) // ID should be stable
    }

    func testZoomStepsStopAtTheEnds() {
        func next(from count: Int, zoomingOut: Bool) -> Int? {
            GridColumnZoom(steps: [7, 3, 5], columnCount: .constant(count)).nextStep(zoomingOut: zoomingOut)
        }
        XCTAssertEqual(next(from: 3, zoomingOut: true), 5)
        XCTAssertEqual(next(from: 5, zoomingOut: true), 7)
        XCTAssertNil(next(from: 7, zoomingOut: true))
        XCTAssertEqual(next(from: 5, zoomingOut: false), 3)
        XCTAssertNil(next(from: 3, zoomingOut: false))
        // A stored count that is no longer a step still moves to a neighbour.
        XCTAssertEqual(next(from: 4, zoomingOut: true), 5)
        XCTAssertEqual(next(from: 4, zoomingOut: false), 3)
    }

    @MainActor
    func testPinchTakesOneStepPerThreshold() {
        let tracker = GridPinchTracker()
        tracker.gridFrame = CGRect(x: 0, y: -500, width: 300, height: 1000)
        tracker.viewportHeight = 800
        tracker.begin(at: CGPoint(x: 10, y: 700), itemCount: 30, columnCount: 3, spacing: 0)
        XCTAssertEqual(tracker.anchorIndex, 21)
        XCTAssertEqual(tracker.anchorY, 0.25, accuracy: 0.001)
        XCTAssertNil(tracker.step(for: 0.9))
        XCTAssertEqual(tracker.step(for: 0.75), true)
        XCTAssertNil(tracker.step(for: 0.7))
        XCTAssertEqual(tracker.step(for: 0.55), true)
        XCTAssertEqual(tracker.step(for: 0.8), false)
    }

    func testItemUnderThePinch() {
        func index(_ x: CGFloat, _ y: CGFloat) -> Int? {
            // 8 items in 3 columns: 100 pt cells with 2 pt gaps.
            GridPinchTracker.itemIndex(
                at: CGPoint(x: x, y: y), gridSize: CGSize(width: 304, height: 304), itemCount: 8, columnCount: 3, spacing: 2
            )
        }
        XCTAssertEqual(index(5, 5), 0)
        XCTAssertEqual(index(150, 150), 4)
        XCTAssertEqual(index(300, 300), 7) // the empty last cell
        XCTAssertEqual(index(-20, 900), 6)
        XCTAssertNil(GridPinchTracker.itemIndex(at: .zero, gridSize: .zero, itemCount: 0, columnCount: 3, spacing: 2))
    }
}
