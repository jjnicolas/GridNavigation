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

    private let steps = [3, 5, 7]
    // Square cells with 2 pt gaps, 390 pt wide.
    private let geometry = GridZoomGeometry(width: 390, spacing: 2, aspectRatio: 1)

    func testGeometryIsMeasuredFromTheGrid() throws {
        // 8 items in 3 columns: 100 x 50 pt cells with 2 pt gaps.
        let measured = try XCTUnwrap(GridZoomGeometry(
            gridSize: CGSize(width: 304, height: 154), itemCount: 8, columns: 3, spacing: 2
        ))
        XCTAssertEqual(measured.aspectRatio, 0.5, accuracy: 0.001)
        XCTAssertEqual(measured.rowPitch(3), 52, accuracy: 0.001)
        XCTAssertNil(GridZoomGeometry(gridSize: .zero, itemCount: 8, columns: 3, spacing: 2))
    }

    func testLayersOnEitherSideOfThePinch() {
        func layers(_ pitch: CGFloat) -> [Int?] {
            let layers = geometry.layers(at: pitch, steps: steps)
            return [layers.dense, layers.sparse]
        }
        XCTAssertEqual(layers(geometry.pitch(3)), [3, nil])
        XCTAssertEqual(layers(geometry.pitch(3) - 1), [5, 3])
        XCTAssertEqual(layers(geometry.pitch(5)), [5, 3])
        XCTAssertEqual(layers(geometry.pitch(5) - 1), [7, 5])
        XCTAssertEqual(layers(geometry.pitch(7) / 2), [7, 5])

        XCTAssertEqual(geometry.progress(at: geometry.pitch(5), dense: 5, sparse: 3), 0, accuracy: 0.001)
        XCTAssertEqual(geometry.progress(at: geometry.pitch(3), dense: 5, sparse: 3), 1, accuracy: 0.001)
    }

    func testSettlesOnTheNextLayoutBeforeHalfway() {
        func target(_ magnification: CGFloat, from start: Int) -> Int {
            geometry.target(at: geometry.pitch(start) * magnification, from: start, steps: steps)
        }
        XCTAssertEqual(target(0.95, from: 3), 3)
        XCTAssertEqual(target(0.8, from: 3), 5)
        XCTAssertEqual(target(1.05, from: 5), 5)
        XCTAssertEqual(target(1.25, from: 5), 3)
        XCTAssertEqual(target(0.4, from: 3), 7)
        XCTAssertEqual(target(2, from: 3), 3)
        XCTAssertEqual(target(0.5, from: 7), 7)
    }

    func testAMovingPinchCarriesOnInItsDirection() {
        // Barely a quarter of the way from 3 to 5 columns, then back.
        let pitch = geometry.pitch(3) * 0.88
        XCTAssertEqual(geometry.target(at: pitch, velocity: -1, from: 3, steps: steps), 5)
        XCTAssertEqual(geometry.target(at: pitch, velocity: 0, from: 3, steps: steps), 3)
        XCTAssertEqual(geometry.target(at: geometry.pitch(5) * 1.2, velocity: -1, from: 3, steps: steps), 5)
        XCTAssertEqual(geometry.target(at: geometry.pitch(5) * 1.2, velocity: 1, from: 3, steps: steps), 3)
        // A flick goes to the next layout, not past it.
        XCTAssertEqual(geometry.target(at: pitch, velocity: -20, from: 3, steps: steps), 5)
        // Drifting just past a layout doesn't leave it.
        XCTAssertEqual(geometry.target(at: geometry.pitch(5) * 0.99, velocity: -0.2, from: 3, steps: steps), 5)
    }

    @MainActor
    func testVelocityComesFromTheLastMoments() {
        let session = GridZoomSession()
        session.containerFrame = CGRect(x: 0, y: 0, width: 398, height: 800)
        session.gridFrame = CGRect(x: 4, y: 0, width: 390, height: geometry.height(itemCount: 300, columns: 3))
        session.begin(at: CGPoint(x: 200, y: 400), magnification: 1, itemCount: 300, columns: 3, spacing: 2)
        for step in 0 ... 20 {
            session.update(magnification: exp(-Double(step) * 0.01), steps: steps, time: Double(step) * 0.01)
        }
        XCTAssertEqual(session.velocity(at: 0.2), -1, accuracy: 0.01)
        XCTAssertEqual(session.velocity(at: 0.5), 0) // the fingers rested before lifting
    }

    @MainActor
    func testTheFinalPositionStaysWithinTheScrollRange() {
        let session = GridZoomSession()
        session.containerFrame = CGRect(x: 0, y: 0, width: 398, height: 800)
        let height = geometry.height(itemCount: 300, columns: 3)
        // Scrolled to the top, under a 100 pt bar.
        session.gridFrame = CGRect(x: 4, y: 100, width: 390, height: height)
        session.scrollRange = GridScrollRange(offset: -100, minimum: -100, maximum: height - 800)
        session.begin(at: CGPoint(x: 200, y: 600), magnification: 1, itemCount: 300, columns: 3, spacing: 2)
        // With smaller cells the row is closer to the top, where the grid must stay.
        XCTAssertEqual(session.anchorIndex, 10)
        XCTAssertEqual(session.finalRowY(columns: 5), 100 + 2 * geometry.rowPitch(5), accuracy: 0.01)
    }

    @MainActor
    func testTheRowUnderTheFingersStaysPut() {
        let session = GridZoomSession()
        session.containerFrame = CGRect(x: 0, y: 0, width: 398, height: 800)
        let pitch = geometry.pitch(3)
        session.gridFrame = CGRect(x: 4, y: -1000, width: 390, height: pitch * 100 - 2)
        // The middle of row 10, third column.
        let finger = -1000 + pitch * 10.5
        session.begin(at: CGPoint(x: 350, y: finger), magnification: 1, itemCount: 300, columns: 3, spacing: 2)
        XCTAssertEqual(session.phase, .pinching)
        XCTAssertEqual(session.anchorIndex, 32)
        XCTAssertEqual(session.anchorX, 1)

        for magnification in [0.9, 0.7, 0.5, 0.8, 1.0] {
            session.update(magnification: magnification, steps: steps)
            XCTAssertEqual(session.anchorRowY + session.pitch / 2, finger, accuracy: 0.5)
        }
    }
}
