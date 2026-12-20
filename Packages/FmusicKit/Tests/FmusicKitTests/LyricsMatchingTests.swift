import XCTest
@testable import fmusicKit

final class LyricsMatchingTests: XCTestCase {
  private func rank(
    _ title: String, queryTitle: String = "晴天", artist: String = "周杰伦",
    duration: Int = 180_000, album: String = "叶惠美",
    queryArtist: String = "周杰伦", source: OnlineLyricsSource = .netease
  ) -> ScoredCandidate? {
    let query = OnlineLyricsQuery(title: queryTitle, artist: queryArtist, album: "叶惠美", duration: 180_000)
    let candidate = OnlineLyricsCandidate(
      source: source, identifier: title, title: title, artist: artist, album: album, duration: duration,
      inlineLyrics: nil, artworkURL: nil, albumIdentifier: nil
    )
    guard let score = OnlineLyricsRanker.score(candidate: candidate, query: query) else { return nil }
    return ScoredCandidate(candidate: candidate, score: score)
  }

  func testRejectsVersionConflictsBeforeStrippingTitle() {
    for label in ["Live", "现场版", "伴奏", "翻唱", "DJ Remix", "Acoustic", "粤语版", "Sped Up", "Remastered"] {
      XCTAssertNil(rank("晴天（\(label)）"), label)
    }
    XCTAssertNil(rank("晴天", queryTitle: "晴天 (Live)"))
    XCTAssertNotNil(rank("晴天【现场版】", queryTitle: "晴天 (Live)"))
    XCTAssertNil(rank("夜曲 - Live", queryTitle: "晴天 - Live"))
    XCTAssertTrue(LyricsRecording.versionsMatch("Live Forever", "Live Forever (feat. A)"))
  }

  func testDurationAndIdentityEvidence() {
    XCTAssertNotNil(rank("晴天", duration: 183_000))
    XCTAssertNil(rank("晴天", duration: 198_000))
    XCTAssertNil(rank("晴天 (伴奏)", duration: 0))
    XCTAssertNil(rank("晴天", artist: "其他歌手"))
    XCTAssertNil(rank("晴天", duration: 0, album: "", queryArtist: ""))
    XCTAssertNotNil(rank("晴天", queryArtist: ""))
    XCTAssertEqual(LyricsRecording.durationTolerance(600_000), 8_000)
  }

  func testFormatAndProviderCannotPromoteWeakIdentity() throws {
    let exact = try XCTUnwrap(rank("晴天", source: .kugou))
    let weak = try XCTUnwrap(rank("晴天", album: "其他专辑", source: .lrclib))
    let equivalent = try XCTUnwrap(rank("晴天", duration: 181_000))
    let pool = ScoredCandidate.automaticPool([weak, exact, equivalent])
    XCTAssertEqual(pool.map { $0.candidate.source }, [.kugou, .netease])
  }

  func testConflictingCreditsAndHomophones() {
    XCTAssertNil(rank("晴天", artist: "周杰伦模仿秀"))
    XCTAssertNil(rank("晴天", artist: "乙 & 嘉宾", queryArtist: "甲 & 嘉宾"))
    XCTAssertNil(rank("晴天", artist: "甲 & 乙", queryArtist: "甲"))
    XCTAssertNotNil(rank("晴天", artist: "乙、甲", queryArtist: "甲 FEAT. 乙"))
    XCTAssertNil(rank("青天"))
    XCTAssertNotNil(rank("Qing Tian"))
    XCTAssertNotNil(rank("晴天", artist: "周杰倫"))
  }

  func testSubtitlesArePartOfTheSongIdentity() {
    XCTAssertNil(rank("序曲 - 第二章", queryTitle: "序曲 - 第一章"))
    XCTAssertNil(rank("序曲（下）", queryTitle: "序曲（上）"))
    XCTAssertNotNil(rank("晴天 - Live", queryTitle: "晴天（现场版）"))
    XCTAssertNotNil(rank("晴天 Live", queryTitle: "晴天（现场版）"))
  }

  func testRetryDeadlines() {
    let now = Date()
    var policy = LyricsRetryPolicy()
    policy.record("network", transient: true, now: now)
    policy.record("empty", transient: false, now: now)
    XCTAssertFalse(policy.allows("network", now: now.addingTimeInterval(89)))
    XCTAssertTrue(policy.allows("network", now: now.addingTimeInterval(90)))
    XCTAssertFalse(policy.allows("empty", now: now.addingTimeInterval(90)))
    XCTAssertTrue(policy.allows("empty", now: now.addingTimeInterval(86_400)))
  }
}

extension LyricsMatchingTests {
  @MainActor func testManualLyricImportAndBilingualExport() async throws {
    let text = "\u{feff}[offset:175]\n[00:02.125]first\t第一行\n[00:05.500]second"
    let match = try XCTUnwrap(OnlineLyricsService.importedMatch(Data(text.utf8), suffix: "LRC"))
    XCTAssertEqual(match.lineCount, 2)
    XCTAssertEqual(match.lines.first?.startMilliseconds, 2125)
    XCTAssertTrue(match.hasTranslation)
    let output = try XCTUnwrap(OnlineLyricsService.exportLyrics(match.text))
    XCTAssertEqual(output.suffix, "lrc")
    XCTAssertTrue(output.text.contains("[offset:175]"))
    let again = try XCTUnwrap(OnlineLyricsService.importedMatch(Data(output.text.utf8), suffix: output.suffix))
    XCTAssertEqual(again.lines.map(\.text), match.lines.map(\.text))
    XCTAssertEqual(again.lines.map(\.startMilliseconds), match.lines.map(\.startMilliseconds))
  }

  @MainActor func testManualPlainLyricsAndInvalidImports() async throws {
    let data = Data("纯文本歌词".utf8)
    let match = try XCTUnwrap(OnlineLyricsService.importedMatch(data, suffix: "txt"))
    XCTAssertEqual(OnlineLyricsService.exportLyrics(match.text)?.suffix, "txt")
    XCTAssertNil(OnlineLyricsService.importedMatch(data, suffix: "mp3"))
    XCTAssertNil(OnlineLyricsService.importedMatch(Data([0, 10, 0]), suffix: "lrc"))
    XCTAssertNil(OnlineLyricsService.importedMatch(Data(count: 2 * 1024 * 1024 + 1), suffix: "lrc"))
    XCTAssertNil(OnlineLyricsService.importedMatch(Data("   ".utf8), suffix: "txt"))
  }

  @MainActor func testSongTimingMigrationAndExplicitReset() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let account = try XCTUnwrap(AccountInfo.create(basedOnIdent: "test-a"))
    let other = try XCTUnwrap(AccountInfo.create(basedOnIdent: "test-b"))
    defaults.set(["song": 8200], forKey: "fmusic.desktopLyrics.songOffsets")
    XCTAssertEqual(TrackLyricTiming.value(account: account, id: "song", defaults: defaults), 5000)
    defaults.set(0, forKey: LibraryPreferences.key(account, "lyricOffset", "song"))
    XCTAssertEqual(TrackLyricTiming.value(account: account, id: "song", defaults: defaults), 0)
    defaults.set(-350, forKey: LibraryPreferences.key(other, "lyricOffset", "song"))
    XCTAssertEqual(TrackLyricTiming.value(account: other, id: "song", defaults: defaults), -350)
    XCTAssertEqual(TrackLyricTiming.value(account: account, id: "other", defaults: defaults), 0)
  }
}

extension LyricsMatchingTests {
  func testRecordingQualifiersAndAlternateLanguages() {
    XCTAssertNil(rank("晴天 (Live 2024)", queryTitle: "晴天 (Live 2018)"))
    XCTAssertNil(rank("晴天 (A Remix)", queryTitle: "晴天 (B Remix)"))
    XCTAssertNotNil(rank("晴天 (Live 2024)", queryTitle: "晴天（2024 现场版）"))
    XCTAssertNotNil(rank("晴天 (Korean)", queryTitle: "晴天（韩语版）"))
    XCTAssertNil(rank("晴天 (钢琴版)"))
    XCTAssertNil(rank("晴天", album: "叶惠美 (Live)"))
    XCTAssertNil(rank("晴天", duration: 0, album: "其他专辑"))
  }

  func testReleaseComparisonKeepsEditionsSeparate() {
    XCTAssertTrue(OnlineLyricsRanker.sameRelease("愛的樂章 - Single", "爱的乐章"))
    XCTAssertFalse(OnlineLyricsRanker.sameRelease("光", "光年之外"))
    XCTAssertFalse(OnlineLyricsRanker.sameRelease("Greatest Hits", "Greatest Hits II"))
    XCTAssertFalse(OnlineLyricsRanker.sameRelease("1989", "1989 (Deluxe Edition)"))
    XCTAssertFalse(OnlineLyricsRanker.sameRelease("", ""))
  }

  func testCrossReleaseCoverRequiresManualSelection() throws {
    let compilation = try XCTUnwrap(rank("晴天", album: "叶惠美精选"))
    XCTAssertFalse(compilation.permitsArtwork(expectedAlbum: "叶惠美", manual: false))
    XCTAssertTrue(compilation.permitsArtwork(expectedAlbum: "叶惠美", manual: true))
    let exact = try XCTUnwrap(rank("晴天", album: "葉惠美"))
    XCTAssertTrue(exact.permitsArtwork(expectedAlbum: "叶惠美", manual: false))
    XCTAssertFalse(try XCTUnwrap(rank("晴天", source: .lrclib)).permitsArtwork(expectedAlbum: "叶惠美", manual: true))
  }

  func testReleaseDetailRequiresTimingAndCorroboration() throws {
    let query = OnlineLyricsQuery(title: "坏女孩", artist: "徐良, 小凌", album: "", duration: 242000)
    func hit(_ source: OnlineLyricsSource, _ album: String, _ duration: Int) throws -> ScoredCandidate {
      let c = OnlineLyricsCandidate(source: source, identifier: album, title: query.title,
        artist: query.artist, album: album, duration: duration, inlineLyrics: nil,
        artworkURL: URL(string: "https://example.invalid/cover.jpg"), albumIdentifier: nil)
      return ScoredCandidate(candidate: c, score: try XCTUnwrap(OnlineLyricsRanker.score(candidate: c, query: query)))
    }
    let detail = try hit(.qqmusic, "不良少年", 246000)
    let other = try hit(.lrclib, "精选", 242000)
    XCTAssertNil(ScoredCandidate.preferredRelease([detail, other], query: query))
    let support = try hit(.lrclib, "不良少年", 242000)
    XCTAssertEqual(ScoredCandidate.preferredRelease([detail, support, other], query: query), "不良少年")
    let untimed = try hit(.qqmusic, "不良少年", 0)
    XCTAssertNil(ScoredCandidate.preferredRelease([untimed, support, other], query: query))
  }

  func testRecordingArtworkWhenAlbumIsAmbiguous() throws {
    let q = OnlineLyricsQuery(title: "素颜", artist: "许嵩, 何曼婷", album: "", duration: 239000)
    func entry(_ album: String, _ duration: Int, _ source: OnlineLyricsSource = .netease) throws -> ScoredCandidate {
      let c = OnlineLyricsCandidate(source: source, identifier: album, title: q.title,
        artist: "许嵩/何曼婷", album: album, duration: duration, inlineLyrics: nil,
        artworkURL: nil, albumIdentifier: nil)
      return ScoredCandidate(candidate: c, score: try XCTUnwrap(OnlineLyricsRanker.score(candidate: c, query: q)))
    }
    let matches = try [entry("精选", 239000), entry("素颜", 238608), entry("现场", 0),
                       entry("NetMusic", 239000), entry("其他", 239000, .lrclib), entry("合辑", 236500)]
    XCTAssertTrue(ScoredCandidate.ambiguousRelease(matches))
    XCTAssertEqual(ScoredCandidate.recordingCovers(matches, query: q).map(\.candidate.album), ["素颜", "精选"])
    let known = OnlineLyricsQuery(title: q.title, artist: q.artist, album: "指定专辑", duration: q.duration)
    XCTAssertTrue(ScoredCandidate.recordingCovers(matches, query: known).isEmpty)
  }

  func testReleaseAmbiguityIgnoresProviderBonus() throws {
    let a = try XCTUnwrap(rank("晴天", album: "精选一", source: .lrclib))
    let b = try XCTUnwrap(rank("晴天", album: "精选二", source: .kugou))
    XCTAssertTrue(ScoredCandidate.ambiguousRelease([a, b]))
    XCTAssertNil(ScoredCandidate.consensusRelease([a, a, b]))
    let c = try XCTUnwrap(rank("晴天", album: "精选一", source: .netease))
    XCTAssertEqual(ScoredCandidate.consensusRelease([a, b, c]), OnlineLyricsRanker.albumKey("精选一"))
    XCTAssertFalse(ScoredCandidate.ambiguousRelease([a, b, try XCTUnwrap(rank("晴天"))]))
  }

  func testMetadataCachesAreAccountScoped() throws {
    let a = try XCTUnwrap(AccountInfo.create(basedOnIdent: "server-a"))
    let b = try XCTUnwrap(AccountInfo.create(basedOnIdent: "server-b"))
    XCTAssertTrue(MetadataOverrideStore.scoped(a) === MetadataOverrideStore.scoped(a))
    XCTAssertFalse(MetadataOverrideStore.scoped(a) === MetadataOverrideStore.scoped(b))
  }
}

extension LyricsMatchingTests {
  func testProviderSearchFixtures() throws {
    let netease = Data(#"{"result":{"songs":[{"id":7,"name":"晴天"},{"id":8,"name":"晴天 Live"}]}}"#.utf8)
    XCTAssertEqual(try NetEaseLyricsProvider.decodeSearch(netease).map(\.id), [7, 8])
    let qq = Data(#"{"code":0,"data":{"song":{"itemlist":[{"mid":"abc","name":"晴天"}]}}}"#.utf8)
    XCTAssertEqual(try QQMusicLyricsProvider.decodeSearch(qq).first?.mid, "abc")
    XCTAssertTrue(try QQMusicLyricsProvider.decodeSearch(Data(#"{"code":403}"#.utf8)).isEmpty)
    let kugou = Data(#"{"data":{"info":[{"songname":"晴天","duration":269}]}}"#.utf8)
    XCTAssertEqual(try KugouLyricsProvider.decodeSearch(kugou).first?.duration, 269)
    let lrc = Data(#"[{"id":9,"trackName":"晴天"}]"#.utf8)
    XCTAssertEqual(try LRCLIBLyricsProvider.decodeSearch(lrc).first?.trackName, "晴天")
    let invalid = Data("broken".utf8)
    XCTAssertThrowsError(try NetEaseLyricsProvider.decodeSearch(invalid))
    XCTAssertThrowsError(try QQMusicLyricsProvider.decodeSearch(invalid))
    XCTAssertThrowsError(try KugouLyricsProvider.decodeSearch(invalid))
    XCTAssertThrowsError(try LRCLIBLyricsProvider.decodeSearch(invalid))
  }
}
