import Foundation
import XCTest
@testable import fmusicKit

final class WebDAVListingTests: XCTestCase {
  func testCleanupRequiresCompleteNonemptyScan() {
    XCTAssertTrue(WebDAVLibraryIndexer.canCleanUp(audioCount: 10, reachedEntryLimit: false, failedReads: 0))
    XCTAssertFalse(WebDAVLibraryIndexer.canCleanUp(audioCount: 0, reachedEntryLimit: false, failedReads: 0))
    XCTAssertFalse(WebDAVLibraryIndexer.canCleanUp(audioCount: 10, reachedEntryLimit: true, failedReads: 0))
    XCTAssertFalse(WebDAVLibraryIndexer.canCleanUp(audioCount: 10, reachedEntryLimit: false, failedReads: 1))
  }

  private func response(_ path: String, directory: Bool = false, extra: String = "") -> String {
    """
    <d:response><d:href>/music/\(path)</d:href>
    <d:propstat><d:prop>
    <d:resourcetype>\(directory ? "<d:collection/>" : "")</d:resourcetype>
    <d:getcontentlength>42</d:getcontentlength><d:getetag>&quot;v1&quot;</d:getetag>
    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
    \(extra)</d:response>
    """
  }

  private func parse(_ body: String, directory: String = "", closed: Bool = true) throws -> [WebDAVEntry] {
    let xml = "<d:multistatus xmlns:d='DAV:'>" + body + (closed ? "</d:multistatus>" : "")
    let parser = WebDAVMultiStatusParser(baseURL: URL(string: "https://example.org/music/")!)
    return try parser.parse(data: Data(xml.utf8), directory: directory)
  }

  func testPartialListingThrowsEvenAfterValidSong() {
    let body = response("", directory: true) + response("a.mp3")
    XCTAssertThrowsError(try parse(body + "<d:response>", closed: false))
    XCTAssertThrowsError(try parse(body + "<d:response><d:status>HTTP/1.1 403 Forbidden</d:status></d:response>"))
    XCTAssertThrowsError(try parse(body + response("../outside.mp3")))
    XCTAssertThrowsError(try parse(body + response("b.mp3").replacingOccurrences(of: "200 OK", with: "503 Unavailable")))
  }

  func testPartialPropertyFailure() {
    let failure = """
    <d:propstat><d:prop><d:getlastmodified/></d:prop>
    <d:status>HTTP/1.1 503 Unavailable</d:status></d:propstat>
    """
    XCTAssertThrowsError(try parse(response("", directory: true) + response("a.mp3", extra: failure)))
  }

  func testRequiresRequestedCollection() throws {
    XCTAssertThrowsError(try parse(""))
    XCTAssertThrowsError(try parse(response("a.mp3")))
    XCTAssertThrowsError(try parse(response("", directory: true), directory: "album"))
    XCTAssertTrue(try parse(response("", directory: true)).isEmpty)
  }

  func testOptionalPropertyFailureAndEncodedNames() throws {
    let missing = """
    <d:propstat><d:prop><d:getcontentlength/></d:prop>
    <d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
    """
    let entries = try parse(
      response("%E6%AD%8C/", directory: true) + response("%E6%AD%8C/a%20b.flac", extra: missing),
      directory: "歌"
    )
    XCTAssertEqual(entries.map(\.relativePath), ["歌/a b.flac"])
    XCTAssertEqual(entries.first?.size, 42)
    XCTAssertEqual(entries.first?.etag, "\"v1\"")
  }
}
