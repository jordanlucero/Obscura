import SwiftUI

extension AnyTransition {
    /// One view giving way to another the way SF Symbols replace each other "down-up": the old one shrinks and blurs away while the new one grows out of the same spot.
    ///
    /// Meant to be driven by a bouncy animation, which carries the new view a little past its size before it settles. The system's own blur-replace scales too little for that to show, so this scales further.
    static var symbolReplace: AnyTransition {
        AnyTransition(.blurReplace(.downUp)).combined(with: .scale(scale: 0.5))
    }
}
