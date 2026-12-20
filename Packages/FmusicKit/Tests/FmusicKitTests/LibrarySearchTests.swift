import XCTest
@testable import fmusicKit

final class LibrarySearchTests: XCTestCase {
  private func matches(_ query: String) -> Bool {
    let song: NSDictionary = [
      "title": "晴天",
      "artist": ["name": "周杰伦"],
      "album": ["name": "叶惠美 Café"],
    ]
    return SongMO.getTitleAndArtistSearchPredicate(searchText: query).evaluate(with: song)
  }

  func testWordsCanSpanSongArtistAndAlbum() {
    XCTAssertTrue(matches("  叶惠美  晴天\t周杰伦 "))
    XCTAssertTrue(matches("CAFE"))
    XCTAssertFalse(matches("晴天 其他专辑"))
  }

  func testEmptyQueryAndLiteralPunctuation() {
    XCTAssertTrue(matches(""))
    XCTAssertTrue(matches("  "))
    XCTAssertFalse(matches("*"))
    XCTAssertFalse(matches("晴天'"))
  }
}
