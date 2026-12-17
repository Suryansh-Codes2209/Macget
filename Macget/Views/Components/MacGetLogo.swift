import SwiftUI

/// The app icon, drawn natively for the sidebar, the empty state and anywhere
/// else the mark appears inside the app. Same geometry as
/// `Resources/Branding/macget-icon.svg` (and `-small.svg` at 40 pt and below,
/// where the three streams sit wider apart so they stay distinct).
struct MacGetLogo: View {
    var size: CGFloat = 22

    /// Ground stops, top to bottom. Lifted at the top so the tile still
    /// separates from a black or #1e1e1e desktop.
    static let ground: [(UInt32, Double)] = [(0x4A4A56, 0), (0x24242B, 0.55), (0x1A1A1F, 1)]

    var body: some View {
        Canvas { context, canvasSize in
            let s = canvasSize.width / 1024
            context.scaleBy(x: s, y: s)
            let tile = Path(roundedRect: CGRect(x: 0, y: 0, width: 1024, height: 1024),
                            cornerRadius: 230, style: .continuous)
            context.drawLayer { layer in
                layer.clip(to: tile)
                let full = Path(CGRect(x: 0, y: 0, width: 1024, height: 1024))
                layer.fill(full, with: .linearGradient(
                    Gradient(stops: Self.ground.map { .init(color: Color(hex: $0.0), location: $0.1) }),
                    startPoint: CGPoint(x: 512, y: 0), endPoint: CGPoint(x: 512, y: 1024)))
                layer.fill(full, with: .radialGradient(
                    Gradient(stops: [.init(color: Color(hex: 0xF3F2EE, opacity: 0.30), location: 0),
                                     .init(color: Color(hex: 0xF3F2EE, opacity: 0.04), location: 0.6),
                                     .init(color: Color(hex: 0xF3F2EE, opacity: 0), location: 1)]),
                    center: CGPoint(x: 512, y: -100), startRadius: 0, endRadius: 780))
                layer.fill(full, with: .radialGradient(
                    Gradient(colors: [Color(hex: 0x2440E6, opacity: 0.58), Color(hex: 0x2440E6, opacity: 0)]),
                    center: CGPoint(x: 900, y: -120), startRadius: 0, endRadius: 700))

                let small = size <= 40
                let xs: [CGFloat] = small ? [282, 458, 634] : [320, 464, 608]
                let w: CGFloat = small ? 108 : 96
                let white = GraphicsContext.Shading.linearGradient(
                    Gradient(colors: [Color(hex: 0xFFFFFF), Color(hex: 0xECEBE6)]),
                    startPoint: CGPoint(x: 512, y: 216), endPoint: CGPoint(x: 512, y: 862))
                let blue = GraphicsContext.Shading.linearGradient(
                    Gradient(stops: [.init(color: Color(hex: 0x8FA2FF), location: 0),
                                     .init(color: Color(hex: 0xF6F5F2), location: 0.8)]),
                    startPoint: CGPoint(x: 512, y: 216), endPoint: CGPoint(x: 512, y: 606))
                func stream(_ x: CGFloat, _ y: CGFloat, _ h: CGFloat) -> Path {
                    Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: w / 2)
                }
                layer.fill(stream(xs[0], 266, 340), with: white)
                layer.fill(stream(xs[1], 216, 390), with: blue)
                layer.fill(stream(xs[2], 296, 310), with: white)
                var head = Path()
                head.move(to: CGPoint(x: 250, y: 556))
                head.addLine(to: CGPoint(x: 774, y: 556))
                head.addQuadCurve(to: CGPoint(x: 783.3, y: 577.7), control: CGPoint(x: 804, y: 556))
                head.addLine(to: CGPoint(x: 540, y: 834))
                head.addQuadCurve(to: CGPoint(x: 484, y: 834), control: CGPoint(x: 512, y: 862))
                head.addLine(to: CGPoint(x: 240.7, y: 577.7))
                head.addQuadCurve(to: CGPoint(x: 250, y: 556), control: CGPoint(x: 220, y: 556))
                head.closeSubpath()
                layer.fill(head, with: white)
            }
            // Rim light, at least half a point at any size.
            let rim = max(3, 0.5 / s)
            context.stroke(Path(roundedRect: CGRect(x: rim / 2, y: rim / 2, width: 1024 - rim, height: 1024 - rim),
                                cornerRadius: 230 - rim / 2, style: .continuous),
                           with: .color(.white.opacity(0.28)), lineWidth: rim)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

#Preview("Logo") {
    HStack(spacing: 20) {
        MacGetLogo(size: 16); MacGetLogo(size: 22); MacGetLogo(size: 44); MacGetLogo(size: 72); MacGetLogo(size: 160)
    }
    .padding(30)
}
