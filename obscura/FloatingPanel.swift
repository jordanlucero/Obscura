import SwiftUI

// MARK: - Placement Model

/// Key positions a floating panel prefers to rest in, expressed as a fraction of its travel
/// inside the safe area (so they resolve correctly at any container size).
enum FloatingPanelDock: CaseIterable {
    case topLeft, top, topRight
    case bottomLeft, bottom, bottomRight

    var unitPoint: UnitPoint {
        switch self {
        case .topLeft:     UnitPoint(x: 0, y: 0)
        case .top:         UnitPoint(x: 0.5, y: 0)
        case .topRight:    UnitPoint(x: 1, y: 0)
        case .bottomLeft:  UnitPoint(x: 0, y: 1)
        case .bottom:      UnitPoint(x: 0.5, y: 1)
        case .bottomRight: UnitPoint(x: 1, y: 1)
        }
    }
}

/// Where a floating panel rests when it isn't being dragged. Nothing here is an absolute
/// coordinate — placements are resolved against the current container on every layout, which
/// is what keeps the panel on screen through window resizes.
enum FloatingPanelPlacement: Equatable {
    case docked(FloatingPanelDock)
    /// A spot the user chose, stored as a 0...1 fraction of the panel's available travel.
    /// `extendsOutsideSafeArea` means the travel is measured against the whole container
    /// rather than its safe area.
    case free(UnitPoint, extendsOutsideSafeArea: Bool)
}

/// A fold (or other divider) crossing the panel's container, in the container's coordinate space.
/// Mirrors SwiftUI's `ReservedRegion`, which only the iOS SDK has so far (iOS 27.1+).
struct FloatingPanelDivision: Equatable {
    /// The fold plus the clearance the system asks interactive content to keep around it.
    var frame: CGRect
    /// How much of `frame` on each side is that clearance rather than the fold itself.
    var margins = EdgeInsets()

    /// The fold alone, without its clearance.
    var foldFrame: CGRect {
        CGRect(
            x: frame.minX + margins.leading,
            y: frame.minY + margins.top,
            width: max(frame.width - margins.leading - margins.trailing, 0),
            height: max(frame.height - margins.top - margins.bottom, 0)
        )
    }
}

// MARK: - Floating Panel

/// Overlays `content` as a draggable panel that snaps to docks, can be dropped freely, and is
/// always kept fully inside the container. Sizes come from the enclosing container's geometry
/// and safe area insets (never the screen), so it adapts to any window size.
///
/// On a foldable, the panel never sits on or crosses an active fold: if one divides the
/// container, the panel is confined to the side named by `verticalEdge` / `horizontalEdge`.
struct FloatingPanel<Content: View>: View {
    /// Side of a horizontal fold (halves stacked top and bottom) the panel keeps to.
    var verticalEdge: VerticalEdge = .bottom
    /// Side of a vertical fold (halves side by side) the panel keeps to.
    var horizontalEdge: HorizontalEdge = .trailing
    @ViewBuilder var content: Content

    @Environment(\.layoutDirection) private var layoutDirection
    @State private var placement: FloatingPanelPlacement = .docked(.bottom)
    @State private var naturalSize: CGSize = .zero
    @State private var dragTranslation: CGSize?
    /// Resets automatically when the gesture ends *or* is cancelled by the system.
    @GestureState private var isDragging = false

    var body: some View {
        // Two readers: the outer one stays inside the safe area to learn its insets (a reader
        // that ignores the safe area reports none), and the inner one spans the whole
        // container. Everything below works in the inner reader's coordinate space.
        GeometryReader { safeAreaProxy in
            GeometryReader { proxy in
                let layout = FloatingPanelLayout(
                    containerSize: proxy.size,
                    safeAreaInsets: safeAreaProxy.safeAreaInsets,
                    divisions: activeDivisions(in: proxy),
                    keepsBelowFold: verticalEdge == .bottom,
                    keepsRightOfFold: (horizontalEdge == .trailing) == (layoutDirection == .leftToRight),
                    naturalSize: naturalSize
                )

                content
                    .environment(\.layoutDirection, layoutDirection)
                    .fixedSize()
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { naturalSize = $0 }
                    .scaleEffect(layout.scale)
                    .gesture(dragGesture(layout: layout))
                    .position(currentCenter(layout: layout))
                    // Glide to the new spot when a fold starts or stops confining the panel
                    // (but track plain container resizes immediately).
                    .animation(.snappy, value: layout.foldConfinement)
                    .opacity(naturalSize == .zero ? 0 : 1) // avoid a one-frame jump before measuring
                    .onChange(of: isDragging) { _, dragging in
                        // Cancelled drags never reach onEnded — settle from the last known position.
                        if !dragging, let translation = dragTranslation {
                            settle(translation: translation, predictedTranslation: translation, velocity: .zero, layout: layout)
                        }
                    }
            }
            .ignoresSafeArea()
        }
        // Drags and fold frames are physical, so the container always lays out left-to-right;
        // `content` gets its real layout direction back above.
        .environment(\.layoutDirection, .leftToRight)
    }

    /// Folds currently dividing this container. `GeometryProxy.reservedRegions` is the only
    /// way to learn where a fold is — there is no "top display"/"bottom display" API.
    private func activeDivisions(in proxy: GeometryProxy) -> [FloatingPanelDivision] {
        #if os(iOS)
        if #available(iOS 27.1, *) {
            // A flat device still reports its fold, as an inactive zero-width region — skip it.
            return proxy.reservedRegions(kind: .division, layoutDirectionBehavior: .fixed)
                .filter(\.isActive)
                .map { FloatingPanelDivision(frame: $0.frame, margins: $0.margins) }
        }
        #endif
        return []
    }

    private func currentCenter(layout: FloatingPanelLayout) -> CGPoint {
        let resting = layout.center(for: placement)
        guard let dragTranslation else { return resting }
        return layout.fullRange.clamping(resting + dragTranslation)
    }

    // MARK: Drag

    private func dragGesture(layout: FloatingPanelLayout) -> some Gesture {
        // Global space: the panel moves under the finger, so its local space isn't stable.
        // minimumDistance keeps taps on the panel's own controls from being read as drags.
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($isDragging) { _, state, _ in state = true }
            .onChanged { dragTranslation = $0.translation }
            .onEnded { value in
                guard dragTranslation != nil else { return }
                settle(
                    translation: value.translation,
                    predictedTranslation: value.predictedEndTranslation,
                    velocity: value.velocity,
                    layout: layout
                )
            }
    }

    private func settle(
        translation: CGSize,
        predictedTranslation: CGSize,
        velocity: CGSize,
        layout: FloatingPanelLayout
    ) {
        let start = layout.center(for: placement)
        let released = layout.fullRange.clamping(start + translation)
        let nearest = layout.nearestDock(to: released)

        let newPlacement: FloatingPanelPlacement
        if hypot(velocity.width, velocity.height) > FloatingPanelLayout.flickSpeed {
            // Flick: throw the panel to the dock it's heading toward.
            newPlacement = .docked(layout.nearestDock(to: start + predictedTranslation).dock)
        } else if layout.extendsOutsideSafeArea(released) {
            // Deliberately set down past the safe area: honor it.
            newPlacement = .free(layout.fullRange.unitPoint(for: released), extendsOutsideSafeArea: true)
        } else if nearest.distance < FloatingPanelLayout.snapDistance {
            newPlacement = .docked(nearest.dock)
        } else {
            newPlacement = .free(layout.safeRange.unitPoint(for: released), extendsOutsideSafeArea: false)
        }

        withAnimation(.snappy) {
            placement = newPlacement
            dragTranslation = nil
        }
    }
}

// MARK: - Layout Math

/// Resolves placements to panel-center points in the (safe-area-ignoring) container's space.
private struct FloatingPanelLayout {
    /// Gap kept between a docked/safe panel and the safe area's edges.
    static let dockMargin: CGFloat = 16
    /// Gap kept from the container's true edges when the user places the panel past the safe area.
    static let edgeMargin: CGFloat = 4
    /// How close to a dock a drop needs to be to snap to it.
    static let snapDistance: CGFloat = 64
    /// Release speed (pt/s) above which a drag counts as a flick toward a dock.
    static let flickSpeed: CGFloat = 800
    /// How far past the safe area a drop must reach to count as intentional.
    static let safeAreaTolerance: CGFloat = 8
    static let minimumScale: CGFloat = 0.5
    /// The preferred side of a fold is only used if it's at least this long across the fold;
    /// otherwise the panel takes whichever side is larger.
    static let minimumFoldSideLength: CGFloat = 120

    /// Scale applied so the panel still fits when the container is narrower than its content.
    let scale: CGFloat
    /// Valid panel centers while respecting the safe area (with `dockMargin`).
    let safeRange: CGRect
    /// Valid panel centers anywhere in the container (with `edgeMargin`).
    let fullRange: CGRect
    /// Panel centers for which the panel sits entirely within the safe area.
    private let safeAreaLimit: CGRect
    /// The container edges a fold has pulled in. Empty when no fold confines the panel.
    let foldConfinement: [Edge]

    init(
        containerSize: CGSize,
        safeAreaInsets: EdgeInsets,
        divisions: [FloatingPanelDivision],
        keepsBelowFold: Bool,
        keepsRightOfFold: Bool,
        naturalSize: CGSize
    ) {
        // `container` is the hard limit for the panel; `safeArea` is where it prefers to stay.
        var container = CGRect(origin: .zero, size: containerSize)
        var safeArea = CGRect(
            x: safeAreaInsets.leading,
            y: safeAreaInsets.top,
            width: max(containerSize.width - safeAreaInsets.leading - safeAreaInsets.trailing, 0),
            height: max(containerSize.height - safeAreaInsets.top - safeAreaInsets.bottom, 0)
        )

        // Keep to one side of every fold. The fold itself is off limits; the clearance around
        // it is treated like safe area (docks avoid it, a deliberate drop may enter it).
        var foldConfinement: [Edge] = []
        for division in divisions {
            let fold = division.foldFrame
            let clearance = division.frame
            // The side of the container to keep, the edge the fold pulls in, and where the
            // fold's clearance ends on that side.
            let kept: (side: CGRect, edge: Edge, clearanceLimit: CGFloat)
            if clearance.width >= clearance.height {
                // Horizontal fold: halves stacked top and bottom.
                let above = container.trimming(.bottom, to: fold.minY)
                let below = container.trimming(.top, to: fold.maxY)
                kept = Self.keepsFirstSide(above.height, over: below.height, firstIsPreferred: !keepsBelowFold)
                    ? (above, .bottom, clearance.minY)
                    : (below, .top, clearance.maxY)
            } else {
                // Vertical fold: halves side by side.
                let left = container.trimming(.trailing, to: fold.minX)
                let right = container.trimming(.leading, to: fold.maxX)
                kept = Self.keepsFirstSide(left.width, over: right.width, firstIsPreferred: !keepsRightOfFold)
                    ? (left, .trailing, clearance.minX)
                    : (right, .leading, clearance.maxX)
            }
            let keptSafeArea = safeArea.trimming(kept.edge, to: kept.clearanceLimit)
            if kept.side != container || keptSafeArea != safeArea {
                foldConfinement.append(kept.edge)
            }
            container = kept.side
            safeArea = keptSafeArea
        }
        self.foldConfinement = foldConfinement

        var scale: CGFloat = 1
        if naturalSize.width > 0, naturalSize.height > 0 {
            scale = min(
                1,
                (safeArea.width - Self.dockMargin * 2) / naturalSize.width,
                (safeArea.height - Self.dockMargin * 2) / naturalSize.height
            )
        }
        self.scale = max(scale, Self.minimumScale)
        let size = CGSize(width: naturalSize.width * self.scale, height: naturalSize.height * self.scale)

        safeRange = Self.centerRange(in: safeArea, margin: Self.dockMargin, panelSize: size)
        fullRange = Self.centerRange(in: container, margin: Self.edgeMargin, panelSize: size)
        safeAreaLimit = Self.centerRange(in: safeArea, margin: 0, panelSize: size)
    }

    /// Whether to keep the first of a fold's two sides, given each side's length across the fold.
    private static func keepsFirstSide(_ first: CGFloat, over second: CGFloat, firstIsPreferred: Bool) -> Bool {
        let (preferred, other) = firstIsPreferred ? (first, second) : (second, first)
        let usesPreferred = preferred >= minimumFoldSideLength || preferred >= other
        return usesPreferred == firstIsPreferred
    }

    /// The centers a panel can take while staying inside `rect`. Collapses to the midline on
    /// any axis where the panel doesn't fit, which centers it there.
    private static func centerRange(in rect: CGRect, margin: CGFloat, panelSize: CGSize) -> CGRect {
        rect.insetBy(
            dx: min(margin + panelSize.width / 2, rect.width / 2),
            dy: min(margin + panelSize.height / 2, rect.height / 2)
        )
    }

    func center(for placement: FloatingPanelPlacement) -> CGPoint {
        switch placement {
        case .docked(let dock):
            safeRange.point(at: dock.unitPoint)
        case .free(let unitPoint, let extendsOutsideSafeArea):
            (extendsOutsideSafeArea ? fullRange : safeRange).point(at: unitPoint)
        }
    }

    func nearestDock(to point: CGPoint) -> (dock: FloatingPanelDock, distance: CGFloat) {
        FloatingPanelDock.allCases
            .map { dock in
                let center = safeRange.point(at: dock.unitPoint)
                return (dock: dock, distance: hypot(center.x - point.x, center.y - point.y))
            }
            .min { $0.distance < $1.distance }!
    }

    func extendsOutsideSafeArea(_ center: CGPoint) -> Bool {
        let t = Self.safeAreaTolerance
        return center.x < safeAreaLimit.minX - t || center.x > safeAreaLimit.maxX + t
            || center.y < safeAreaLimit.minY - t || center.y > safeAreaLimit.maxY + t
    }
}

private extension CGRect {
    func point(at unitPoint: UnitPoint) -> CGPoint {
        CGPoint(x: minX + unitPoint.x * width, y: minY + unitPoint.y * height)
    }

    func unitPoint(for point: CGPoint) -> UnitPoint {
        let clamped = clamping(point)
        return UnitPoint(
            x: width > 0 ? (clamped.x - minX) / width : 0.5,
            y: height > 0 ? (clamped.y - minY) / height : 0.5
        )
    }

    func clamping(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, minX), maxX), y: min(max(point.y, minY), maxY))
    }

    /// Pulls one edge inward to `value` (never outward), leaving the others where they are.
    /// Leading/trailing are left/right — this file works in physical coordinates.
    func trimming(_ edge: Edge, to value: CGFloat) -> CGRect {
        var (x0, y0, x1, y1) = (minX, minY, maxX, maxY)
        switch edge {
        case .top:      y0 = min(max(y0, value), y1)
        case .bottom:   y1 = max(min(y1, value), y0)
        case .leading:  x0 = min(max(x0, value), x1)
        case .trailing: x1 = max(min(x1, value), x0)
        }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
}

private func + (point: CGPoint, translation: CGSize) -> CGPoint {
    CGPoint(x: point.x + translation.width, y: point.y + translation.height)
}
