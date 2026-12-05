import SwiftUI

extension FileGlyphKind {
    /// Which tile a download is drawn on.
    static func of(row: DownloadRowItem) -> FileGlyphKind {
        if row.kind == .torrent { return .torrent }
        let ext = (row.filename as NSString).pathExtension.lowercased()
        if row.kind == .media {
            return FileTypeIcon.category(for: row.filename) == .audio ? .audio : .video
        }
        if LibraryLens.appExtensions.contains(ext) { return .app }
        if LibraryLens.bookExtensions.contains(ext) { return .book }
        switch FileTypeIcon.category(for: row.filename) {
        case .video:                     return .video
        case .audio:                     return .audio
        case .archive, .disk, .generic:  return .archive
        case .app, .code:                return .app
        case .pdf, .document, .image:    return .book
        }
    }

    /// The tile's label: the extension, at most four characters, or `BT`.
    static func label(for row: DownloadRowItem) -> String {
        if row.kind == .torrent { return "BT" }
        let ext = (row.filename as NSString).pathExtension.uppercased()
        if ext.isEmpty { return row.kind == .media ? "VID" : "FILE" }
        return String(ext.prefix(4))
    }
}

/// A file's tile: a 150° gradient cut from the Moon haze stops, the extension
/// in small monospaced type at the bottom left, and a faint facet at the top
/// right. Kinds differ by tone and label, never by hue.
struct FileGlyph: View {
    @Environment(\.theme) private var theme
    let kind: FileGlyphKind
    let label: String
    var size: CGFloat = 38

    init(kind: FileGlyphKind, label: String, size: CGFloat = 38) {
        self.kind = kind; self.label = label; self.size = size
    }

    init(row: DownloadRowItem, size: CGFloat = 38) {
        self.init(kind: .of(row: row), label: FileGlyphKind.label(for: row), size: size)
    }

    private var radius: CGFloat { size >= 38 ? Theme.Radius.glyph : (size >= 30 ? Theme.Radius.compactGlyph : 8) }

    var body: some View {
        let g = theme.glyph(kind)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        shape.fill(g.gradient)
            .overlay(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.white.opacity(0.18))
                    .frame(width: 20, height: 20)
                    .rotationEffect(.degrees(45))
                    .offset(x: 8, y: -8)
            }
            .overlay(alignment: .bottomLeading) {
                Text(label)
                    .font(.system(size: size >= 38 ? 9 : 8, weight: .semibold, design: .monospaced))
                    .foregroundStyle(g.label)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.leading, size >= 38 ? 6 : 4)
                    .padding(.bottom, size >= 38 ? 5 : 4)
            }
            .overlay(alignment: .top) {
                shape.inset(by: 0.5)
                    .stroke(LinearGradient(colors: [Color.white.opacity(0.25), .clear],
                                           startPoint: .top, endPoint: .init(x: 0.5, y: 0.15)), lineWidth: 1)
            }
            .clipShape(shape)
            .frame(width: size, height: size)
            .shadow(color: Color(hex: 0x141620, opacity: 0.35), radius: 4, y: 3)
            .accessibilityHidden(true)
    }
}
