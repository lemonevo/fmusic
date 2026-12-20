#if os(macOS)
import XCTest
@testable import AudioStreaming
@testable import fmusicKit

// Opt-in: runs the real output engine with generated silence, never the user library.
final class PlaybackIntegrationTests: XCTestCase {
  private func davFixture() throws -> WebDAVClient {
    let env = ProcessInfo.processInfo.environment
    guard let address = env["FM_TEST_DAV_URL"], let url = URL(string: address),
          url.host == "127.0.0.1", let secret = env["FM_TEST_DAV_SECRET"] else {
      throw XCTSkip("Run python3 BuildTools/test-playback.py")
    }
    var credentials = LoginCredentials()
    credentials.username = "fixture"
    credentials.password = secret
    credentials.serverUrl = address
    credentials.backendApi = .webdav
    return WebDAVClient(baseURL: url, credentials: credentials)
  }

  @MainActor
  func testRapidFormatSwitches() async throws {
    guard let root = ProcessInfo.processInfo.environment["FM_SILENT_FIXTURES"] else {
      throw XCTSkip("Requires generated silent audio")
    }
    let files = ["wav", "mp3", "flac", "aac"].map {
      URL(fileURLWithPath: root).appendingPathComponent("sample." + $0)
    }
    let player = AudioStreaming.AudioPlayer()
    player.muted = true
    defer { player.stop() }
    for index in 0..<100 {
      let token = player.play(url: files[index % files.count], headers: [:])
      try await Task.sleep(for: .milliseconds(70))
      // Check the settled entry after each burst, allowing superseded loads to cancel.
      if index % 10 == 9 {
        for _ in 0..<100 {
          if player.currentEntryID == token && player.state == .playing && player.progress > 0 { break }
          try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(player.currentEntryID, token)
        XCTAssertEqual(player.state, .playing)
        XCTAssertGreaterThan(player.progress, 0)
      }
    }
  }

  @MainActor
  func testCancelledDownloadRetryAndOfflinePlayback() async throws {
    let client = try davFixture()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let files = CacheFileManager(libraryDirectory: root)
    let owner = try XCTUnwrap(AccountInfo.create(basedOnIdent: "cancel-download"))
    let folder = try XCTUnwrap(files.getOrCreateAbsoluteAccountDirectory(for: owner))
    let temp = root.appendingPathComponent("transfer")
    let saved = folder.appendingPathComponent("offline/audio.wav")
    let request = Task { try await client.download(relativePath: "slow.wav", to: temp) }
    try await Task.sleep(for: .milliseconds(100))
    request.cancel()
    do {
      try await request.value
      XCTFail("Cancelled transfer published a file")
    } catch {
      XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
    try await client.download(relativePath: "sample.wav", to: temp)
    try files.moveExcludedFromBackupItem(at: temp, to: saved, accountInfo: owner)
    XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
    XCTAssertEqual(files.refreshSize(for: owner), 0)
    let player = AudioStreaming.AudioPlayer()
    player.muted = true
    defer { player.stop() }
    player.play(url: saved)
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertGreaterThan(player.progress, 0.1)
  }

  @MainActor
  func testDAVCompleteCacheReplay() async throws {
    let client = try davFixture()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let files = CacheFileManager(libraryDirectory: root)
    let owner = try XCTUnwrap(AccountInfo.create(basedOnIdent: "replay-fixture"))
    let file = try XCTUnwrap(files.getOrCreateAbsoluteSongsDirectory(for: owner)).appendingPathComponent("track.mp3")
    let entries = try await client.propfind(relativePath: "")
    let entry = try XCTUnwrap(entries.first { $0.relativePath == "sample.mp3" })
    let player = AudioStreaming.AudioPlayer()
    player.muted = true
    defer { player.stop() }
    player.play(url: client.absoluteURL(for: entry.relativePath), headers: client.requestHeaders,
                capture: StreamFileCapture(size: entry.size) { url in
      do { try files.moveExcludedFromBackupItem(at: url, to: file, accountInfo: owner) }
      catch { XCTFail(error.localizedDescription) }
    })
    for _ in 0..<100 where !FileManager.default.fileExists(atPath: file.path) {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertTrue(LibraryHealth.readable(file, expected: entry.size))
    XCTAssertEqual(files.getPlayableCacheSize(for: owner), Int64(entry.size))
    let before = try await client.fetchData(relativePath: "stats", maximumBytes: 128)
    player.play(url: file)
    try await Task.sleep(for: .milliseconds(800))
    XCTAssertGreaterThan(player.progress, 0.1)
    let after = try await client.fetchData(relativePath: "stats", maximumBytes: 128)
    XCTAssertEqual(before, after, "A cached replay must not request additional audio bytes")
  }

  @MainActor
  func testDAVListingPlaybackAndSeek() async throws {
    let client = try davFixture()
    let files = try await client.propfind(relativePath: "")
    XCTAssertEqual(Set(files.map(\.relativePath)), ["sample.mp3", "sample.wav", "sample.aac", "sample.flac"])
    for entry in files {
      let player = AudioStreaming.AudioPlayer()
      player.muted = true
      defer { player.stop() }
      player.play(url: client.absoluteURL(for: entry.relativePath), headers: client.requestHeaders)
      for _ in 0..<100 where player.progress < 0.1 {
        try await Task.sleep(for: .milliseconds(40))
      }
      XCTAssertGreaterThan(player.progress, 0, entry.relativePath)
      player.seek(to: 3)
      try await Task.sleep(for: .milliseconds(900))
      XCTAssertGreaterThan(player.progress, 3.05, entry.relativePath)
    }
  }

  @MainActor
  func testPlaybackAlongsideDAVScan() async throws {
    let client = try davFixture()
    for scanning in [false, true] {
      let player = AudioStreaming.AudioPlayer()
      player.muted = true
      defer { player.stop() }
      let start = ContinuousClock.now
      let scan = Task {
        if scanning {
          for _ in 0..<6 {
            let result = try await WebDAVLibraryIndexer.enumerate(client: client, limit: 8)
            for entry in result.entries { _ = try await client.metadataPrefix(for: entry) }
            try await Task.sleep(for: .milliseconds(100))
          }
        }
      }
      defer { scan.cancel() }
      player.play(url: client.absoluteURL(for: "sample.wav"), headers: client.requestHeaders)
      for _ in 0..<150 where player.progress <= 0 { try await Task.sleep(for: .milliseconds(20)) }
      let first = start.duration(to: .now)
      XCTAssertGreaterThan(player.progress, 0)
      var waits = 0
      var waiting = Duration.zero
      var stalled = false
      for _ in 0..<60 {
        let tick = ContinuousClock.now
        let buffering = player.state == .bufferring
        if buffering && !stalled { waits += 1 }
        stalled = buffering
        try await Task.sleep(for: .milliseconds(20))
        if stalled { waiting += tick.duration(to: .now) }
      }
      try await scan.value
      print("DAV scanning=\(scanning) firstProgress=\(first) stalls=\(waits) waiting=\(waiting)")
    }
  }

  @MainActor
  func testDelayedDAVPauseAndSeek() async throws {
    let client = try davFixture()
    let player = AudioStreaming.AudioPlayer()
    player.muted = true
    defer { player.stop() }
    player.play(url: client.absoluteURL(for: "sample.mp3"), headers: client.requestHeaders)
    try await Task.sleep(for: .milliseconds(550))
    XCTAssertGreaterThan(player.progress, 0)
    let token = player.play(url: client.absoluteURL(for: "slow.wav"), headers: client.requestHeaders)
    for _ in 0..<100 where player.currentEntryID != token {
      try await Task.sleep(for: .milliseconds(2))
    }
    XCTAssertEqual(player.currentEntryID, token)
    XCTAssertEqual(player.state, .bufferring)
    player.pause()
    try await Task.sleep(for: .seconds(1))
    XCTAssertEqual(player.state, .paused)
    XCTAssertEqual(player.progress, 0, accuracy: 0.05)
    player.resume()
    for target in [1.0, 6.0, 2.0] { player.seek(to: target) }
    for _ in 0..<120 where player.progress <= 2.05 {
      try await Task.sleep(for: .milliseconds(40))
    }
    XCTAssertTrue((2.05...3.0).contains(player.progress), "Actual: " + String(player.progress))
    XCTAssertEqual(player.state, .playing)
  }

  @MainActor
  func testReplaceDecodedPreload() async throws {
    guard let root = ProcessInfo.processInfo.environment["FM_SILENT_FIXTURES"] else {
      throw XCTSkip("Requires generated silent audio")
    }
    let base = URL(fileURLWithPath: root)
    let player = AudioStreaming.AudioPlayer()
    player.muted = true
    defer { player.stop() }
    let first = player.play(url: base.appendingPathComponent("sample.wav"), headers: [:])
    try await Task.sleep(for: .milliseconds(600))
    let old = player.queue(url: base.appendingPathComponent("sample.mp3"), headers: [:])
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertEqual(player.currentEntryID, first)
    player.cancelQueuedEntry(old)
    let replacement = player.queue(url: base.appendingPathComponent("sample.flac"), headers: [:])
    for _ in 0..<110 {
      try await Task.sleep(for: .milliseconds(100))
      let active = player.currentEntryID
      if active == replacement { return }
      if active == old { return XCTFail("Cancelled preload started playing") }
    }
    XCTFail("Replacement did not start")
  }

  @MainActor
  func testRapidSelectionAndPausedSeek() async throws {
    guard let root = ProcessInfo.processInfo.environment["FM_SILENT_FIXTURES"] else {
      throw XCTSkip("Requires generated silent audio")
    }
    let player = AudioStreaming.AudioPlayer()
    player.muted = true
    defer { player.stop() }
    let base = URL(fileURLWithPath: root)
    var ids = Set<UUID>()
    for n in 0..<100 {
      let url = base.appendingPathComponent(n.isMultiple(of: 2) ? "sample.mp3" : "sample.wav")
      ids.insert(player.play(url: url, headers: [:]))
      try await Task.sleep(for: .milliseconds(30))
    }
    XCTAssertEqual(ids.count, 100)
    try await Task.sleep(for: .milliseconds(650))
    XCTAssertGreaterThan(player.progress, 0)
    player.pause()
    for target in [1.0, 6.0, 2.0] { player.seek(to: target) }
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(player.state, .paused)
    XCTAssertEqual(player.progress, 2, accuracy: 0.1)
    player.resume()
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertTrue((2.05...3.5).contains(player.progress))
    for rate in PlaybackRate.allCases {
      player.rate = Float(rate.asDouble)
      player.seek(to: 1)
      try await Task.sleep(for: .milliseconds(450))
      XCTAssertGreaterThan(player.progress, 1.01, "rate: " + String(rate.asDouble))
    }
  }

  @MainActor
  func testSpecialPathRescanRetryAndPlayback() async throws {
    let client = try davFixture()
    let name = "中文 # % & 🎵 e\u{301}.wav"
    let base = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["FM_SILENT_FIXTURES"]))
    for _ in 0..<2 {
      let remote = try await client.propfind(relativePath: "retry")
      XCTAssertEqual(remote.map(\.relativePath), ["retry/" + name])
      var local = [URL]()
      for try await group in LocalLibraryIndexer.audioFiles(in: base) {
        local += group.filter { $0.1.relativePath == name }.map { $0.0 }
      }
      XCTAssertEqual(local.count, 1)
      for url in [try XCTUnwrap(local.first), client.absoluteURL(for: try XCTUnwrap(remote.first).relativePath)] {
        let player = AudioStreaming.AudioPlayer()
        player.muted = true
        defer { player.stop() }
        player.play(url: url, headers: url.isFileURL ? [:] : client.requestHeaders)
        for _ in 0..<80 where player.progress < 0.1 { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertGreaterThan(player.progress, 0)
      }
    }
  }

  @MainActor
  func testSilentPlayback() async throws {
    guard let root = ProcessInfo.processInfo.environment["FM_SILENT_FIXTURES"] else {
      throw XCTSkip("Set FM_SILENT_FIXTURES to a directory of generated silent audio")
    }
    let base = URL(fileURLWithPath: root)
    var sources = [base]
    if let address = ProcessInfo.processInfo.environment["FM_LOOPBACK_AUDIO"],
       let server = URL(string: address), server.host == "127.0.0.1" { sources.append(server) }
    for location in sources {
      for file in ["sample.wav", "sample.flac", "sample.mp3", "sample.aac", "broken.flac", "broken.mp3"] {
        let player = AudioStreaming.AudioPlayer()
        player.muted = true
        defer { player.stop() }
        player.play(url: location.appendingPathComponent(file))
        let broken = file.hasPrefix("broken")
        for _ in 0..<60 {
          if player.progress > 0.1 || player.state == .error { break }
          try await Task.sleep(for: .milliseconds(40))
        }
        let label = location.scheme! + " " + file
        if broken {
          XCTAssertEqual(player.state, .error, label)
        } else {
          XCTAssertGreaterThan(player.progress, 0.1, label)
          guard player.progress > 0.1 else { continue }
          player.seek(to: 3)
          try await Task.sleep(for: .milliseconds(650))
          XCTAssertGreaterThan(player.progress, 3.05, label)
        }
        try await Task.sleep(for: .milliseconds(50))
      }
    }
  }
}
#endif
