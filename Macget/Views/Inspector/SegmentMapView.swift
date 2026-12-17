import SwiftUI

/// The file drawn as its work-stealing pieces, in file order: one small square
/// per piece, as in the mockup.
///
/// This is the answer to "is it actually downloading in parts?". Squares fill
/// in blue as pieces land; the ones a worker holds right now are a fainter
/// blue, filled to how far they've got; the rest are the empty track.
///
/// Which network link carried each piece isn't recorded by the engine, so the
/// squares don't claim it. When several links carry the download, the legend
/// gives their real shares instead.
///
/// Drawn in a `Canvas`: up to 512 squares that redraw several times a second is
/// a lot of view identity for a plain grid.
struct SegmentMapView: View {
    @Environment(\.theme) private var theme
    let segments: [SegmentInfo]
    /// Per-link share of this download, shown in the legend when two or more.
    var links: [LinkStat] = []

    static let cell: CGFloat = 6
    static let gap: CGFloat = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Canvas { context, size in draw(in: &context, size: size) }
                .frame(width: Self.width(columns: columns), height: height)
            legend
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Map of the file")
        .accessibilityValue("\(completed) of \(segments.count) parts downloaded")
    }

    static func width(columns: Int) -> CGFloat { CGFloat(columns) * (cell + gap) - gap }

    /// Up to 64 squares a row, as in the mockup; fewer pieces make one short row.
    private var columns: Int { max(1, min(64, segments.count)) }

    private var height: CGFloat {
        let rows = Int(ceil(Double(max(1, segments.count)) / Double(columns)))
        return CGFloat(rows) * (Self.cell + Self.gap) - Self.gap
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let cols = columns
        let step = Self.cell + Self.gap
        for (i, segment) in segments.enumerated() {
            let rect = CGRect(x: CGFloat(i % cols) * step, y: CGFloat(i / cols) * step,
                              width: Self.cell, height: Self.cell)
            guard rect.maxY <= size.height + 0.5 else { break }
            let square = Path(roundedRect: rect, cornerRadius: 1)
            context.fill(square, with: .color(theme.cell))
            if segment.isComplete {
                context.fill(square, with: .color(theme.blueInk))
            } else if segment.fractionComplete > 0 {
                let part = CGRect(x: rect.minX, y: rect.minY,
                                  width: rect.width * segment.fractionComplete, height: rect.height)
                context.fill(Path(part), with: .color(theme.blueInk.opacity(segment.isActive ? 0.45 : 0.3)))
            }
        }
    }

    // MARK: Legend

    private var legend: some View {
        let moving = links.filter { $0.speedBytesPerSec > 0 || $0.bytesThisSession > 0 }
        let total = moving.reduce(Int64(0)) { $0 + $1.bytesThisSession }
        let shares = moving.count >= 2 && total > 0
            ? "  ·  " + moving.map { "\(PlainLinks.shortName($0.displayName)) \(Int((Double($0.bytesThisSession) / Double(total) * 100).rounded()))%" }
                .joined(separator: " · ")
            : ""
        return Text("Each square is a part of the file.  \(swatch(theme.blueInk)) Downloaded  \(swatch(theme.blueInk.opacity(0.45))) Coming in  \(swatch(theme.hair)) Still to come\(shares)")
            .font(Theme.Typeface.small)
            .foregroundStyle(theme.fg3)
            .monospacedDigit()
            .fixedSize()
    }

    private func swatch(_ color: Color) -> Text {
        Text(Image(systemName: "square.fill")).font(.system(size: 9)).foregroundStyle(color)
    }

    private var completed: Int { segments.filter(\.isComplete).count }
}
