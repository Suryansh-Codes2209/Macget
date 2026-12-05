import XCTest
@testable import Macget

final class LibraryLensTests: XCTestCase {

    func test_torrentKind_isTorrentsLens() {
        XCTAssertEqual(LibraryLens.of(makeRow("debian-13-netinst", kind: .torrent)), .torrents)
        // Kind wins over the name: a torrent of a video is still a torrent.
        XCTAssertEqual(LibraryLens.of(makeRow("sintel.mkv", kind: .torrent)), .torrents)
    }

    func test_epubAndPdf_areBooks() {
        XCTAssertEqual(LibraryLens.of(makeRow("moby-dick.epub")), .books)
        XCTAssertEqual(LibraryLens.of(makeRow("paper.pdf")), .books)
        XCTAssertEqual(LibraryLens.of(makeRow("comic.cbz")), .books)
    }

    func test_dmgAndPkg_areApps() {
        XCTAssertEqual(LibraryLens.of(makeRow("blender-5.2-macos-arm64.dmg")), .apps)
        XCTAssertEqual(LibraryLens.of(makeRow("Tool.pkg")), .apps)
        XCTAssertEqual(LibraryLens.of(makeRow("xcode-26.4.xip")), .apps)
    }

    func test_isoAndZip_areArchives() {
        XCTAssertEqual(LibraryLens.of(makeRow("ubuntu.iso")), .archives)
        XCTAssertEqual(LibraryLens.of(makeRow("bundle.zip")), .archives)
        XCTAssertEqual(LibraryLens.of(makeRow("imagenet-val.tar.zst")), .archives)
    }

    func test_videoFiles_andMediaDownloads_areVideo() {
        XCTAssertEqual(LibraryLens.of(makeRow("big-buck-bunny-1080p.mkv")), .video)
        XCTAssertEqual(LibraryLens.of(makeRow("keynote", kind: .media)), .video)
    }

    func test_unknownExtension_isOther() {
        XCTAssertEqual(LibraryLens.of(makeRow("notes.qqq")), .other)
        XCTAssertEqual(LibraryLens.of(makeRow("podcast-ep-213.mp3")), .other)
    }
}
