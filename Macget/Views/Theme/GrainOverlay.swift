import SwiftUI
import CoreGraphics

/// Fine film grain over the window and the hero card: a 180×180 tile of value
/// noise, generated once from a fixed seed and tiled, at `grainOpacity`.
///
/// Hidden under Increase Contrast. Never hit-tests.
struct GrainOverlay: View {
    @Environment(\.theme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast
    var opacityScale: Double = 1

    var body: some View {
        if contrast != .increased, let tile = Self.tile {
            Image(decorative: tile, scale: 2)
                .resizable(resizingMode: .tile)
                .opacity(theme.grainOpacity * opacityScale)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// Two octaves of smoothed value noise plus a little per-pixel jitter
    /// (the dither that stops the 6.5% layer from banding), from a fixed seed.
    static let tile: CGImage? = {
        let size = 360                        // 180 pt at 2x
        var rng = SplitMix64(seed: 0x6D6F6F6E68617A65)
        func lattice(_ n: Int) -> [Double] { (0..<(n * n)).map { _ in Double(rng.next() % 1000) / 1000 } }
        func sample(_ grid: [Double], _ n: Int, _ x: Double, _ y: Double) -> Double {
            let fx = x * Double(n) / Double(size), fy = y * Double(n) / Double(size)
            let x0 = Int(fx) % n, y0 = Int(fy) % n, x1 = (x0 + 1) % n, y1 = (y0 + 1) % n
            let tx = fx - floor(fx), ty = fy - floor(fy)
            let sx = tx * tx * (3 - 2 * tx), sy = ty * ty * (3 - 2 * ty)
            let a = grid[y0 * n + x0] + (grid[y0 * n + x1] - grid[y0 * n + x0]) * sx
            let b = grid[y1 * n + x0] + (grid[y1 * n + x1] - grid[y1 * n + x0]) * sx
            return a + (b - a) * sy
        }
        let n1 = 180, n2 = 90
        let g1 = lattice(n1), g2 = lattice(n2)
        var pixels = [UInt8](repeating: 0, count: size * size)
        for y in 0..<size {
            for x in 0..<size {
                let v = 0.55 * sample(g1, n1, Double(x), Double(y))
                    + 0.30 * sample(g2, n2, Double(x), Double(y))
                    + 0.15 * Double(rng.next() % 1000) / 1000
                pixels[y * size + x] = UInt8(max(0, min(255, v * 255)))
            }
        }
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: size,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }()
}

/// Deterministic PRNG, so the grain is identical on every launch.
private struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
