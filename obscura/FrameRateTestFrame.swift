#if DEBUG
import SwiftUI

/// One frame of the debug camera's frame rate test: the still debug image with the frame's number, a clock, and a bar that crosses the picture every two seconds.
///
/// It's there for judging the feed on Apple Watch. Numbers that get skipped are frames that never arrived, a bar that jumps is an uneven frame rate, and the Watch's clock read next to the iPhone's is the delay between them.
struct FrameRateTestFrame: View {
    let number: Int
    let elapsed: Duration

    private static let barWidth = 16.0

    var body: some View {
        Image(CameraManager.debugPreviewFeedImageName)
            .overlay {
                GeometryReader { proxy in
                    Rectangle()
                        .fill(.white)
                        .frame(width: Self.barWidth)
                        .offset(x: barProgress * (proxy.size.width - Self.barWidth))
                }
            }
            .overlay {
                VStack(spacing: 0) {
                    Text(number, format: .number.grouping(.never))
                        .font(.system(size: 260, weight: .bold, design: .rounded))
                    Text(elapsed, format: .time(pattern: .minuteSecond(padMinuteToLength: 2, fractionalSecondsLength: 2)))
                        .font(.system(size: 110, weight: .semibold, design: .rounded))
                }
                .monospacedDigit()
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.6), radius: 12)
            }
    }

    /// How far across the picture the bar is, 0...1.
    private var barProgress: Double {
        let (seconds, attoseconds) = elapsed.components
        return (Double(seconds % 2) + Double(attoseconds) / 1e18) / 2
    }

    /// The frame drawn at the debug image's own size.
    var image: CGImage? {
        let renderer = ImageRenderer(content: self)
        renderer.scale = 1
        return renderer.cgImage
    }
}
#endif
