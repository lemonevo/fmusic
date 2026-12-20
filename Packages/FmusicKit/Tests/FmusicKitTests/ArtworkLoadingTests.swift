import Foundation
import XCTest
@testable import fmusicKit

final class ArtworkLoadingTests: XCTestCase {
  @MainActor
  func testConcurrentConsumersShareWorkAndCanCancelIndependently() async {
    let requests = ArtworkRequests<String, Int>()
    var loads = 0
    var resume: CheckedContinuation<Int?, Never>?
    let first = Task {
      await requests.value(for: "cover") {
        loads += 1
        return await withCheckedContinuation { resume = $0 }
      }
    }
    while resume == nil { await Task.yield() }
    // The second caller joins on this actor before the queued completion can run.
    first.cancel()
    Task { @MainActor in resume?.resume(returning: 1) }
    let shared = await requests.value(for: "cover") {
      loads += 1
      return 2
    }
    let cancelled = await first.value
    XCTAssertNil(cancelled)
    XCTAssertEqual(shared, 1)
    XCTAssertEqual(loads, 1)
  }

  @MainActor
  func testDecodeConcurrencyAndQueuedCancellation() async {
    let requests = ArtworkRequests<Int, Int>(limit: 3)
    var active = 0
    var peak = 0
    var decoded = Set<Int>()
    let tasks = (0..<100).map { key in
      Task { @MainActor in
        await requests.value(for: key) {
          active += 1
          peak = max(peak, active)
          decoded.insert(key)
          try? await Task.sleep(for: .milliseconds(10))
          active -= 1
          return key
        }
      }
    }
    while active < 3 { await Task.yield() }
    for job in tasks.suffix(50) { job.cancel() }
    for (i, job) in tasks.enumerated() {
      let value = await job.value
      XCTAssertEqual(value, i < 50 ? i : nil)
    }
    XCTAssertEqual(peak, 3)
    XCTAssertEqual(active, 0)
    XCTAssertLessThanOrEqual(decoded.count, 53)
  }

  @MainActor
  func testClearingInvalidatesOldResults() async {
    let requests = ArtworkRequests<String, Int>()
    var resume: CheckedContinuation<Int?, Never>?
    let previous = Task {
      await requests.value(for: "same-path") {
        await withCheckedContinuation { resume = $0 }
      }
    }
    while resume == nil { await Task.yield() }
    requests.cancelAll()
    let replacement = await requests.value(for: "same-path") { 2 }
    resume?.resume(returning: 1)
    let stale = await previous.value
    XCTAssertEqual(replacement, 2)
    XCTAssertNil(stale)
  }

  @MainActor
  func testThumbnailSizeAndCacheInvalidation() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: url)
      ArtworkImageLoader.clearCache()
    }
    let png = try XCTUnwrap(Data(base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
    try png.write(to: url)
    let image = await ArtworkImageLoader.imageAsync(atPath: url.path, maxPixelSize: 160)
    XCTAssertNotNil(image)
    XCTAssertTrue(ArtworkImageLoader.cachedImage(atPath: url.path, maxPixelSize: 160) === image)
    XCTAssertNil(ArtworkImageLoader.cachedImage(atPath: url.path, maxPixelSize: 384))
    ArtworkImageLoader.clearCache()
    XCTAssertNil(ArtworkImageLoader.cachedImage(atPath: url.path, maxPixelSize: 160))
    try Data("broken".utf8).write(to: url)
    let invalid = await ArtworkImageLoader.imageAsync(atPath: url.path, maxPixelSize: 160)
    XCTAssertNil(invalid)
    try png.write(to: url)
    let restored = await ArtworkImageLoader.imageAsync(atPath: url.path, maxPixelSize: 160)
    XCTAssertNotNil(restored)
  }
}

#if os(macOS)
import AppKit
import MediaPlayer

extension ArtworkLoadingTests {
  @MainActor
  func testThumbnailBudget() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1200, pixelsHigh: 1200,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0))
    let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    let paths = (0..<100).map { dir.appendingPathComponent(String($0)).path }
    for path in paths { try png.write(to: URL(fileURLWithPath: path)) }
    ArtworkImageLoader.clearCache()
    defer { ArtworkImageLoader.clearCache() }
    let start = ContinuousClock.now
    for path in paths {
      let result = await ArtworkImageLoader.imageAsync(atPath: path, maxPixelSize: 384)
      let image = try XCTUnwrap(result?.platformCGImage)
      XCTAssertEqual(image.width, 384)
      XCTAssertEqual(image.height, 384)
    }
    let kept = paths.filter { ArtworkImageLoader.cachedImage(atPath: $0, maxPixelSize: 384) != nil }.count
    print("Decoded thumbnails=100 pixels=384x384 retained=\(kept) elapsed=\(start.duration(to: .now))")
  }

  // Reproduce MediaPlayer's off-main artwork request without publishing any
  // system playback metadata. Only the read-only request crosses the queue.
  private struct SystemCover: @unchecked Sendable {
    let artwork: MPMediaItemArtwork
  }

  @MainActor
  func testSystemArtworkCanBeRequestedFromBackgroundQueue() async throws {
    let png = try XCTUnwrap(Data(base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
    let image = try XCTUnwrap(NSImage(data: png))
    let cover = SystemCover(artwork: NowPlayingInfoCenterHandler.systemArtwork(image))
    let loaded = await Task.detached {
      dispatchPrecondition(condition: .notOnQueue(.main))
      return cover.artwork.image(at: CGSize(width: 1, height: 1)) != nil
    }.value
    XCTAssertTrue(loaded)
  }
}
#endif

#if os(macOS)
extension ArtworkLoadingTests {
  @MainActor
  func testCoverIsNotRepublishedDuringPlayback() {
    let original: [String: Any] = [MPNowPlayingInfoPropertyPlaybackRate: NSNumber(value: 1),
                                   NowPlayingInfoKey.artworkIdentifier: "one"]
    var next = original
    func skipsUpdate(_ seconds: Double) -> Bool {
      MacNowPlayingCenter.canInterpolate(original, next, position: 0, interval: seconds)
    }
    for second in 1...233 {
      next[MPNowPlayingInfoPropertyElapsedPlaybackTime] = NSNumber(value: second)
      XCTAssertTrue(skipsUpdate(Double(second)))
    }
    XCTAssertFalse(skipsUpdate(20))
    next[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(value: 0)
    XCTAssertFalse(skipsUpdate(233))
    next[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(value: 1)
    next[NowPlayingInfoKey.artworkIdentifier] = "two"
    XCTAssertFalse(skipsUpdate(233))
  }

  @MainActor
  func testMacSystemCoverSurvivesTimingUpdate() async throws {
    let image: NSImage
    if let path = ProcessInfo.processInfo.environment["FM_SYSTEM_COVER_FIXTURE"] {
      let loaded = await ArtworkImageLoader.imageAsync(atPath: path, maxPixelSize: 512)
      image = try XCTUnwrap(loaded)
    } else {
      let png = try XCTUnwrap(Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
      image = try XCTUnwrap(NSImage(data: png))
    }
    let pixels = try XCTUnwrap(image.platformCGImage)
    let encoded = await NowPlayingInfoCenterHandler.encodeCover(pixels)
    let (data, identifier) = try XCTUnwrap(encoded)
    let track = NowPlayingInfoCenterHandler.trackIdentifier("test/1")
    XCTAssertNotEqual(track, NowPlayingInfoCenterHandler.trackIdentifier("test/2"))
    var info: [String: Any] = [MPMediaItemPropertyPersistentID: NSNumber(value: track)]
    #if FMUSIC_LEGACY_MEDIA_REMOTE
    XCTAssertNil(LegacyMediaRemote.mediaRemoteInfo(from: info)["kMRMediaRemoteNowPlayingInfoArtworkData"])
    #endif
    info[NowPlayingInfoKey.artworkData] = data
    info[NowPlayingInfoKey.artworkIdentifier] = identifier
    info[MPMediaItemPropertyArtwork] = NowPlayingInfoCenterHandler.systemArtwork(image)
    for elapsed in [0.0, 187.0] {
      info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
      #if !FMUSIC_LEGACY_MEDIA_REMOTE
      let sink = RecordingCenter()
      let center = MacNowPlayingCenter(publicCenter: sink)
      center.nowPlayingInfo = info
      XCTAssertNotNil(sink.nowPlayingInfo?[MPMediaItemPropertyArtwork])
      XCTAssertNil(sink.nowPlayingInfo?[NowPlayingInfoKey.artworkData])
      XCTAssertNil(sink.nowPlayingInfo?[NowPlayingInfoKey.artworkIdentifier])
      XCTAssertEqual(sink.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, elapsed)
      #else
      let remote = LegacyMediaRemote.mediaRemoteInfo(from: info)
      XCTAssertTrue(PropertyListSerialization.propertyList(remote, isValidFor: .binary))
      XCTAssertEqual(remote["kMRMediaRemoteNowPlayingInfoArtworkIdentifier"] as? String, identifier)
      XCTAssertEqual((remote["kMRMediaRemoteNowPlayingInfoUniqueIdentifier"] as? NSNumber)?.uint64Value, track)
      let bytes = try XCTUnwrap(remote["kMRMediaRemoteNowPlayingInfoArtworkData"] as? Data)
      XCTAssertNotNil(NSImage(data: bytes))
      XCTAssertEqual(remote["kMRMediaRemoteNowPlayingInfoArtworkMIMEType"] as? String,
                     bytes.starts(with: [0xff, 0xd8]) ? "image/jpeg" : "image/png")
      #endif
    }
  }
}
#endif

#if os(macOS)
@MainActor private final class RecordingCenter: NowPlayingCenter {
  var nowPlayingInfo: [String: Any]? { didSet { updates += 1 } }
  var playbackState: NowPlayingPlaybackState = .stopped
  var updates = 0
}
#endif

#if os(macOS) && !FMUSIC_LEGACY_MEDIA_REMOTE
extension ArtworkLoadingTests {
  @MainActor func testSinglePublicPublisher() async {
    let sink = RecordingCenter()
    let center = MacNowPlayingCenter(publicCenter: sink)
    var info: [String: Any] = [MPMediaItemPropertyTitle: "A", MPNowPlayingInfoPropertyPlaybackRate: 1,
                               MPNowPlayingInfoPropertyElapsedPlaybackTime: 0]
    center.nowPlayingInfo = info
    center.playbackState = .playing
    center.nowPlayingInfo = info
    XCTAssertEqual(sink.updates, 1)
    info[MPNowPlayingInfoPropertyPlaybackRate] = 0
    center.playbackState = .paused
    center.nowPlayingInfo = info
    XCTAssertEqual(sink.playbackState, .paused)
    XCTAssertEqual(sink.updates, 2)
    info[MPMediaItemPropertyTitle] = "B"
    center.nowPlayingInfo = info
    XCTAssertEqual(sink.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "B")
    center.nowPlayingInfo = nil
    XCTAssertNil(sink.nowPlayingInfo)
    XCTAssertEqual(sink.updates, 4)
  }
}
#endif
