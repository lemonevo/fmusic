import XCTest
@testable import fmusicKit

final class LyricTimelineTests: XCTestCase {
  private func timeline(_ times: [Int?], offset: Int = 0, synced: Bool = true) -> LyricTimeline {
    var lyrics = StructuredLyrics()
    lyrics.synced = synced
    lyrics.offset = offset
    lyrics.line = times.map { time in
      var line = LyricsLine()
      line.start = time
      return line
    }
    return LyricTimeline(lyrics)
  }

  func testBoundariesAndBackwardSeek() {
    let index = timeline([1001, 2000, 2010], offset: 100)
    XCTAssertEqual(index.line(at: 0.900, userOffsetMs: 0), -1)
    XCTAssertEqual(index.line(at: 1.001, userOffsetMs: -100), 0)
    XCTAssertEqual(index.line(at: 1.910, userOffsetMs: 0), 2)
    XCTAssertEqual(index.line(at: 1.905, userOffsetMs: 0), 1)
    XCTAssertEqual(index.line(at: 0, userOffsetMs: -500), -1)
  }

  func testMissingUnsortedAndDuplicateStamps() {
    let index = timeline([nil, 2000, 1000, 2000])
    XCTAssertEqual(index.line(at: 1, userOffsetMs: 0), 2)
    XCTAssertEqual(index.line(at: 2, userOffsetMs: 0), 3)
    XCTAssertEqual(index.line(at: .nan, userOffsetMs: 0), -1)
    XCTAssertEqual(timeline([0], synced: false).line(at: 2, userOffsetMs: 0), -1)
    XCTAssertEqual(timeline([]).line(at: 1, userOffsetMs: 0), -1)
  }
}

extension LyricTimelineTests {
  func testDurationDisplay() {
    for (input, expected): (Int?, String?) in [(nil,nil), (-1,nil), (0,nil), (999,"0:00"),
      (1000,"0:01"), (59999,"0:59"), (60000,"1:00"), (3600000,"1:00:00"), (3661999,"1:01:01")] {
      XCTAssertEqual(MediaDurationFormatter.text(milliseconds: input), expected)
    }
  }
}
