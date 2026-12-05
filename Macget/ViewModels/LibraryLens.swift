import Foundation

/// The Library's filter chips. They combine (Video plus Archives) and narrow
/// only the Library: the Stage and Up next are never filtered.
enum LibraryLens: String, CaseIterable, Identifiable, Sendable {
    case video, archives, apps, books, torrents, other

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .video:    return "Video"
        case .archives: return "Archives"
        case .apps:     return "Apps"
        case .books:    return "Books"
        case .torrents: return "Torrents"
        case .other:    return "Other"
        }
    }

    static let bookExtensions: Set<String> = ["epub", "mobi", "azw", "azw3", "fb2", "djvu", "cbz", "cbr", "pdf"]
    /// Installers people think of as apps even though `FileTypeIcon` calls a
    /// `.dmg` a disk image. An `.iso` stays an archive.
    static let appExtensions: Set<String> = ["dmg", "pkg", "mpkg", "app", "xip"]

    static func of(_ row: DownloadRowItem) -> LibraryLens {
        if row.kind == .torrent { return .torrents }
        if row.kind == .media { return .video }
        let ext = (row.filename as NSString).pathExtension.lowercased()
        if bookExtensions.contains(ext) { return .books }
        if appExtensions.contains(ext) { return .apps }
        switch FileTypeIcon.category(for: row.filename) {
        case .video:           return .video
        case .archive, .disk:  return .archives
        case .app:             return .apps
        default:               return .other
        }
    }
}
