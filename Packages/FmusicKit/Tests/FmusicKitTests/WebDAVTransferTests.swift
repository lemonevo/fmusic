import Foundation
import os
import XCTest
@testable import fmusicKit

private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
  private static let attempts = OSAllocatedUnfairLock(initialState: [String: Int]())

  static func count(_ path: String, increment: Bool = false) -> Int {
    attempts.withLock { counts in
      if increment { counts[path, default: 0] += 1 }
      return counts[path, default: 0]
    }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    let url = request.url!
    var status = 200
    var headers = [String: String]()
    var data = Data()
    switch url.lastPathComponent {
    case let name where name.hasPrefix("encoding-"):
      data = lyricFixtures[name] ?? Data()
    case "music":
      status = 207
      data = Data("""
      <multistatus xmlns="DAV:"><response><href>/music/</href>
      <propstat><prop><resourcetype><collection/></resourcetype></prop>
      <status>HTTP/1.1 200 OK</status></propstat></response>
      <response><href>/music/a.mp3</href><propstat><prop><resourcetype/></prop>
      <status>HTTP/1.1 200 OK</status></propstat></response>
      <response><href>/music/b.mp3</href><propstat><prop><resourcetype/></prop>
      <status>HTTP/1.1 200 OK</status></propstat></response></multistatus>
      """.utf8)
    case "recover", "denied", "cancel":
      let attempt = Self.count(url.lastPathComponent, increment: true)
      if url.lastPathComponent == "denied" {
        status = 403
      } else if attempt == 1 || url.lastPathComponent == "cancel" {
        status = 503
      } else {
        status = 207
        data = Data("""
        <multistatus xmlns="DAV:"><response><href>/music/recover/</href>
        <propstat><prop><resourcetype><collection/></resourcetype></prop>
        <status>HTTP/1.1 200 OK</status></propstat></response></multistatus>
        """.utf8)
      }
    case "ignore.mp3":
      data = Data(count: 512 * 1024)
    case "晴天.jpg", "cover.jpg":
      data = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
    case "lyrics.lrc":
      data = Data("[00:01]新歌词".utf8)
    case "large.flac", "wrong.flac":
      let bytes = request.value(forHTTPHeaderField: "Range")!.dropFirst(6).split(separator: "-")
      let start = Int(bytes[0])!
      let end = Int(bytes[1])!
      status = 206
      let actual = url.lastPathComponent == "wrong.flac" ? start + 1 : start
      headers["Content-Range"] = "bytes \(actual)-\(end)/524288"
      data = Data(repeating: start == 0 ? 0 : 7, count: end - start + 1)
      if start == 0 {
        // Last FLAC block is 256 KiB. Bytes after the first request must be appended.
        data.replaceSubrange(0 ..< 8, with: [102, 76, 97, 67, 0x86, 4, 0, 0])
      }
    default:
      status = 503
    }
    headers["Content-Length"] = String(data.count)
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
}

final class WebDAVTransferTests: XCTestCase {
  private func client() -> WebDAVClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FixtureProtocol.self]
    return WebDAVClient(
      baseURL: URL(string: "https://fixture.invalid/music/")!, credentials: LoginCredentials(),
      session: URLSession(configuration: configuration)
    )
  }

  private func entry(_ path: String, etag: String? = "a") -> WebDAVEntry {
    .init(relativePath: path, isDirectory: false, size: 524288, lastModified: nil, contentType: nil, etag: etag)
  }

  func testExactDirectoryLimitAndTruncatedListing() async throws {
    let exact = try await WebDAVLibraryIndexer.enumerate(client: client(), limit: 2)
    XCTAssertFalse(exact.truncated)
    XCTAssertEqual(exact.entries.count, 2)
    let partial = try await WebDAVLibraryIndexer.enumerate(client: client(), limit: 1)
    XCTAssertTrue(partial.truncated)
    XCTAssertEqual(partial.entries.count, 1)
  }

  func testRedirectDropsDAVConditionAndKeepsRange() {
    let url = URL(string: "https://fixture.invalid/music/song.flac")!
    var original = URLRequest(url: url)
    original.setValue("bytes=131072-262143", forHTTPHeaderField: "Range")
    original.setValue("\"dav\"", forHTTPHeaderField: "If-Match")
    var proposed = URLRequest(url: URL(string: "https://download.invalid/song.flac")!)
    proposed.setValue("\"dav\"", forHTTPHeaderField: "If-Match")
    let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil)!
    let task = URLSession.shared.dataTask(with: original)
    defer { task.cancel() }
    WebDAVMetadataRedirect().urlSession(
      .shared, task: task, willPerformHTTPRedirection: response, newRequest: proposed
    ) { request in
      XCTAssertNil(request?.value(forHTTPHeaderField: "If-Match"))
      XCTAssertEqual(request?.value(forHTTPHeaderField: "Range"), "bytes=131072-262143")
      XCTAssertEqual(request?.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    }
  }

  func testDirectoryRetryPolicy() {
    XCTAssertEqual(WebDAVClient.listingRetryDelay(for: URLError(.timedOut), retries: 0), .milliseconds(400))
    XCTAssertEqual(WebDAVClient.listingRetryDelay(for: URLError(.networkConnectionLost), retries: 1), .milliseconds(1200))
    XCTAssertNil(WebDAVClient.listingRetryDelay(for: URLError(.timedOut), retries: 2))
    XCTAssertNil(WebDAVClient.listingRetryDelay(for: URLError(.cancelled), retries: 0))
    XCTAssertNil(WebDAVClient.listingRetryDelay(for: WebDAVError.invalidResponse, retries: 0))
    XCTAssertNil(WebDAVClient.listingRetryDelay(for: WebDAVError.unauthorized, retries: 0))
  }

  func testTemporaryDirectoryFailureRecovers() async throws {
    let results = try await client().propfind(relativePath: "recover")
    XCTAssertTrue(results.isEmpty)
    XCTAssertEqual(FixtureProtocol.count("recover"), 2)
  }

  func testPermanentFailureIsNotRetried() async throws {
    do {
      _ = try await client().propfind(relativePath: "denied")
      XCTFail("Expected a failed listing")
    } catch WebDAVError.requestFailed(statusCode: 403) {}
    XCTAssertEqual(FixtureProtocol.count("denied"), 1)
  }

  func testCancellationStopsDirectoryRetries() async throws {
    let dav = client()
    let task = Task { try await dav.propfind(relativePath: "cancel") }
    for _ in 0 ..< 100 where FixtureProtocol.count("cancel") == 0 {
      try await Task.sleep(for: .milliseconds(5))
    }
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("Expected cancellation")
    } catch is CancellationError {}
    XCTAssertEqual(FixtureProtocol.count("cancel"), 1)
  }

  func testIgnoredRangeStopsAtInitialPrefix() async throws {
    let data = try await client().metadataPrefix(for: entry("ignore.mp3"))
    XCTAssertEqual(data.count, 128 * 1024)
  }

  func testLargeFLACRequestsOnlyMissingBytes() async throws {
    let data = try await client().metadataPrefix(for: entry("large.flac"))
    XCTAssertEqual(data.count, 256 * 1024 + 8)
    XCTAssertEqual(data[128 * 1024], 7)
  }

  func testIncorrectPartialResponseRejected() async throws {
    do {
      _ = try await client().metadataPrefix(for: entry("wrong.flac"))
      XCTFail("Wrong range accepted")
    } catch WebDAVError.unreadableRange {}
  }

  func testTagSizeLimits() {
    let id3 = Data([73, 68, 51, 4, 0, 0, 0, 16, 0, 0])
    XCTAssertEqual(WebDAVMetadataRange.requiredBytes(id3, extension: "mp3"), 262144 + 32768 + 10)
    let huge = Data([102, 76, 97, 67, 0x86, 255, 255, 255])
    XCTAssertEqual(WebDAVMetadataRange.requiredBytes(huge, extension: "flac"), 2 * 1024 * 1024)
  }

  func testETagAndIndependentSidecarRefresh() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("index.plist")
    let audio = entry("lyrics.flac")
    let old = entry("lyrics.lrc")
    let changed = entry("lyrics.lrc", etag: "b")
    var index = WebDAVScanIndex()
    index.audio[audio.relativePath] = .init(audio)
    index.lyrics[audio.relativePath] = .init(old, data: Data("旧歌词".utf8))
    try index.save(to: url)
    var existing = [audio.relativePath: WebDAVExistingFileInfo(size: audio.size, lastModified: Date())]
    func plan(_ song: WebDAVEntry, _ lyrics: WebDAVEntry?, complete: Bool = true) async throws -> WebDAVLibraryIndexer.Plan {
      let entries = [song, lyrics].compactMap { $0 }
      return try await WebDAVLibraryIndexer.planScan(
        [song], files: Dictionary(uniqueKeysWithValues: entries.map { ($0.relativePath, $0) }),
        existing: existing, indexURL: url, client: client(), staging: root, complete: complete
      )
    }
    let unchanged = try await plan(audio, old)
    XCTAssertTrue(unchanged.audio.isEmpty)
    XCTAssertFalse(unchanged.attachments.changed)
    existing[audio.relativePath]?.missingArtwork = true
    let repair = try await plan(audio, old)
    XCTAssertEqual(repair.audio.map(\.relativePath), [audio.relativePath])
    existing[audio.relativePath]?.missingArtwork = false
    let updated = try await plan(audio, changed)
    XCTAssertTrue(updated.audio.isEmpty)
    XCTAssertTrue(updated.attachments.lyrics[audio.relativePath]?.stamp.matches(changed) == true)
    let modified = try await plan(entry("lyrics.flac", etag: "b"), old)
    XCTAssertEqual(modified.audio.count, 1)
    let removed = try await plan(audio, nil)
    XCTAssertEqual(removed.attachments.removedLyrics, [audio.relativePath])
    let incomplete = try await plan(audio, nil, complete: false)
    XCTAssertTrue(incomplete.attachments.removedLyrics.isEmpty)
  }
}

extension WebDAVTransferTests {
  func testRetryReadsOnlyFailedSongsAndProtectsOtherFiles() async throws {
    let good = entry("good.flac")
    let failed = entry("failure.flac")
    var report = WebDAVReport()
    report.failures = [.init(path: failed.relativePath, reason: "HTTP 503", key: failed.relativePath, kind: "audio")]
    let result = try await WebDAVReport.$retry.withValue(report) {
      try await WebDAVLibraryIndexer.planScan(
        [good, failed], files: [:], existing: [:], indexURL: nil, client: client(),
        staging: FileManager.default.temporaryDirectory, complete: true
      )
    }
    XCTAssertEqual(result.audio.map(\.relativePath), [failed.relativePath])
    XCTAssertEqual(result.needsRead, [failed.relativePath])
    XCTAssertTrue(result.attachments.removedCovers.isEmpty)
  }
}

extension WebDAVTransferTests {
  func testRetryDoesNotSilentlySucceedForDisappearedFiles() async throws {
    var report = WebDAVReport()
    report.failures = [
      .init(path: "missing.flac", reason: "503", key: "missing.flac", kind: "audio"),
      .init(path: "gone.lrc", reason: "503", key: "gone.flac", kind: "lyrics"),
    ]
    let plan = try await WebDAVReport.$retry.withValue(report) {
      try await WebDAVLibraryIndexer.planScan(
        [], files: [:], existing: [:], indexURL: nil, client: client(),
        staging: FileManager.default.temporaryDirectory, complete: true
      )
    }
    XCTAssertEqual(Set(plan.attachments.failures.map(\.path)), ["missing.flac", "gone.lrc"])
    XCTAssertTrue(plan.audio.isEmpty)
  }

  func testPartialReportDoesNotAdvanceLastCompleteSync() throws {
    let account = try XCTUnwrap(AccountInfo.create(basedOnIdent: "test-" + UUID().uuidString.replacingOccurrences(of: "-", with: "")))
    defer {
      for key in ["latest", "success"] {
        UserDefaults.standard.removeObject(forKey: LibraryPreferences.key(account, "sync", key))
      }
    }
    var report = WebDAVReport()
    report.save(account)
    let success = try XCTUnwrap(WebDAVReport.lastSuccess(account))
    report.partialRetry = true
    report.save(account)
    XCTAssertTrue(WebDAVReport.latest(account)?.partialRetry == true)
    XCTAssertEqual(WebDAVReport.lastSuccess(account), success)
  }
}

extension WebDAVTransferTests {
  func testCheckpointSkipsOnlyCommittedUnchangedTracks() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("checkpoint.plist")
    let tracks = [entry("ok.flac"), entry("changed.flac", etag: "b"), entry("missing.flac"), entry("unknown.mp3", etag: nil)]
    var saved = WebDAVScanIndex()
    var existing = [String: WebDAVExistingFileInfo]()
    for track in tracks {
      saved.audio[track.relativePath] = .init(entry(track.relativePath))
      if track.relativePath != "missing.flac" {
        existing[track.relativePath] = .init(size: track.size, lastModified: Date())
      }
    }
    try await saved.persist(at: url)
    let plan = try await WebDAVLibraryIndexer.planScan(
      tracks, files: Dictionary(uniqueKeysWithValues: tracks.map { ($0.relativePath, $0) }),
      existing: existing, indexURL: nil, checkpoint: .load(from: url), client: client(), staging: dir, complete: true
    )
    XCTAssertEqual(plan.needsRead, ["changed.flac", "missing.flac", "unknown.mp3"])
    XCTAssertFalse(plan.previous.complete)
  }

  @MainActor
  func testListingPreviewRespectsEntryLimit() async throws {
    var paths = [String]()
    let listing = try await WebDAVLibraryIndexer.enumerate(client: client(), limit: 1) {
      paths.append(contentsOf: $0.map(\.relativePath))
    }
    XCTAssertEqual(paths, listing.entries.map(\.relativePath))
    XCTAssertTrue(listing.truncated)
  }

  func testLocalProgressiveEnumerationAndMissingFolder() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    for i in 0..<140 { try Data([1]).write(to: dir.appendingPathComponent("\(i).flac")) }
    try Data([2]).write(to: dir.appendingPathComponent("ignore.txt"))
    var counts = [Int]()
    for try await files in LocalLibraryIndexer.audioFiles(in: dir) { counts.append(files.count) }
    XCTAssertEqual(counts, [6, 128, 6])
    do {
      for try await _ in LocalLibraryIndexer.audioFiles(in: dir.appendingPathComponent("missing")) {}
      XCTFail("Unreadable folders cannot authorize cleanup")
    } catch {}
  }
}

extension WebDAVTransferTests {
  func testSongCoverAndFolderCoverAreIndexedIndependently() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = entry("晴天.mp3")
    let files = [file, entry("晴天.jpg"), entry("cover.jpg")]
    let plan = try await WebDAVLibraryIndexer.planScan([file],
      files: Dictionary(uniqueKeysWithValues: files.map { ($0.relativePath, $0) }),
      existing: [:], indexURL: nil, client: client(), staging: root, complete: true)
    XCTAssertEqual(plan.attachments.covers[file.relativePath]?.stamp.path, "晴天.jpg")
    XCTAssertEqual(plan.attachments.covers[file.directoryPath]?.stamp.path, "cover.jpg")
    let audio = root.appendingPathComponent("晴天.mp3")
    let path = root.appendingPathComponent("晴天.jpg")
    try Data("corrupt".utf8).write(to: path)
    XCTAssertNil(LocalLibraryIndexer.sidecarArtwork(for: audio))
    let staged = try XCTUnwrap(plan.attachments.covers[file.relativePath]?.url)
    try Data(contentsOf: staged).write(to: path)
    XCTAssertNotNil(LocalLibraryIndexer.sidecarArtwork(for: audio))
  }

  func testReleaseSourcesAndKuwo() throws {
    XCTAssertEqual(ReleaseLookup.order, [.netease, .qqmusic, .kuwo, .musicBrainz])
    let response = Data("""
      {'abslist':[{'MUSICRID':'MUSIC_1','ARTIST':'徐良&汪苏泷','SONGNAME':'后会无期','DURATION':'210',
      'ALBUM':'不良少年','web_albumpic_short':'120/a/b.jpg'}]}
      """.utf8)
    let item = try XCTUnwrap(ReleaseLookup.kuwo(response).first)
    XCTAssertEqual(item.duration, 210000)
    XCTAssertEqual(item.artist, "徐良, 汪苏泷")
    XCTAssertEqual(item.artworkURL?.absoluteString, "https://img1.kuwo.cn/star/albumcover/500/a/b.jpg")
  }

  func testCAAUsesOfficialReleaseNotRecording() throws {
    let response = Data("""
      {"recordings":[{"id":"recording","title":"Hello","length":295000,"artist-credit":[{"name":"Adele"}],
      "releases":[{"id":"d6100000-0000-0000-0000-000000000000","title":"Bootleg","status":"Bootleg"},
      {"id":"d6200000-0000-0000-0000-000000000000","title":"25","status":"Official"}]}]}
      """.utf8)
    let items = try ReleaseLookup.brainz(response)
    XCTAssertEqual(items.count, 1)
    XCTAssertEqual(items.first?.artworkURL?.absoluteString, "https://coverartarchive.org/release/d6200000-0000-0000-0000-000000000000/front-500")
  }
}

private let lyricFixtures: [String: Data] = {
  let text = "[00:01.20]天空的星星和月亮\r\n[00:03]我在等你回來"
  var result = ["encoding-utf8.lrc": Data(text.utf8), "encoding-bom.lrc": Data(("\u{feff}" + text).utf8)]
  for (key, encoding) in [("le", String.Encoding.utf16LittleEndian), ("be", .utf16BigEndian)] {
    result["encoding-" + key + ".lrc"] = text.data(using: encoding)
    result["encoding-bom-" + key + ".lrc"] = ("\u{feff}" + text).data(using: encoding)
  }
  for (key, codec) in [("big", CFStringEncodings.big5), ("gb", .GB_18030_2000), ("gbk", .GBK_95)] {
    result["encoding-" + key + ".lrc"] = text.data(using: .init(rawValue:
      CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(codec.rawValue))))
  }
  return result
}()

extension WebDAVTransferTests {
  func testLocalAndRemoteLyricEncodings() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    XCTAssertEqual(lyricFixtures.count, 9)
    let expected = "[00:01.20]天空的星星和月亮\n[00:03]我在等你回來"
    for (name, data) in lyricFixtures {
      let url = root.appendingPathComponent(name)
      try data.write(to: url)
      XCTAssertEqual(FileSourceMetadataReader.sidecarLyrics(for: url.deletingPathExtension().appendingPathExtension("mp3")), expected, name)
      let file = await WebDAVAttachments.fetch(.init(key: name, candidates: [entry(name)], cover: false),
                                               client: client(), staging: root)
      XCTAssertEqual(try String(contentsOf: XCTUnwrap(file?.url), encoding: .utf8), expected, name)
    }
  }

  func testMixedTimestamps() throws {
    let text = "[offset:-200]\r\n[00:01.2][00:02]甲\r\n\r\n[00:02]乙\n[00:84]错误\n[xx]错误"
    let lyrics = try XCTUnwrap(LyricsTextParser.parse(data: Data(text.utf8)).lyrics.first)
    XCTAssertEqual(lyrics.offset, -200)
    XCTAssertEqual(lyrics.line.map(\.start), [1200, 2000, 2000])
    XCTAssertEqual(lyrics.line.map(\.value), ["甲","甲","乙"])
    XCTAssertNil(LyricsSidecarReader.text(from: Data([0,0,0,0])))
  }
}

extension WebDAVTransferTests {
  func testEmbeddedFrontThenSiblingThenFolder() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("曲目.flac")
    let sibling = dir.appendingPathComponent("曲目.PNG")
    let red = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"))
    let blue = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYPgPAAEDAQAIicLsAAAAAElFTkSuQmCC"))
    let green = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNg+M8AAAICAQB7CYF4AAAAAElFTkSuQmCC"))
    func block(_ bytes: Data, type: UInt8, last: Bool) -> Data {
      var body = Data(repeating: 0, count: 32)
      body[3] = type
      body[31] = UInt8(bytes.count)
      body.append(bytes)
      return Data([last ? 134 : 6, 0, 0, UInt8(body.count)]) + body
    }
    try green.write(to: dir.appendingPathComponent("Front.PNG"))
    try blue.write(to: sibling)
    let header = Data("fLaC".utf8)
    try (header + block(blue, type: 4, last: false) + block(red, type: 3, last: true)).write(to: file)
    func read() async -> Data? {
      await FileSourceMetadataReader.read(fileURL: file, rootURL: dir,
        folderArtwork: LocalLibraryIndexer.folderArtwork(in: dir))?.artwork
    }
    let embedded = await read()
    XCTAssertEqual(embedded, ArtworkImageEncoder.compressedData(from: red))
    let broken = Data(red.prefix(34))
    try (header + block(broken, type: 3, last: true)).write(to: file)
    let side = await read()
    XCTAssertEqual(side, ArtworkImageEncoder.compressedData(from: blue))
    try broken.write(to: sibling)
    let folder = await read()
    XCTAssertEqual(folder, ArtworkImageEncoder.compressedData(from: green))
  }

  @MainActor
  func testReleaseFallbackMatrix() async throws {
    let queries = [
      OnlineLyricsQuery(title: "素颜", artist: "许嵩, 何曼婷", album: "", duration: 239000),
      OnlineLyricsQuery(title: "他的猫", artist: "徐良, 杨曦", album: "", duration: 219000),
      OnlineLyricsQuery(title: "City Of Stars", artist: "Ryan Gosling, Emma Stone", album: "", duration: 150000)
    ]
    for query in queries {
      for winner in ReleaseLookup.order {
        let match = await ReleaseLookup.$lookup.withValue({ source, q in
          if source != winner {
            switch source {
            case .netease: throw URLError(.timedOut)
            case .qqmusic: throw WebDAVError.requestFailed(statusCode: 429)
            default: return []
            }
          }
          return [OnlineLyricsCandidate(source: source, identifier: "fixture", title: q.title,
            artist: q.artist, album: "测试专辑", duration: q.duration, inlineLyrics: nil,
            artworkURL: nil, albumIdentifier: nil)]
        }) {
          await OnlineLyricsService.shared.resolveRelease(query)
        }
        XCTAssertEqual(match?.source, winner)
        XCTAssertEqual(match?.album, "测试专辑")
      }
    }
    let report = CoverAttempt()
    for issue in CoverAttempt.Issue.allCases {
      report.record(issue)
      report.finish(success: false)
      XCTAssertTrue(report.summary.contains(issue.label))
    }
  }
}
