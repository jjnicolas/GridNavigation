//
//  GridColumnZoom.swift
//  GridNavigation
//
//  Pinch to change the number of columns, like the Photos app.
//

import SwiftUI

/// Lets the user pinch a `GridNavigationView` to step through column counts.
///
/// The grid only changes `columnCount`; pass it `columns` built from that same value.
public struct GridColumnZoom {
    /// The selectable column counts, fewest first.
    let steps: [Int]
    @Binding var columnCount: Int

    public init(steps: [Int], columnCount: Binding<Int>) {
        self.steps = steps.sorted()
        self._columnCount = columnCount
    }

    /// The next count when pinching in (`zoomingOut`, more columns) or out (fewer),
    /// or nil at the end of the range.
    func nextStep(zoomingOut: Bool) -> Int? {
        zoomingOut
            ? steps.first { $0 > columnCount }
            : steps.last { $0 < columnCount }
    }
}

/// Tracks one pinch. A reference type that isn't observed: it changes on every scroll
/// and pinch update, which must not re-evaluate the grid.
@MainActor
final class GridPinchTracker {
    /// How far the fingers must move, relative to the last step, to take the next one.
    static let stepRatio: CGFloat = 1.3

    /// The grid's frame in the scroll view, and the scroll view's height.
    var gridFrame: CGRect = .zero
    var viewportHeight: CGFloat = 0

    /// The item to keep in place, and where it was, as a fraction of the viewport height.
    private(set) var anchorIndex: Int?
    private(set) var anchorY: CGFloat = 0.5
    private var lastStepMagnification: CGFloat = 1

    var isPinching: Bool { anchorIndex != nil }

    func begin(at location: CGPoint, itemCount: Int, columnCount: Int, spacing: CGFloat) {
        lastStepMagnification = 1
        anchorIndex = Self.itemIndex(
            at: location, gridSize: gridFrame.size, itemCount: itemCount, columnCount: columnCount, spacing: spacing
        )
        if viewportHeight > 0 {
            anchorY = min(max((gridFrame.minY + location.y) / viewportHeight, 0), 1)
        }
    }

    /// Returns whether to zoom out (true) or in (false), or nil if the fingers haven't
    /// moved far enough since the last step.
    func step(for magnification: CGFloat) -> Bool? {
        guard magnification > 0 else { return nil }
        let change = magnification / lastStepMagnification
        guard change >= Self.stepRatio || change <= 1 / Self.stepRatio else { return nil }
        lastStepMagnification = magnification
        return change < 1
    }

    func end() {
        anchorIndex = nil
    }

    /// The item at a point in the grid, assuming rows of equal height.
    nonisolated static func itemIndex(
        at location: CGPoint, gridSize: CGSize, itemCount: Int, columnCount: Int, spacing: CGFloat
    ) -> Int? {
        guard itemCount > 0, columnCount > 0, gridSize.width > 0, gridSize.height > 0 else { return nil }
        let rowCount = (itemCount + columnCount - 1) / columnCount
        let rowHeight = (gridSize.height + spacing) / CGFloat(rowCount)
        let columnWidth = (gridSize.width + spacing) / CGFloat(columnCount)
        let row = min(max(Int(location.y / rowHeight), 0), rowCount - 1)
        let column = min(max(Int(location.x / columnWidth), 0), columnCount - 1)
        return min(row * columnCount + column, itemCount - 1)
    }
}

/// Adds the pinch to the grid inside a scroll view, and keeps the item under the
/// fingers in place when the columns change.
struct GridColumnZoomModifier<ID: Hashable>: ViewModifier {
    let zoom: GridColumnZoom?
    let itemCount: Int
    let columnCount: Int
    let spacing: CGFloat
    let proxy: ScrollViewProxy
    let itemID: (Int) -> ID?

    @State private var tracker = GridPinchTracker()
    /// Resets by itself when the pinch ends or is interrupted; `onEnded` only covers the first.
    @GestureState private var isPinching = false

    func body(content: Content) -> some View {
        if let zoom {
            content
                .contentShape(Rectangle())
                .onGeometryChange(for: GridPlacement.self) { geometry in
                    GridPlacement(
                        frame: geometry.frame(in: .scrollView),
                        viewportHeight: geometry.bounds(of: .scrollView)?.height ?? 0
                    )
                } action: { placement in
                    tracker.gridFrame = placement.frame
                    tracker.viewportHeight = placement.viewportHeight
                }
                .simultaneousGesture(pinch(zoom))
                .onChange(of: isPinching) {
                    if !isPinching { tracker.end() }
                }
                .onChange(of: columnCount) {
                    guard let index = tracker.anchorIndex, let id = itemID(index) else { return }
                    withAnimation(.snappy) {
                        proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: tracker.anchorY))
                    }
                }
        } else {
            content
        }
    }

    private func pinch(_ zoom: GridColumnZoom) -> some Gesture {
        MagnifyGesture()
            .updating($isPinching) { _, state, _ in state = true }
            .onChanged { value in
                if !tracker.isPinching {
                    tracker.begin(at: value.startLocation, itemCount: itemCount, columnCount: columnCount, spacing: spacing)
                }
                guard let zoomingOut = tracker.step(for: value.magnification),
                      let next = zoom.nextStep(zoomingOut: zoomingOut) else { return }
                withAnimation(.snappy) {
                    zoom.columnCount = next
                }
            }
    }
}

private struct GridPlacement: Equatable {
    let frame: CGRect
    let viewportHeight: CGFloat
}
