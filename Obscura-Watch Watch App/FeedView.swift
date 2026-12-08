import SwiftUI

/// The live view feed, zoomed with the Digital Crown and panned with a finger.
///
/// At its smallest the whole frame fits the display. Zooming keeps whatever is in the middle of the display there. A drag past the edge of the frame stretches and springs back, and a flick carries on before it settles, the way a photo does in Photos. A double tap zooms in on the tapped spot, or back out.
struct FeedView: View {
    let image: CGImage
    var isMirrored = false
    /// The longer side, in pixels, the feed is drawn at, so the iPhone can be asked for frames no bigger than they need to be.
    @Binding var maxPixelSize: Int
    /// A single tap. (A double tap zooms.)
    var onTap: () -> Void

    /// 1 is the whole frame fitting the display.
    @State private var zoom = 1.0
    /// How far the zoomed feed has been moved from the middle of the display.
    @State private var offset = CGSize.zero
    /// Where `offset` was when the drag under way began.
    @GestureState private var dragStart: CGSize?
    @FocusState private var isFocused: Bool
    @Environment(\.displayScale) private var displayScale

    private static let maxZoom = 4.0
    /// Frames are asked for at three quarters of the display's resolution. On a display this small the softness is slight, and the frames are little more than half the size, so more of them arrive each second.
    private static let frameDetail = 0.75
    /// Zooming in asks for sharper frames, but only up to this zoom; past it the feed is enlarged instead. Sharper frames are bigger, and bigger frames arrive less often.
    private static let sharpestZoom = 1.5
    /// How the feed comes to rest after a flick, a stretch past the edge, or a double tap.
    private static let settle = Animation.spring(duration: 0.25, bounce: 0.12)

    var body: some View {
        GeometryReader { proxy in
            let layout = Layout(container: proxy.size, image: CGSize(width: image.width, height: image.height))
            Image(decorative: image, scale: 1)
                .resizable()
                .scaleEffect(x: isMirrored ? -1 : 1)
                .frame(width: layout.fitted.width, height: layout.fitted.height)
                .scaleEffect(zoom)
                .offset(offset)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .contentShape(.rect)
                .gesture(pan(layout))
                .onTapGesture(count: 2) { location in
                    toggleZoom(at: location, layout)
                }
                .onTapGesture(perform: onTap)
                .focusable()
                .focused($isFocused)
                .digitalCrownRotation(
                    zoomBinding(layout),
                    from: 1,
                    through: Self.maxZoom,
                    sensitivity: .medium,
                    isContinuous: false,
                    isHapticFeedbackEnabled: true
                )
                .onChange(of: pixelSize(layout), initial: true) { _, pixelSize in
                    maxPixelSize = pixelSize
                }
        }
        .ignoresSafeArea()
        .onAppear { isFocused = true }
    }

    // MARK: - Zoom

    /// The crown's value. Setting it scales the pan along with the zoom, which is what keeps the middle of the display in place.
    private func zoomBinding(_ layout: Layout) -> Binding<Double> {
        Binding {
            zoom
        } set: { newZoom in
            let scale = newZoom / zoom
            offset = layout.clamped(CGSize(width: offset.width * scale, height: offset.height * scale), zoom: newZoom)
            zoom = newZoom
        }
    }

    /// Zooms in on the tapped spot until the feed covers the display, or back out to the whole frame.
    private func toggleZoom(at location: CGPoint, _ layout: Layout) {
        let newZoom = zoom < 1.1 ? layout.fillZoom : 1
        // The tapped spot, measured from the feed's center at zoom 1. It ends up in the middle of the display, as far as the edges allow.
        let spot = CGSize(
            width: (location.x - layout.container.width / 2 - offset.width) / zoom,
            height: (location.y - layout.container.height / 2 - offset.height) / zoom
        )
        withAnimation(Self.settle) {
            zoom = newZoom
            offset = layout.clamped(CGSize(width: -spot.width * newZoom, height: -spot.height * newZoom), zoom: newZoom)
        }
    }

    /// The longer side of the feed as drawn, in pixels.
    private func pixelSize(_ layout: Layout) -> Int {
        let detail = Self.frameDetail * min(max(zoom, 1), Self.sharpestZoom)
        return Int(max(layout.fitted.width, layout.fitted.height) * displayScale * detail)
    }

    // MARK: - Pan

    private func pan(_ layout: Layout) -> some Gesture {
        DragGesture()
            .updating($dragStart) { _, dragStart, _ in
                dragStart = dragStart ?? offset
            }
            .onChanged { drag in
                guard let dragStart else { return }
                let limit = layout.panLimit(zoom: zoom)
                // Keeping track of the velocity lets the spring on release carry on at the finger's speed.
                var transaction = Transaction()
                transaction.tracksVelocity = true
                withTransaction(transaction) {
                    offset = CGSize(
                        width: Self.stretched(dragStart.width + drag.translation.width, limit: limit.width),
                        height: Self.stretched(dragStart.height + drag.translation.height, limit: limit.height)
                    )
                }
            }
            .onEnded { drag in
                // A flick coasts as far as it would have carried, and stops at the edge of the frame.
                let coast = CGSize(
                    width: drag.predictedEndTranslation.width - drag.translation.width,
                    height: drag.predictedEndTranslation.height - drag.translation.height
                )
                withAnimation(Self.settle) {
                    offset = layout.clamped(CGSize(width: offset.width + coast.width, height: offset.height + coast.height), zoom: zoom)
                }
            }
    }

    /// Past its limit a drag still moves the feed, but less and less: the stretch at the edge of a scroll view.
    private static func stretched(_ value: Double, limit: Double) -> Double {
        let excess = abs(value) - limit
        guard excess > 0 else { return value }
        let give = 50.0 // the farthest it stretches, in points
        return (limit + give * excess / (give + excess)) * (value < 0 ? -1 : 1)
    }
}

// MARK: - Layout

/// The sizes zooming and panning are worked out from.
private struct Layout {
    let container: CGSize
    /// The feed at zoom 1: as large as fits the display.
    let fitted: CGSize

    init(container: CGSize, image: CGSize) {
        let scale = min(container.width / image.width, container.height / image.height)
        self.container = container
        fitted = CGSize(width: image.width * scale, height: image.height * scale)
    }

    /// The zoom at which the feed covers the display.
    var fillZoom: Double {
        max(container.width / fitted.width, container.height / fitted.height)
    }

    /// How far the feed can move from the middle at a zoom before one of its edges comes into view.
    func panLimit(zoom: Double) -> CGSize {
        CGSize(
            width: max(0, (fitted.width * zoom - container.width) / 2),
            height: max(0, (fitted.height * zoom - container.height) / 2)
        )
    }

    func clamped(_ offset: CGSize, zoom: Double) -> CGSize {
        let limit = panLimit(zoom: zoom)
        return CGSize(
            width: min(max(offset.width, -limit.width), limit.width),
            height: min(max(offset.height, -limit.height), limit.height)
        )
    }
}
