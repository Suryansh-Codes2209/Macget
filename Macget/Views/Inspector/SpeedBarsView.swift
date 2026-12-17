import SwiftUI

/// "Speed over the last minute" as a row of thin bars: older bars faded, the
/// newest one solid. Reads at a glance without axes or numbers.
struct SpeedBarsView: View {
    @Environment(\.theme) private var theme
    let series: SpeedSeries
    var barCount = 32
    var height: CGFloat = 30

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Canvas { context, size in
                let bars = Self.bucket(series.samples, into: barCount)
                let peak = max(bars.max() ?? 0, 1)
                let gap: CGFloat = 2
                let w = (size.width - gap * CGFloat(barCount - 1)) / CGFloat(barCount)
                for (i, v) in bars.enumerated() {
                    let h = v > 0 ? max(2, size.height * CGFloat(v / peak)) : 0
                    let rect = CGRect(x: CGFloat(i) * (w + gap), y: size.height - h, width: w, height: h)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1),
                                 with: .color(theme.blueInk.opacity(i == barCount - 1 ? 1 : 0.45)))
                }
            }
            .frame(height: height)
            Text("Speed over the last minute")
                .font(Theme.Typeface.small)
                .foregroundStyle(theme.fg3)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Speed over the last minute")
        .accessibilityValue(ByteFormatter.speedString(series.current))
    }

    /// Averages the samples into `count` buckets, newest last. Missing history
    /// on the left stays empty rather than being stretched.
    static func bucket(_ samples: [Double], into count: Int) -> [Double] {
        guard count > 0 else { return [] }
        guard !samples.isEmpty else { return Array(repeating: 0, count: count) }
        let perBar = max(1, Int(ceil(Double(SpeedSeries.minuteCapacity) / Double(count))))
        var out: [Double] = []
        var end = samples.count
        while out.count < count && end > 0 {
            let start = max(0, end - perBar)
            let slice = samples[start..<end]
            out.append(slice.reduce(0, +) / Double(slice.count))
            end = start
        }
        out += Array(repeating: 0, count: count - out.count)
        return out.reversed()
    }
}
