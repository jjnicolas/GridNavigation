//
//  GridColumnZoom.swift
//  GridNavigation
//
//  Pinch to change the number of columns, like the Photos app.
//
//  During a pinch the real grid is hidden and `GridZoomOverlay` draws the two
//  neighbouring layouts on top of each other, both scaled to the same cell size, and
//  fades between them. Cells never travel across the grid. When the fingers lift, the
//  overlay carries on at their speed to where the grid will be. Only then does the real
//  grid change underneath, which can take several frames, and the overlay goes away.
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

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

    /// Where to settle when the fingers lift: one of the two layouts around `pitch`.
    /// A moving pinch carries on in its direction; otherwise leaving the starting
    /// layout takes less than half of the way to the next one.
    /// - Parameter velocity: The relative change of the pitch per second.
    func target(at pitch: CGFloat, velocity: CGFloat = 0, from start: Int, steps: [Int]) -> Int {
        let (dense, sparse) = layers(at: pitch, steps: steps)
        guard let sparse else { return dense }
        let threshold: CGFloat = if abs(velocity) > 0.1 {
            velocity > 0 ? 0.3 : 0.7
        } else {
            start == dense ? 0.3 : start == sparse ? 0.7 : 0.5
        }
        let projected = pitch * exp(velocity * 0.2)
        return progress(at: projected, dense: dense, sparse: sparse) > threshold ? sparse : dense
    }

    func height(itemCount: Int, columns: Int) -> CGFloat {
        CGFloat((itemCount + columns - 1) / columns) * rowPitch(columns) - spacing
    }
}

/// How far the real grid can scroll.
struct GridScrollRange: Equatable {
    var offset: CGFloat
    var minimum: CGFloat
    /// Not limited to `minimum`, for content shorter than the scroll view.
    var maximum: CGFloat

    /// The offset nearest to `offset` once the content's height changed by `growth`.
    func clamped(_ offset: CGFloat, growth: CGFloat) -> CGFloat {
        max(min(offset, maximum + growth), minimum)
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

    @ObservationIgnored var scrollRange: GridScrollRange?

    /// The layout the pinch started from, and its pitch.
    @ObservationIgnored private var startColumns = 1
    @ObservationIgnored private var startPitch: CGFloat = 1
    @ObservationIgnored private var itemCount = 0
    /// Recent pitches, to know how fast the fingers were moving when they lift.
    @ObservationIgnored private var samples: [(time: TimeInterval, pitch: CGFloat)] = []
    @ObservationIgnored private var settling: Task<Void, Never>?
    @ObservationIgnored private var startMagnification: CGFloat = 1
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
        self.itemCount = itemCount
        startColumns = columns
        startPitch = geometry.pitch(columns)
        startMagnification = magnification
        samples = []

        let rowCount = (itemCount + columns - 1) / columns
        let rows = (location.y - gridOrigin.y) / geometry.rowPitch(columns)
        let row = min(max(Int(rows.rounded(.down)), 0), rowCount - 1)
        rowFraction = min(max(rows - CGFloat(row), 0), 1)
        let x = (location.x - gridOrigin.x) / geometry.width
        let column = min(max(Int(x * CGFloat(columns)), 0), columns - 1)
        anchorIndex = min(row * columns + column, itemCount - 1)
        anchorX = x < 1 / 3 ? 0 : x > 2 / 3 ? 1 : 0.5
        anchorRowY = gridOrigin.y + CGFloat(row) * geometry.rowPitch(columns)
        startRowY = anchorRowY
        pitch = geometry.pitch(columns)
        dense = columns
        sparse = nil
        phase = .pinching
    }

    /// Continues with a new pinch that began before the last one had settled.
    func resume(magnification: CGFloat) {
        guard phase == .settling, let settling else { return }
        settling.cancel()
        self.settling = nil
        startPitch = pitch
        startMagnification = magnification
        samples = []
        phase = .pinching
    }

    func update(magnification: CGFloat, steps: [Int], time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard phase == .pinching, magnification > 0 else { return }
        let newPitch = geometry.rubberBanded(startPitch * magnification / startMagnification, steps: steps)
        anchorRowY += rowFraction * (rowHeight(at: pitch) - rowHeight(at: newPitch))
        pitch = newPitch
        samples.removeAll { $0.time < time - 0.1 }
        samples.append((time, newPitch))
        let layers = geometry.layers(at: newPitch, steps: steps)
        if layers.dense != dense { dense = layers.dense }
        if layers.sparse != sparse { sparse = layers.sparse }
    }

    /// The relative change of the pitch per second over the last moments, or 0 if the
    /// fingers had stopped.
    func velocity(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> CGFloat {
        guard let first = samples.first, let last = samples.last,
              time - last.time < 0.08, last.time - first.time > 0.005 else { return 0 }
        return log(last.pitch / first.pitch) / (last.time - first.time)
    }

    /// Where the top of the anchor row will be in another layout: as close as scrolling
    /// allows to keeping the point under the fingers in place.
    func finalRowY(columns: Int) -> CGFloat {
        let rowPitch = geometry.rowPitch(columns)
        let wanted = anchorRowY + rowFraction * (rowHeight(at: pitch) - rowPitch)
        guard let scrollRange else { return wanted }
        let rowInGrid = CGFloat(anchorIndex / columns) * rowPitch
        let originAtZero = gridOrigin.y + scrollRange.offset
        let growth = geometry.height(itemCount: itemCount, columns: columns) - gridFrame.height
        let offset = scrollRange.clamped(originAtZero + rowInGrid - wanted, growth: growth)
        return originAtZero + rowInGrid - offset
    }

    private func rowHeight(at pitch: CGFloat) -> CGFloat {
        pitch * geometry.rowPitch(dense) / geometry.pitch(dense)
    }

    /// Where the top of the anchor row is in the real grid.
    private func gridRowY(columns: Int) -> CGFloat {
        gridOrigin.y + CGFloat(anchorIndex / columns) * geometry.rowPitch(columns)
    }

    /// Ends the pinch: carries the motion on to the next layout, then puts the real
    /// grid in the same place underneath.
    /// - Parameter scroll: Brings the anchor item's top to a position, in the overlay.
    func settle(zoom: GridColumnZoom, scroll: @escaping (_ top: CGFloat, _ rowHeight: CGFloat) -> Void) {
        guard phase == .pinching else { return }
        phase = .settling
        let velocity = velocity()
        let target = geometry.target(at: pitch, velocity: velocity, from: startColumns, steps: zoom.steps)
        let finalPitch = geometry.pitch(target), finalY = finalRowY(columns: target)
        startColumns = target

        // The spring's velocity is relative to the distance left. At most its natural
        // frequency, so that it doesn't overshoot.
        let duration = 0.32
        let distance = finalPitch - pitch
        let relative = abs(distance) > 0.5 ? velocity * pitch / distance : 0
        let spring = Animation.interpolatingSpring(
            duration: duration, bounce: 0, initialVelocity: min(max(relative, 0), 2 * .pi / duration)
        )
        withAnimation(spring) {
            pitch = finalPitch
            anchorRowY = finalY
        }

        settling = Task {
            // Until the spring is visually at rest. A new pinch can still take over.
            try? await Task.sleep(for: .seconds(duration * 1.4))
            guard !Task.isCancelled else { return }
            settling = nil
            if target != zoom.columnCount {
                zoom.columnCount = target
                // The grid needs a pass to lay out before it can scroll.
                try? await Task.sleep(for: .milliseconds(16))
                scroll(finalY, geometry.rowPitch(target) - geometry.spacing)
                // And another to report where it ended up.
                try? await Task.sleep(for: .milliseconds(32))
            }
            // The first try can miss: a lazy grid only estimates its height, a search
            // field can appear or collapse, and on macOS the grid may have scrolled.
            var top = finalY
            for _ in 0 ..< 2 {
                let miss = gridRowY(columns: target) - finalY
                guard abs(miss) > 0.5 else { break }
                top -= miss
                scroll(top, geometry.rowPitch(target) - geometry.spacing)
                try? await Task.sleep(for: .milliseconds(32))
            }
            let actualY = gridRowY(columns: target)
            if abs(actualY - anchorRowY) > 0.5 {
                withAnimation(.smooth(duration: 0.15)) { anchorRowY = actualY }
                try? await Task.sleep(for: .milliseconds(180))
            }
            // The real grid is now exactly underneath. Fading covers what the overlay's
            // cells leave out.
            phase = .fadingOut
            try? await Task.sleep(for: .milliseconds(150))
            phase = .idle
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
                #if os(iOS)
                // Not on macOS, where this removes the scroll bar: if it is always shown,
                // the grid moves sideways when it goes and again when it returns. The grid
                // is hidden during a pinch, and settling corrects any scrolling.
                .scrollDisabled(session.phase == .pinching || session.phase == .settling)
                #else
                // Moving the hidden grid would flash a scroll bar that fades in over the
                // content. That kind takes no space, so it can go without moving anything.
                .scrollIndicators(
                    session.phase != .idle && NSScroller.preferredScrollerStyle == .overlay ? .hidden : .automatic
                )
                #endif
                .modifier(GridScrollRangeModifier(session: session))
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
                if session.phase == .settling {
                    session.resume(magnification: value.magnification)
                } else if session.phase == .idle {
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

/// Reports how far the grid can scroll. Without it (before iOS 18 and macOS 15) a pinch
/// at the very top or bottom ends with a small correction.
private struct GridScrollRangeModifier: ViewModifier {
    let session: GridZoomSession

    func body(content: Content) -> some View {
        if #available(iOS 18, macOS 15, *) {
            content.onScrollGeometryChange(for: GridScrollRange.self) { geometry in
                GridScrollRange(
                    offset: geometry.contentOffset.y,
                    minimum: -geometry.contentInsets.top,
                    // `containerSize` leaves out the insets.
                    maximum: geometry.contentSize.height - geometry.containerSize.height - geometry.contentInsets.top
                )
            } action: { _, range in
                session.scrollRange = range
            }
        } else {
            content
        }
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
