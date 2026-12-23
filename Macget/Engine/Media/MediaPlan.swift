import Foundation

/// What yt-dlp found for a page and the chosen quality.
struct MediaPlan: Sendable {
    /// One file on a server: a video, or its picture or sound alone.
    struct Stream: Sendable, Equatable {
        let formatID: String
        let url: URL
        /// Where yt-dlp looks for it before it joins the streams.
        let filename: String
        let size: Int64?
        let headers: [String: String]?
        /// The address answers only from then on.
        let availableAt: Date?
    }

    /// yt-dlp's own record, which it needs back to join the streams. It holds
    /// signed addresses: don't write it anywhere others can read.
    let info: Data
    /// Nil when only yt-dlp can download them: in fragments (HLS, DASH), live,
    /// or with cookies of their own.
    let streams: [Stream]?

    init(info: Data) throws {
        self.info = info
        streams = Self.streams(of: try JSONDecoder().decode(Answer.self, from: info))
    }

    private static func streams(of answer: Answer) -> [Stream]? {
        guard answer.is_live != true, answer.live_status != "is_live", answer.live_status != "post_live",
              let download = answer.requested_downloads?.first, answer.requested_downloads?.count == 1,
              let path = download.filename ?? download._filename else { return nil }
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        let formats = answer.requested_formats ?? download.requested_formats
        let several = formats.map { $0.count > 1 } ?? false
        var streams: [Stream] = []
        for format in formats ?? [download] {
            guard format.protocol == "https" || format.protocol == "http", format.fragments == nil,
                  (format.cookies ?? "").isEmpty, format.has_drm != true,
                  let id = format.format_id, id.range(of: "^[A-Za-z0-9_-][A-Za-z0-9._-]*$", options: .regularExpression) != nil,
                  let ext = format.ext, ext.range(of: "^[A-Za-z0-9]+$", options: .regularExpression) != nil,
                  let url = format.url.flatMap(URL.init(string:)), ["http", "https"].contains(url.scheme?.lowercased())
            else { return nil }
            streams.append(Stream(
                formatID: id,
                url: url,
                filename: several ? "\((name as NSString).deletingPathExtension).f\(id).\(ext)" : name,
                size: (format.filesize ?? format.filesize_approx).map { Int64($0) },
                headers: format.http_headers,
                availableAt: format.available_at.map { Date(timeIntervalSince1970: $0) }))
        }
        return streams.isEmpty || Set(streams.map(\.filename)).count != streams.count ? nil : streams
    }

    /// The fields used, under yt-dlp's names.
    private struct Answer: Decodable {
        let is_live: Bool?
        let live_status: String?
        let requested_downloads: [Format]?
        let requested_formats: [Format]?
    }

    private struct Format: Decodable {
        let format_id: String?
        let url: String?
        let ext: String?
        let `protocol`: String?
        let filesize: Double?
        let filesize_approx: Double?
        let http_headers: [String: String]?
        let cookies: String?
        let has_drm: Bool?
        let available_at: Double?
        let fragments: [Anything]?
        let filename: String?
        let _filename: String?
        let requested_formats: [Format]?

        private enum CodingKeys: String, CodingKey {
            case format_id, url, ext, `protocol`, filesize, filesize_approx, http_headers, cookies, has_drm
            case available_at, fragments, filename, _filename, requested_formats
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            format_id = try c.decodeIfPresent(String.self, forKey: .format_id)
            url = try c.decodeIfPresent(String.self, forKey: .url)
            ext = try c.decodeIfPresent(String.self, forKey: .ext)
            self.protocol = try c.decodeIfPresent(String.self, forKey: .protocol)
            filesize = try c.decodeIfPresent(Double.self, forKey: .filesize)
            filesize_approx = try c.decodeIfPresent(Double.self, forKey: .filesize_approx)
            http_headers = try c.decodeIfPresent([String: String].self, forKey: .http_headers)
            cookies = try c.decodeIfPresent(String.self, forKey: .cookies)
            // "maybe" for some sites.
            has_drm = try? c.decodeIfPresent(Bool.self, forKey: .has_drm)
            available_at = try c.decodeIfPresent(Double.self, forKey: .available_at)
            fragments = try c.decodeIfPresent([Anything].self, forKey: .fragments)
            filename = try c.decodeIfPresent(String.self, forKey: .filename)
            _filename = try c.decodeIfPresent(String.self, forKey: ._filename)
            requested_formats = try c.decodeIfPresent([Format].self, forKey: .requested_formats)
        }
    }

    private struct Anything: Decodable { init(from decoder: Decoder) throws {} }
}
