import Foundation

@main
private struct AdaptiveRequestTests {
    static func main() {
        for edge in AdaptiveRequest.sizes {
            func request(_ w: Double, _ h: Double, follow: Bool = true) -> AdaptiveRequest? {
                AdaptiveRequest(size: CGSize(width: w, height: h), longEdge: edge, followsViewport: follow)
            }
            precondition(request(0, 20) == nil && request(250, .infinity) == nil)
            precondition(request(.nan, 200) == nil)
            let landscape = request(1024, 768)!
            let portrait = request(768, 1024)!
            precondition(landscape.aspect * portrait.aspect == 1)
            precondition(landscape.longEdge == edge && portrait.longEdge == edge)
            precondition(request(480, 240, follow: false)?.aspect == 1.6)
            precondition(request(800, 800)?.aspect == 1)
            precondition(request(100, 1050)?.points == "480 × \(edge)")
            precondition(request(1050, 100)?.points == "\(edge) × 480")
            precondition(request(1024.2, 768.3) == landscape)
        }
        print("Adaptive viewer geometry passed")
    }
}
