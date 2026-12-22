import Foundation

@main
private struct ResizeOfferTests {
    static func main() {
        let landscape = AdaptiveRequest(size: CGSize(width: 800, height: 500), longEdge: 1280, followsViewport: true)!
        let portrait = AdaptiveRequest(size: CGSize(width: 500, height: 800), longEdge: 1280, followsViewport: true)!
        var rows = 0
        // Every combination. The button is there in one situation only.
        for display in [UInt32(7), nil] {
            for request in [landscape, portrait, nil] {
                for applied in [landscape, nil] {
                    for resizing in [false, true] {
                        for monitor in [false, true] {
                            for ready in [false, true] {
                                let expected = ready && !monitor && !resizing && display != nil
                                    && (request == portrait || request == landscape && applied == nil)
                                precondition(ResizeOffer.visible(display: display, request: request, applied: applied,
                                                                 resizing: resizing, monitorAttached: monitor,
                                                                 ready: ready) == expected)
                                rows += 1
                            }
                        }
                    }
                }
            }
        }
        // Turning a phone and opening the keyboard change the shape. A safe
        // area that moves by a fraction of a point does not.
        func shape(_ width: Double, _ height: Double) -> AdaptiveRequest? {
            AdaptiveRequest(size: CGSize(width: width, height: height), longEdge: 1280, followsViewport: true)
        }
        func offered(_ request: AdaptiveRequest?, over applied: AdaptiveRequest?) -> Bool {
            ResizeOffer.visible(display: 7, request: request, applied: applied, resizing: false,
                                monitorAttached: false, ready: true)
        }
        precondition(offered(shape(844, 285), over: shape(390, 700)))
        precondition(offered(shape(390, 410), over: shape(390, 700)))
        precondition(!offered(shape(390.3, 700.2), over: shape(390, 700)))
        // A fixed 16:10 desktop never depends on the viewer, only on its size.
        func fixed(_ width: Double, _ height: Double, _ edge: Int) -> AdaptiveRequest? {
            AdaptiveRequest(size: CGSize(width: width, height: height), longEdge: edge, followsViewport: false)
        }
        precondition(!offered(fixed(844, 390, 1280), over: fixed(390, 844, 1280)))
        precondition(offered(fixed(390, 844, 960), over: fixed(390, 844, 1280)))
        print("Resize offer passed \(rows) combinations, rotation, keyboard and fixed shapes")
    }
}
