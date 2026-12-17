import SwiftUI

/// A file's tile: an outlined page with a folded top-right corner and the
/// extension in small bold type at the foot. Kinds differ by label only, so a
/// list stays calm.
struct FileGlyph: View {
    @Environment(\.theme) private var theme
    let label: String
    var size: CGFloat = 40

    init(label: String, size: CGFloat = 40) {
        self.label = label
        self.size = size
    }

    init(row: DownloadRowItem, size: CGFloat = 40) {
        self.init(label: Self.label(for: row), size: size)
    }

    /// The extension, at most four characters, or `BT` for a torrent.
    static func label(for row: DownloadRowItem) -> String {
        if row.kind == .torrent { return "BT" }
        let ext = (row.filename as NSString).pathExtension.uppercased()
        if ext.isEmpty { return row.kind == .media ? "VID" : "FILE" }
        return String(ext.prefix(4))
    }

    var body: some View {
        let large = size > 32
        let shape = UnevenRoundedRectangle(topLeadingRadius: 5, bottomLeadingRadius: 5,
                                           bottomTrailingRadius: 5, topTrailingRadius: 9, style: .continuous)
        shape.fill(theme.sheet)
            .overlay(shape.strokeBorder(theme.hair, lineWidth: 1))
            .overlay(alignment: .bottom) {
                Text(label)
                    .font(.system(size: large ? 8.5 : 7.5, weight: .bold))
                    .foregroundStyle(theme.fg3)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 2)
                    .padding(.bottom, large ? 5 : 4)
            }
            .frame(width: size - 4, height: size)
            .accessibilityHidden(true)
    }
}
