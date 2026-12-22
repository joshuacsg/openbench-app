import SwiftUI

/// Trackpad mode while the room display is held. The bar takes its own height
/// first, so it never covers the only picture the person can steer by.
struct RoomHoldPad<Bar: View, Preview: View, Pad: View>: View {
    var held: Bool
    /// Clears the collapsed controls, which float over the top of the screen.
    var barInset: CGFloat = 0
    @ViewBuilder var bar: Bar
    @ViewBuilder var preview: Preview
    @ViewBuilder var pad: Pad

    var body: some View {
        VStack(spacing: 8) {
            if held {
                bar.padding(.top, barInset).fixedSize(horizontal: false, vertical: true)
            }
            GeometryReader { rest in
                VStack(spacing: 8) {
                    if held { preview.frame(height: rest.size.height * 0.55) }
                    pad
                }
            }
        }
    }
}
