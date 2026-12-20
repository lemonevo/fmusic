import Foundation
import XCTest
@testable import fmusicKit

final class CacheAccountingTests: XCTestCase {
  func testConcurrentReplacementsMatchDisk() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = CacheFileManager(libraryDirectory: root)
    let account = try XCTUnwrap(AccountInfo.create(basedOnIdent: "race-user"))
    let directory = try XCTUnwrap(cache.getOrCreateAbsoluteSongsDirectory(for: account))
    let url = directory.appendingPathComponent("same.mp3")
    try await withThrowingTaskGroup(of: Void.self) { group in
      for i in 1 ... 64 {
        group.addTask {
          try cache.writeDataExcludedFromBackup(
            data: Data(count: i * 1024), to: url, accountInfo: account
          )
        }
      }
      try await group.waitForAll()
    }
    let actual = try Data(contentsOf: url).count
    XCTAssertEqual(cache.getPlayableCacheSize(for: account), Int64(actual))
    XCTAssertEqual(cache.cacheUsage(for: account).total, Int64(actual))
  }

  func testReplaceAndRemoveOnlyCountExistingBytes() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = CacheFileManager(libraryDirectory: root)
    let account = try XCTUnwrap(AccountInfo.create(basedOnIdent: "server-user"))
    let directory = try XCTUnwrap(cache.getOrCreateAbsoluteSongsDirectory(for: account))
    let url = directory.appendingPathComponent("test.mp3")
    for count in [128, 64, 256] {
      try cache.writeDataExcludedFromBackup(
        data: Data(repeating: 0, count: count), to: url, accountInfo: account
      )
      XCTAssertEqual(cache.getPlayableCacheSize(for: account), Int64(count))
      XCTAssertEqual(cache.completePlayableCacheSize, Int64(count))
    }
    try cache.removeItem(at: url, accountInfo: account)
    XCTAssertThrowsError(try cache.removeItem(at: url, accountInfo: account))
    XCTAssertEqual(cache.getPlayableCacheSize(for: account), 0)
    XCTAssertEqual(cache.completePlayableCacheSize, 0)
  }
}

extension CacheAccountingTests {
  func testFailedCacheReplacementKeepsOriginalAndSize() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let cache = CacheFileManager(libraryDirectory: dir)
    let info = try XCTUnwrap(AccountInfo.create(basedOnIdent: "fixture-user"))
    let target = try XCTUnwrap(cache.getOrCreateAbsoluteSongsDirectory(for: info)).appendingPathComponent("track.mp3")
    let source = dir.appendingPathComponent("incoming")
    try cache.writeDataExcludedFromBackup(data: Data([1, 2]), to: target, accountInfo: info)
    XCTAssertThrowsError(try cache.moveExcludedFromBackupItem(at: source, to: target, accountInfo: info))
    XCTAssertEqual(try Data(contentsOf: target), Data([1, 2]))
    XCTAssertEqual(cache.getPlayableCacheSize(for: info), 2)
    try Data([3]).write(to: source)
    try cache.moveExcludedFromBackupItem(at: source, to: target, accountInfo: info)
    XCTAssertEqual(try Data(contentsOf: target), Data([3]))
    XCTAssertEqual(cache.getPlayableCacheSize(for: info), 1)
  }

  @MainActor
  func testOfflineQueueRoundTripAndLogout() throws {
    let a = try XCTUnwrap(AccountInfo.create(basedOnIdent: "server-first"))
    let b = try XCTUnwrap(AccountInfo.create(basedOnIdent: "server-second"))
    let first = OfflineDownloads.Job(id: "same", info: a, name: "A")
    let second = OfflineDownloads.Job(id: "same", info: b, name: "B")
    let saved = OfflineDownloads.Snapshot(pending: [first, second], failed: [first], paused: true, completed: 5)
    let encoded = try PropertyListEncoder().encode(saved)
    var restored = try PropertyListDecoder().decode(OfflineDownloads.Snapshot.self, from: encoded)
    restored.retain(accounts: [b])
    XCTAssertTrue(restored.paused)
    XCTAssertEqual(restored.completed, 5)
    XCTAssertEqual(restored.pending, [second])
    XCTAssertTrue(restored.failed.isEmpty)
    restored.retain(accounts: [])
    XCTAssertFalse(restored.paused)
    XCTAssertTrue(restored.pending.isEmpty)
  }

  func testPreloadLeadAdaptsToNetworkAndCrossfade() {
    XCTAssertEqual(PlaybackBandwidth.preloadLead(crossfade: 0, cellular: false), 12)
    XCTAssertEqual(PlaybackBandwidth.preloadLead(crossfade: 0, cellular: true), 18)
    XCTAssertGreaterThan(PlaybackBandwidth.preloadLead(crossfade: 20, cellular: false), 20)
  }
}

extension CacheAccountingTests {
  @MainActor
  func testQueueCursorCannotSkipJobsFromAnotherSnapshot() throws {
    let owner = try XCTUnwrap(AccountInfo.create(basedOnIdent: "server-user"))
    let jobs = (1...3).map { OfflineDownloads.Job(id: String($0), info: owner, name: "fixture") }
    var state = OfflineDownloads.Snapshot(pending: jobs, failed: [], paused: false, completed: 1)
    state.advance(revision: "previous", by: 2)
    state.advance(revision: state.revision, by: 4)
    XCTAssertEqual(state.pending, jobs)
    state.advance(revision: state.revision, by: 2)
    XCTAssertEqual(state.pending, [jobs[2]])
    XCTAssertEqual(state.completed, 3)
  }
}

extension CacheAccountingTests {
  func testAccountBoundaryAndLinkSafety() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let files = CacheFileManager(libraryDirectory: root)
    let a = try XCTUnwrap(AccountInfo.create(basedOnIdent: "server-a"))
    let b = try XCTUnwrap(AccountInfo.create(basedOnIdent: "server-b"))
    let songs = try XCTUnwrap(files.getOrCreateAbsoluteSongsDirectory(for: a))
    let other = try XCTUnwrap(files.getOrCreateAbsoluteSongsDirectory(for: b))
    let original = other.appendingPathComponent("song")
    let bytes = Data([1, 2, 3])
    try files.writeDataExcludedFromBackup(data: bytes, to: original, accountInfo: b)
    for value in ["../secret", "/tmp/file", "file:///tmp/file", "accounts/server/a/%2E%2E/b/song"] {
      XCTAssertNil(files.getAbsolutefmusicPath(relFilePath: try XCTUnwrap(URL(string: value))))
    }
    XCTAssertNil(files.getAbsolutefmusicPath(relFilePath: URL(string: "accounts/server/b/songs/song")!, account: a))
    XCTAssertThrowsError(try files.removeItem(at: original, accountInfo: a))
    XCTAssertThrowsError(try files.writeDataExcludedFromBackup(data: Data(), to: original, accountInfo: a))
    XCTAssertThrowsError(try files.moveExcludedFromBackupItem(at: original, to: original, accountInfo: a))
    let alias = songs.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: other)
    XCTAssertThrowsError(try files.removeItem(at: alias.appendingPathComponent("song"), accountInfo: a))
    let link = songs.appendingPathComponent("song")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
    XCTAssertThrowsError(try files.writeDataExcludedFromBackup(data: Data(), to: link, accountInfo: a))
    try files.removeItem(at: link, accountInfo: a)
    files.deleteAccountCache(accountInfo: a)
    XCTAssertEqual(try Data(contentsOf: original), bytes)
    XCTAssertEqual(files.getPlayableCacheSize(for: b), 3)
  }

  func testCleanupRetryAndReplacementAcrossRestart() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let files = CacheFileManager(libraryDirectory: root)
    let owner = try XCTUnwrap(AccountInfo.create(basedOnIdent: "server-retry"))
    let dir = try XCTUnwrap(files.getRelSongsDirectory(for: owner))
    let paths = ["old", "reused", "retained"].map { dir.appendingPathComponent($0) }
    let urls = try paths.map { try XCTUnwrap(files.getAbsolutefmusicPath(relFilePath: $0)) }
    let tickets = try zip(paths, urls).map { path, url in
      try files.writeDataExcludedFromBackup(data: Data([1]), to: url, accountInfo: owner)
      return try XCTUnwrap(CacheRemoval(file: url, relative: path.path))
    }
    files.protectPlayback(paths)
    files.finishRemovals(tickets, for: owner, retaining: [])
    XCTAssertTrue(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    try files.writeDataExcludedFromBackup(data: Data([2]), to: urls[1], accountInfo: owner)
    let restarted = CacheFileManager(libraryDirectory: root)
    XCTAssertEqual(restarted.refreshSize(for: owner), 3)
    for _ in 0..<2 {
      restarted.finishRemovals([], for: owner, retaining: [paths[2].path])
      XCTAssertFalse(FileManager.default.fileExists(atPath: urls[0].path))
      XCTAssertEqual(try Data(contentsOf: urls[1]), Data([2]))
      XCTAssertEqual(try Data(contentsOf: urls[2]), Data([1]))
      XCTAssertEqual(restarted.getPlayableCacheSize(for: owner), 2)
    }
  }
}

extension CacheAccountingTests {
  @MainActor
  func testBackgroundLeaseAndRecovery() async throws {
    PlaybackBandwidth.reserve(seconds: 1)
    PlaybackBandwidth.streamingUntil = .now.advanced(by: .seconds(3))
    defer { PlaybackBandwidth.streamingUntil = .now }
    let start = ContinuousClock.now
    let task = Task { try await PlaybackBandwidth.batchSize(8) }
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("Cancelled background job resumed")
    } catch is CancellationError {}
    let width = try await PlaybackBandwidth.batchSize(8)
    XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(900))
    XCTAssertEqual(width, 2)
    PlaybackBandwidth.streamingUntil = .now
    let recovered = try await PlaybackBandwidth.batchSize(8)
    XCTAssertEqual(recovered, 8)
  }
}
