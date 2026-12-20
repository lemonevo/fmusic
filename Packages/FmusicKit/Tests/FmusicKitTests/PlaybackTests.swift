import XCTest
@testable import fmusicKit

final class PlaybackTests: XCTestCase {
  func testInvalidQueueStopsAndCanRestart() {
    var recovery = PlaybackRecovery<String>()
    XCTAssertFalse(recovery.shouldAdvance(.unsupported, current: "A", next: "A"))
    recovery = PlaybackRecovery()
    XCTAssertTrue(recovery.shouldAdvance(.missing, current: "A", next: "B"))
    XCTAssertFalse(recovery.shouldAdvance(.unsupported, current: "B", next: "A"))
    recovery = PlaybackRecovery()
    for n in 0..<5 {
      XCTAssertEqual(recovery.shouldAdvance(.unsupported, current: String(n), next: String(n+1)), n < 4)
    }
    recovery = PlaybackRecovery()
    XCTAssertTrue(recovery.shouldAdvance(.offline, current: "A", next: "B"))
    XCTAssertFalse(recovery.shouldAdvance(.missing, current: "A", next: "B"))
    XCTAssertFalse(recovery.shouldAdvance(.interrupted, current: "C", next: "D"))
  }

  func testRestoreAfterDurationChange() {
    XCTAssertTrue(AudioPlayer.canRestore(50, duration: 120))
    XCTAssertFalse(AudioPlayer.canRestore(50, duration: 60))
    XCTAssertFalse(AudioPlayer.canRestore(50, duration: 40))
    XCTAssertFalse(AudioPlayer.canRestore(.infinity, duration: 120))
    XCTAssertTrue(AudioPlayer.canRestore(50, duration: 0))
    XCTAssertEqual(BackendAudioPlayer.seekPosition(50, duration: 40), 40)
  }

  func testResumeThresholdsAndInvalidClock() {
    XCTAssertNil(AudioPlayer.resumePosition(elapsed: .nan, duration: 120))
    XCTAssertNil(AudioPlayer.resumePosition(elapsed: 18, duration: .infinity))
    XCTAssertNil(AudioPlayer.resumePosition(elapsed: 150, duration: 120))
    XCTAssertNil(AudioPlayer.resumePosition(elapsed: 0, duration: 120))
    XCTAssertEqual(AudioPlayer.resumePosition(elapsed: 15, duration: 120), 0)
    XCTAssertEqual(AudioPlayer.resumePosition(elapsed: 47.9, duration: 120), 47)
    XCTAssertEqual(AudioPlayer.resumePosition(elapsed: 105, duration: 120), 0)
  }

  func testQueueWindowKeepsTappedItem() {
    for index in 0 ..< 100 {
      let window = PlayContext.window(count: 100, index: index, maxCount: 9)
      XCTAssertEqual(window.range.count, 9)
      XCTAssertTrue(window.range.contains(index))
      XCTAssertEqual(window.range.lowerBound + window.index, index)
    }
  }

  func testStaleQueueSelection() {
    XCTAssertEqual(PlayContext.window(count: 4, index: -1, maxCount: 10).index, 0)
    XCTAssertEqual(PlayContext.window(count: 4, index: 8, maxCount: 2).index, 1)
    XCTAssertTrue(PlayContext.window(count: 4, index: 1, maxCount: 0).range.isEmpty)
    XCTAssertTrue(PlayContext.window(count: -1, index: 0, maxCount: 3).range.isEmpty)
  }

  func testNextTrackPriorityAndWrap() {
    XCTAssertEqual(AudioPlayer.nextIndex(queued: 2, upcoming: 1, previous: 4, repeatAll: true),
                   PlayerIndex(queueType: .user, index: 0))
    XCTAssertEqual(AudioPlayer.nextIndex(queued: 0, upcoming: 1, previous: 4, repeatAll: true),
                   PlayerIndex(queueType: .next, index: 0))
    XCTAssertEqual(AudioPlayer.nextIndex(queued: 0, upcoming: 0, previous: 4, repeatAll: true),
                   PlayerIndex(queueType: .prev, index: 0))
    XCTAssertNil(AudioPlayer.nextIndex(queued: 0, upcoming: 0, previous: 4, repeatAll: false))
    XCTAssertNil(AudioPlayer.nextIndex(queued: 0, upcoming: 0, previous: 0, repeatAll: true))
  }

  func testOnlyActiveNaturalCompletionAdvancesQueue() {
    XCTAssertTrue(BackendAudioPlayer.shouldAdvance(current: "A", finished: "A", reason: .eof))
    XCTAssertTrue(BackendAudioPlayer.shouldAdvance(current: "A", finished: "A", reason: .none))
    XCTAssertFalse(BackendAudioPlayer.shouldAdvance(current: "B", finished: "A", reason: .eof))
    XCTAssertFalse(BackendAudioPlayer.shouldAdvance(current: "", finished: "", reason: .none))
    XCTAssertFalse(BackendAudioPlayer.shouldAdvance(current: "A", finished: "A", reason: .userAction))
    XCTAssertFalse(BackendAudioPlayer.shouldAdvance(current: "A", finished: "A", reason: .error))
    XCTAssertFalse(BackendAudioPlayer.shouldAdvance(current: "A", finished: "A", reason: .disposed))
  }

  func testSeekBounds() {
    XCTAssertEqual(BackendAudioPlayer.seekPosition(-3, duration: 100), 0)
    XCTAssertEqual(BackendAudioPlayer.seekPosition(115, duration: 100), 100)
    XCTAssertEqual(BackendAudioPlayer.seekPosition(20, duration: 0), 20)
    XCTAssertNil(BackendAudioPlayer.seekPosition(.nan, duration: 100))
  }

  func testShufflePreservesContextType() {
    let context = PlayContext(name: "Podcast", type: .podcast, playables: [])
    let shuffled = context.getWithShuffledIndex()
    XCTAssertEqual(shuffled.type, .podcast)
    XCTAssertNil(shuffled.getActivePlayable())
  }
}
