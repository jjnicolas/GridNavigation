//
//  GridColumnZoom.swift
//  GridNavigation
//
//  Pinch to change the number of columns, like the Photos app.
//
//  During a pinch the real grid is hidden and `GridZoomOverlay` draws the two
//  neighbouring layouts on top of each other, both scaled to the same cell size, and
//  fades between them. Cells never travel across the grid. When the pinch ends the
//  real grid changes underneath, and the overlay glides onto it and goes away.
//

import SwiftUI

/// Lets the user pinch a `GridNavigationView` to step through column counts.
///
/// The grid only changes `columnCount`; pass it `columns` built from that same value.
/// Cells should all have the same aspect ratio. With odd counts the cells of
/// neighbouring layouts line up exactly while they fade.
public struct GridColumnZoom {
    /// The selectable column counts, fewest first.
    let steps: [Int]
    @Binding var columnCount: Int

    public init(steps: [Int], columnCount: Binding<Int>) {
        self.steps = steps.sorted()
        self._columnCount = columnCount
    }
}

public extension EnvironmentValues {
    /// Set in the copies of cells drawn while the user pinches, to the cell width of the
    /// layout they belong to, before scaling. Many are created at once, so cells should
    /// draw only what matters then. Nil in normal cells.
    @Entry var gridZoomCellWidth: CGFloat?
}

/// Sizes of the grid's layouts. A "pitch" is a cell's width plus the spacing.
struct GridZoomGeometry: Equatable {
    var width: CGFloat
    var spacing: CGFloat
    /// Cell height divided by width.
    var aspectRatio: CGFloat

    func pitch(_ columns: Int) -> CGFloat {
        (width + spacing) / CGFloat(columns)
    }

    func rowPitch(_ columns: Int) -> CGFloat {
        (pitch(columns) - spacing) * aspectRatio + spacing
    }

    init(width: CGFloat, spacing: CGFloat, aspectRatio: CGFloat) {
        self.width = width
        self.spacing = spacing
        self.aspectRatio = aspectRatio
    }

    /// Measures the aspect ratio from the laid-out grid.
    init?(gridSize: CGSize, itemCount: Int, columns: Int, spacing: CGFloat) {
        guard itemCount > 0, columns > 0, gridSize.width > 0, gridSize.height > 0 else { return nil }
        self.width = gridSize.width
        self.spacing = spacing
        self.aspectRatio = 1
        let rows = (itemCount + columns - 1) / columns
        let cellWidth = pitch(columns) - spacing
        guard cellWidth > 0 else { return nil }
        self.aspectRatio = ((gridSize.height + spacing) / CGFloat(rows) - spacing) / cellWidth
    }

    /// Keeps the pitch within the available steps, giving way a little past the ends.
    func rubberBanded(_ pitch: CGFloat, steps: [Int]) -> CGFloat {
        guard let fewest = steps.first, let most = steps.last else { return pitch }
        let largest = self.pitch(fewest), smallest = self.pitch(most)
        if pitch > largest { return largest * pow(pitch / largest, 0.2) }
        if pitch < smallest { return smallest * pow(pitch / smallest, 0.1) }
        return pitch
    }

    /// The layouts on either side of a pitch. The one with more columns is drawn
    /// enlarged, so it always fills the width; `sparse` fades in on top of it.
    func layers(at pitch: CGFloat, steps: [Int]) -> (dense: Int, sparse: Int?) {
        let index = steps.firstIndex { self.pitch($0) <= pitch + 0.01 } ?? steps.count - 1
        return (steps[index], index > 0 ? steps[index - 1] : nil)
    }

    /// 0 when cells have the dense layout's size, 1 for the sparse layout's.
    func progress(at pitch: CGFloat, dense: Int, sparse: Int?) -> CGFloat {
        guard let sparse else { return 0 }
        let value = log(pitch / self.pitch(dense)) / log(self.pitch(sparse) / self.pitch(dense))
        return min(max(value, 0), 1)
    }

    /// Where to settle when the fingers lift. Leaving the starting layout takes less
    /// than half of the way to the next one.
    func target(at pitch: CGFloat, from start: Int, steps: [Int]) -> Int {
        let (dense, sparse) = layers(at: pitch, steps: steps)
        guard let sparse else { return dense }
        let progress = progress(at: pitch, dense: dense, sparse: sparse)
        let threshold: CGFloat = start == dense ? 0.3 : start == sparse ? 0.7 : 0.5
        return progress > threshold ? sparse : dense
    }
}

/// The state of one pinch.
@MainActor
@Observable
final class GridZoomSession {
    enum Phase { case idle, pinching, settling, fadingOut }

    private(set) var phase = Phase.idle
    /// The layouts being drawn.
    private(set) var dense = 1
    private(set) var sparse: Int?
    /// Width on screen of one cell plus spacing.
    private(set) var pitch: CGFloat = 1
    /// Top of the row of `anchorIndex`, in the overlay.
    private(set) var anchorRowY: CGFloat = 0
    /// The edge (0 or 1) or centre (0.5) the grid grows from, whichever is nearest the
    /// fingers. Cells of both layouts line up from any of these.
    private(set) var anchorX: CGFloat = 0.5
    /// The item under the fingers.
    private(set) var anchorIndex = 0
    /// `anchorRowY` when the pinch began.
    private(set) var startRowY: CGFloat = 0
    private(set) var geometry = GridZoomGeometry(width: 1, spacing: 0, aspectRatio: 1)

    // Not observed: these change on every scroll.
    @ObservationIgnored var gridFrame: CGRect = .zero
    /// The area the overlay covers: the scroll view, including what is under the bars.
    @ObservationIgnored var containerFrame: CGRect = .zero
    /// The scroll view without the bars.
    @ObservationIgnored var viewportFrame: CGRect = .zero

    @ObservationIgnored private var startColumns = 1
    @ObservationIgnored private var startMagnification: CGFloat = 1
    @ObservationIgnored private var fingerY: CGFloat = 0
    /// Where the fingers are within the row, from 0 (top) to 1.
    @ObservationIgnored private var rowFraction: CGFloat = 0

    /// The grid's position in the overlay.
    var gridOrigin: CGPoint {
        CGPoint(x: gridFrame.minX - containerFrame.minX, y: gridFrame.minY - containerFrame.minY)
    }

    /// - Parameter location: The centre of the pinch, in the overlay.
    func begin(at location: CGPoint, magnification: CGFloat, itemCount: Int, columns: Int, spacing: CGFloat) {
        guard phase == .idle,
              let geometry = GridZoomGeometry(gridSize: gridFrame.size, itemCount: itemCount, columns: columns, spacing: spacing)
        else { return }
        self.geometry = geometry
        startColumns = columns
        startMagnification = magnification

        let rowCount = (itemCount + columns - 1) / columns
        let rows = (location.y - gridOrigin.y) / geometry.rowPitch(columns)
        let row = min(max(Int(rows.rounded(.down)), 0), rowCount - 1)
        rowFraction = min(max(rows - CGFloat(row), 0), 1)
        let x = (location.x - gridOrigin.x) / geometry.width
        let column = min(max(Int(x * CGFloat(columns)), 0), columns - 1)
        anchorIndex = min(row * columns + column, itemCount - 1)
        anchorX = x < 1 / 3 ? 0 : x > 2 / 3 ? 1 : 0.5
        fingerY = location.y
        anchorRowY = gridOrigin.y + CGFloat(row) * geometry.rowPitch(columns)
        startRowY = anchorRowY
        pitch = geometry.pitch(columns)
        dense = columns
        sparse = nil
        phase = .pinching
    }

    func update(magnification: CGFloat, steps: [Int]) {
        guard phase == .pinching, magnification > 0 else { return }
        let newPitch = geometry.rubberBanded(
            geometry.pitch(startColumns) * magnification / startMagnification, steps: steps
        )
        anchorRowY += rowFraction * (rowHeight(at: pitch) - rowHeight(at: newPitch))
        pitch = newPitch
        let layers = geometry.layers(at: newPitch, steps: steps)
        if layers.dense != dense { dense = layers.dense }
        if layers.sparse != sparse { sparse = layers.sparse }
    }

    private func rowHeight(at pitch: CGFloat) -> CGFloat {
        pitch * geometry.rowPitch(dense) / geometry.pitch(dense)
    }

    /// Ends the pinch: changes the real grid, then moves the overlay onto it.
    /// - Parameter scroll: Brings the anchor item's top to a position, in the overlay.
    func settle(zoom: GridColumnZoom, scroll: @escaping (_ top: CGFloat, _ rowHeight: CGFloat) -> Void) {
        guard phase == .pinching else { return }
        phase = .settling
        let target = geometry.target(at: pitch, from: startColumns, steps: zoom.steps)
        let rowPitch = geometry.rowPitch(target)

        Task {
            if target != zoom.columnCount {
                // Where the row ends up if the point under the fingers stays put.
                let top = anchorRowY + rowFraction * (rowHeight(at: pitch) - rowPitch)
                zoom.columnCount = target
                // The grid needs a pass to lay out before it can scroll, and another
                // to report where it ended up: near its ends it can't go all the way.
                try? await Task.sleep(for: .milliseconds(16))
                scroll(top, rowPitch - geometry.spacing)
                try? await Task.sleep(for: .milliseconds(32))
            }
            let row = anchorIndex / target
            withAnimation(.smooth(duration: 0.28)) {
                pitch = geometry.pitch(target)
                anchorRowY = gridOrigin.y + CGFloat(row) * rowPitch
            } completion: {
                // The real grid is now exactly underneath. Fading covers what the
                // overlay's cells leave out.
                self.phase = .fadingOut
                Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    self.phase = .idle
                }
            }
        }
    }
}

/// Reports where the real grid is, and replaces it with the overlay during a pinch.
///
/// The overlay is part of the scrolled content so that the bars blur it like the grid.
struct GridZoomContentModifier<Item: GridNavigable, Cell: View>: ViewModifier {
    let zoom: GridColumnZoom?
    let session: GridZoomSession
    let items: [Item]
    let cell: (Item) -> Cell

    func body(content: Content) -> some View {
        if let zoom {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { session.gridFrame = $0 }
                .opacity(session.phase == .pinching || session.phase == .settling ? 0 : 1)
                .overlay(alignment: .topLeading) {
                    if session.phase != .idle {
                        let container = session.containerFrame
                        GridZoomOverlay(session: session, items: items, steps: zoom.steps, cell: cell)
                            // The grid is already opaque underneath; only this fades.
                            .opacity(session.phase == .fadingOut ? 0 : 1)
                            .animation(.easeOut(duration: 0.12), value: session.phase == .fadingOut)
                            .frame(width: container.width, height: container.height)
                            // Stays still on screen while the grid scrolls underneath.
                            .visualEffect { content, geometry in
                                let frame = geometry.frame(in: .global)
                                return content.offset(x: container.minX - frame.minX, y: container.minY - frame.minY)
                            }
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        } else {
            content
        }
    }
}

/// Adds the pinch to the scroll view.
struct GridZoomContainerModifier<Item: GridNavigable>: ViewModifier {
    let zoom: GridColumnZoom?
    let session: GridZoomSession
    let items: [Item]
    let columnCount: Int
    let spacing: CGFloat
    let proxy: ScrollViewProxy

    /// Resets by itself when the pinch ends or is interrupted; `onEnded` only covers the first.
    @GestureState private var isPinching = false

    func body(content: Content) -> some View {
        if let zoom {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { session.viewportFrame = $0 }
                .scrollDisabled(session.phase == .pinching || session.phase == .settling)
                .simultaneousGesture(pinch(zoom))
                .background {
                    Color.clear
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { session.containerFrame = $0 }
                        .ignoresSafeArea()
                }
                .onChange(of: isPinching) {
                    if !isPinching { settle(zoom) }
                }
        } else {
            content
        }
    }

    private func pinch(_ zoom: GridColumnZoom) -> some Gesture {
        MagnifyGesture(minimumScaleDelta: 0.01)
            .updating($isPinching) { _, state, _ in state = true }
            .onChanged { value in
                if session.phase == .idle {
                    session.begin(
                        at: CGPoint(
                            x: value.startLocation.x + contentInset.width, y: value.startLocation.y + contentInset.height
                        ),
                        magnification: value.magnification, itemCount: items.count, columns: columnCount, spacing: spacing
                    )
                }
                session.update(magnification: value.magnification, steps: zoom.steps)
            }
    }

    private func settle(_ zoom: GridColumnZoom) {
        guard items.indices.contains(session.anchorIndex) else { return }
        let id = items[session.anchorIndex].id
        session.settle(zoom: zoom) { top, rowHeight in
            // scrollTo lines up the same relative point of the item and the viewport.
            let room = session.viewportFrame.height - rowHeight
            let y = top + session.containerFrame.minY - session.viewportFrame.minY
            proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: room > 0 ? y / room : 0.5))
        }
    }

    private var contentInset: CGSize {
        CGSize(
            width: session.viewportFrame.minX - session.containerFrame.minX,
            height: session.viewportFrame.minY - session.containerFrame.minY
        )
    }
}

/// The two layouts drawn during a pinch.
private struct GridZoomOverlay<Item: GridNavigable, Cell: View>: View {
    let session: GridZoomSession
    let items: [Item]
    let steps: [Int]
    let cell: (Item) -> Cell

    var body: some View {
        let geometry = session.geometry
        let progress = geometry.progress(at: session.pitch, dense: session.dense, sparse: session.sparse)
        ZStack(alignment: .topLeading) {
            ForEach([session.dense, session.sparse].compactMap(\.self), id: \.self) { columns in
                GridZoomLayer(
                    items: items, columns: columns, rows: rows(columns), anchorRow: session.anchorIndex / columns,
                    geometry: geometry, cell: cell
                )
                .equatable()
                .environment(\.gridZoomCellWidth, geometry.pitch(columns) - geometry.spacing)
                .scaleEffect(
                    session.pitch / geometry.pitch(columns), anchor: UnitPoint(x: session.anchorX, y: 0)
                )
                .offset(x: session.gridOrigin.x, y: session.anchorRowY)
                .opacity(columns == session.sparse ? progress : 1)
                .zIndex(columns == session.sparse ? 1 : 0)
                .transition(.identity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }

    /// The rows that can be on screen while this layout is drawn, which is down to the
    /// cell size of the next denser one.
    private func rows(_ columns: Int) -> Range<Int> {
        let geometry = session.geometry
        let smallest = steps.first { $0 > columns } ?? columns
        let rowHeight = max(geometry.rowPitch(smallest), 1)
        let rowCount = (items.count + columns - 1) / columns
        let anchorRow = session.anchorIndex / columns
        // Counted from where the row started, so this stays the same during a pinch.
        let above = Int((session.startRowY / rowHeight).rounded(.up)) + 2
        let below = Int(((session.containerFrame.height - session.startRowY) / rowHeight).rounded(.up)) + 2
        let first = max(anchorRow - max(above, 0), 0)
        return first ..< max(min(anchorRow + max(below, 0), rowCount), first)
    }
}

/// One layout at its natural size, with the top of `anchorRow` at the origin. Equatable
/// so that its many cells are left alone while the layout is scaled and faded.
private struct GridZoomLayer<Item: GridNavigable, Cell: View>: View, Equatable {
    let items: [Item]
    let columns: Int
    let rows: Range<Int>
    let anchorRow: Int
    let geometry: GridZoomGeometry
    let cell: (Item) -> Cell

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.columns == rhs.columns && lhs.rows == rhs.rows && lhs.anchorRow == rhs.anchorRow && lhs.geometry == rhs.geometry
    }

    var body: some View {
        let pitch = geometry.pitch(columns), rowPitch = geometry.rowPitch(columns)
        ZStack(alignment: .topLeading) {
            ForEach(indices, id: \.self) { index in
                cell(items[index])
                    .frame(width: pitch - geometry.spacing, height: rowPitch - geometry.spacing)
                    .offset(
                        x: CGFloat(index % columns) * pitch,
                        y: CGFloat(index / columns - anchorRow) * rowPitch
                    )
            }
        }
        .frame(width: geometry.width, height: 1, alignment: .topLeading)
    }

    private var indices: Range<Int> {
        let first = min(rows.lowerBound * columns, items.count)
        return first ..< max(min(rows.upperBound * columns, items.count), first)
    }
}
