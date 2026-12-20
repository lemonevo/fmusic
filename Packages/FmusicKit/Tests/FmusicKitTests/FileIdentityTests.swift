import CoreData
import Foundation
import XCTest
@testable import fmusicKit

final class FileIdentityTests: XCTestCase {
  private typealias Writer = FileSourceLibraryWriter

  private struct Track: FileSourceMediaItem {
    let playablePath: String
    let artistName: String
    var albumArtistName: String? = nil
    var albumName = "精选集"
    var idScope = "webdav"
    var stable: String?
    var songID: String { stable ?? Writer.stableID(prefix: "webdav_song_", value: playablePath) }
    var albumID: String {
      Writer.albumID(scope: idScope, key: Writer.albumKey(
        albumName: albumName, artist: artistName, albumArtist: albumArtistName,
        directory: (playablePath as NSString).deletingLastPathComponent
      ))
    }
    let title = "同一首歌"
    let replayGain: Float = -6.25
    let year = 2020, track = 1, duration = 180, size = 1234, bitrate = 320
    let contentType = "audio/flac"
    let addedDate = Date()
    var localFileURL: URL? = nil
    var genreName: String? { nil }
    var artwork: Data? { nil }
    var lyrics: String? = nil
  }

  private func withLibrary(_ body: (LibraryStorage, Account, NSManagedObjectContext) throws -> Void) throws {
    let model = try NSManagedObjectModel.managedObjectModel(forResource: CoreDataMigrationVersion.current.rawValue)
    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
    try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
    let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
    context.persistentStoreCoordinator = coordinator
    let library = LibraryStorage(context: context)
    let owner = library.createAccount(info: try XCTUnwrap(AccountInfo.create(basedOnIdent: "fixture-user")))
    try body(library, owner, context)
  }

  func testEmptyLocalFolderKeepsUnavailableSongUntilReconnect() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let source = root.appendingPathComponent("music")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let files = CacheFileManager(libraryDirectory: root.appendingPathComponent("cache"))
    let original = source.appendingPathComponent("A.flac")
    let moved = root.appendingPathComponent("elsewhere.flac")
    try Data([1,2,3]).write(to: original)
    try withLibrary { library, owner, _ in
      let item = Track(playablePath: "A.flac", artistName: "甲", idScope: "local",
                       stable: "local_song_test", localFileURL: original)
      Writer.write(items: [item], account: owner, accountInfo: owner.info, library: library, cacheFileManager: files)
      try library.commitCacheChanges()
      let song = try XCTUnwrap(library.getSongs(for: owner).first)
      try FileManager.default.moveItem(at: original, to: moved)
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: source.path).isEmpty)
      func missing() throws -> Set<NSManagedObjectID> {
        try LibraryHealth(songs: library.getSongs(for: owner), info: owner.info, files: files,
                          report: nil).ids(.localUnavailable)
      }
      XCTAssertEqual(try missing(), [song.objectID])
      try FileManager.default.moveItem(at: moved, to: original)
      XCTAssertTrue(try missing().isEmpty)
    }
  }

  func testLocalIdentityDoesNotMergeCopiesOrLoseHeaderEdits() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let original = root.appendingPathComponent("A.mp3")
    let audio = Data(repeating: 25, count: 400000)
    try audio.write(to: original)
    let stamp = try LocalTrackStamp.read(original, duration: 120)
    let record = LocalTrackIndex.Record(id: "local_song_old", stamp: stamp)
    var index = LocalTrackIndex(known: ["A.mp3": record.id], saved: ["A.mp3": record])
    try (Data(repeating: 7, count: 8192) + audio).write(to: original)
    let edited = try LocalTrackStamp.read(original, duration: 120)
    XCTAssertEqual(index.resolve(path: "A.mp3", stamp: edited, root: root), record.id)
    let copy = root.appendingPathComponent("B.mp3")
    try FileManager.default.copyItem(at: original, to: copy)
    let other = try LocalTrackStamp.read(copy, duration: 120)
    XCTAssertNotEqual(index.resolve(path: "B.mp3", stamp: other, root: root), record.id)
  }

  func testLocalRenameMoveReplacementAndFailedSibling() throws {
    try withLibrary { library, owner, _ in
      let manager = FileManager.default
      let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try manager.createDirectory(at: root.appendingPathComponent("专辑"), withIntermediateDirectories: true)
      let cache = CacheFileManager(libraryDirectory: root.appendingPathComponent("cache"))
      var path = "测试 # % & 🎵 e\u{301}.flac"
      var file = root.appendingPathComponent(path)
      try Data(repeating: 3, count: 12000).write(to: file)
      let storage = root.appendingPathComponent("index")
      func scan() throws -> Song {
        var known = [String: String]()
        for song in library.getSongs(for: owner) { known[song.url ?? ""] = song.id }
        var index = LocalTrackIndex(known: known, saved: LocalTrackIndex.load(storage))
        let id = index.resolve(path: path, stamp: try LocalTrackStamp.read(file, duration: 180), root: root)
        let item = Track(playablePath: path, artistName: "甲", idScope: "local", stable: id, localFileURL: file)
        Writer.write(items: [item], account: owner, accountInfo: owner.info, library: library, cacheFileManager: cache)
        _ = Writer.removeStaleEntries(library: library, account: owner, activeSongPaths: [path, "bad.mp3"],
          localIDs: [path: id], protectedPaths: ["bad.mp3"], cacheFileManager: cache)
        try library.commitCacheChanges()
        try index.save(to: storage, retainingPrevious: false)
        return try XCTUnwrap(library.getSong(for: owner, id: id))
      }
      let bad = library.createSong(account: owner)
      bad.id = "local_song_bad"
      bad.url = "bad.mp3"
      let deleted = library.createSong(account: owner)
      deleted.id = "local_song_deleted"
      deleted.url = "gone.mp3"
      let first = try scan()
      let original = first.objectID
      first.isFavorite = true
      first.playCount = 8
      first.managedObject.playProgress = 44
      let playlist = library.createPlaylist(account: owner)
      playlist.append(playables: [first])
      for newPath in ["新文件.flac", "专辑/新文件.flac", "专辑/新文件.flac"] {
        let next = root.appendingPathComponent(newPath)
        if next != file { try manager.moveItem(at: file, to: next) }
        path = newPath
        file = next
        let song = try scan()
        XCTAssertEqual(song.objectID, original)
        XCTAssertTrue(song.isFavorite)
        XCTAssertEqual(song.playCount, 8)
        XCTAssertEqual(playlist.items.count, 1)
        XCTAssertEqual(library.getSongs(for: owner).count, 2)
        XCTAssertEqual(bad.url, "bad.mp3")
        let link = try XCTUnwrap(cache.getAbsolutefmusicPath(relFilePath: XCTUnwrap(song.relFilePath)))
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: link.path), file.path)
      }
      try Data(repeating: 8, count: 12000).write(to: file)
      let replacement = try scan()
      XCTAssertNotEqual(replacement.objectID, original)
      XCTAssertFalse(replacement.isFavorite)
      XCTAssertEqual(replacement.playCount, 0)
      XCTAssertEqual(replacement.managedObject.playProgress, 0)
      XCTAssertEqual(library.getSongs(for: owner).count, 2)
    }
  }

  func testLooseTracksAndDuetSurviveRescan() throws {
    try withLibrary { library, owner, context in
      let tracks = [
        Track(playablePath: "1.flac", artistName: "汪苏泷", albumName: "万有引力"),
        Track(playablePath: "2.flac", artistName: "汪苏泷, By2", albumName: "万有引力"),
        Track(playablePath: "3.flac", artistName: "乙", albumName: "万有引力"),
        Track(playablePath: "4.flac", artistName: "徐良", albumName: "Unknown Album"),
        Track(playablePath: "5.flac", artistName: "许嵩", albumName: "未知专辑")
      ]
      for _ in 0..<2 {
        Writer.write(items: tracks, account: owner, accountInfo: owner.info, library: library, cacheFileManager: .shared)
        Writer.updateDenormalizedValues(account: owner, library: library)
        try context.save()
        let songs = library.getSongs(for: owner).sorted { ($0.url ?? "") < ($1.url ?? "") }
        XCTAssertEqual(songs.count, 5)
        XCTAssertEqual(songs[0].album?.id, songs[1].album?.id)
        XCTAssertEqual(songs[1].artistDisplay, "汪苏泷, By2")
        XCTAssertNotEqual(songs[0].album?.id, songs[2].album?.id)
        XCTAssertNotEqual(songs[3].album?.id, songs[4].album?.id)
        XCTAssertEqual(library.getAlbums(for: owner).count, 4)
      }
    }
  }

  @MainActor func testIsolatedCoverSurvivesResolvedAlbum() throws {
    try withLibrary { library, owner, context in
      let track = Track(playablePath: "duet.flac", artistName: "徐良, 杨曦", albumName: "Unknown Album")
      Writer.write(items: [track], account: owner, accountInfo: owner.info, library: library, cacheFileManager: .shared)
      let song = try XCTUnwrap(library.getSongs(for: owner).first)
      let art = library.createArtwork(account: owner)
      art.relFilePath = URL(fileURLWithPath: "fixture-cover.png")
      song.artwork = art
      song.album?.artwork = art
      _ = MetadataBackfillService.shared.applyFields(album: "北京巷弄", artist: track.artistName,
        to: song, account: owner, library: library)
      try context.save()
      XCTAssertEqual(song.album?.name, "北京巷弄")
      XCTAssertEqual(song.artwork?.managedObject, art.managedObject)
      XCTAssertEqual(song.album?.artwork?.managedObject, art.managedObject)
    }
  }

  func testLegacyLooseArtworkIsNotInherited() throws {
    try withLibrary { library, owner, context in
      let old = library.createAlbum(account: owner)
      old.name = "Unknown Album"
      old.id = "webdav_album_v2_legacy"
      old.artwork = library.createArtwork(account: owner)
      for id in ["a", "b"] {
        let song = library.createSong(account: owner)
        song.id = "webdav_song_" + id
        song.album = old
        song.artwork = old.artwork
      }
      XCTAssertTrue(Writer.repairGroups(account: owner, library: library))
      try context.save()
      XCTAssertEqual(library.getAlbums(for: owner).count, 2)
      XCTAssertTrue(library.getSongs(for: owner).allSatisfy { $0.artwork == nil && $0.album?.artwork == nil })
      XCTAssertFalse(Writer.repairGroups(account: owner, library: library))
    }
    XCTAssertEqual(OnlineLyricsService.queryArtist("徐良[北京巷弄]", title: "北京巷弄"), "徐良")
    XCTAssertEqual(OnlineLyricsService.queryArtist("甲(乐队)", title: "歌曲"), "甲(乐队)")
  }

  func testFlacReplayGain() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    for (raw, expected) in [("-6.25 dB", Float(-6.25)), ("+2", Float(2)), ("NaN", nil), ("999 dB", nil)] {
      let tag = Data("REPLAYGAIN_TRACK_GAIN=\(raw)".utf8)
      let body = Data([0,0,0,0, 1,0,0,0, UInt8(tag.count),0,0,0]) + tag
      try (Data("fLaC".utf8) + Data([0x84,0,0,UInt8(body.count)]) + body).write(to: file)
      XCTAssertEqual(FlacTagReader.read(url: file)?.replayGain, expected)
    }
  }

  func testPlaylistEntryIdentitySurvivesReorderingDuplicateSongs() throws {
    try withLibrary { library, account, _ in
      let song = library.createSong(account: account)
      let playlist = library.createPlaylist(account: account)
      playlist.append(playables: [song, song])
      let original = playlist.items
      XCTAssertEqual(original.count, 2)
      let selected = try XCTUnwrap(original.last)
      playlist.movePlaylistItem(fromIndex: 1, to: 0)
      let index = try XCTUnwrap(playlist.getFirstIndex(item: selected))
      XCTAssertEqual(index, 0)
      playlist.remove(at: index)
      XCTAssertEqual(playlist.items.map(\.objectID), [try XCTUnwrap(original.first).objectID])
    }
  }

  func testSongListAndLyricsLookupUseActiveAccount() throws {
    try withLibrary { library, account, context in
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let files = CacheFileManager(libraryDirectory: root)
      let other = library.createAccount(info: try XCTUnwrap(AccountInfo.create(basedOnIdent: "other-user")))
      for owner in [account, other] {
        let tracks = [
          Track(playablePath: "a.flac", artistName: "甲", lyrics: "[00:01]歌词"),
          Track(playablePath: "b.flac", artistName: "乙"),
        ]
        Writer.write(items: tracks, account: owner, accountInfo: owner.info,
                     library: library, cacheFileManager: files)
      }
      try context.save()
      let all = library.getSongs(for: account)
      XCTAssertEqual(all.count, 2)
      XCTAssertTrue(all.allSatisfy { $0.replayGainTrackGain == -6.25 })
      XCTAssertEqual(try library.songListIDs(for: account, searchText: ""), all.map(\.managedObject.objectID))
      let filtered = try library.songListIDs(for: account, searchText: "同一首歌 甲 精选集")
      XCTAssertEqual(filtered.count, 1)
      XCTAssertEqual(try library.songsWithLyrics(for: account).map(\.managedObject.objectID), filtered)
    }
  }

  func testManualLyricsSurviveRescanAndEviction() throws {
    try withLibrary { library, account, context in
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let files = CacheFileManager(libraryDirectory: root)
      let track = Track(playablePath: "song.flac", artistName: "歌手", lyrics: "[00:01]本地歌词")
      func scan() throws {
        Writer.write(items: [track], account: account, accountInfo: account.info,
                     library: library, cacheFileManager: files)
        try context.save()
      }
      try scan()
      let song = try XCTUnwrap(library.getSongs(for: account).first)
      let standard = try XCTUnwrap(song.lyricsRelFilePath)
      let manual = try XCTUnwrap(files.createRelPath(forLyricsOf: song, manual: true))
      XCTAssertNotEqual(manual, standard)
      let selected = Data("[00:01]手动选择".utf8)
      let url = try XCTUnwrap(files.getAbsolutefmusicPath(relFilePath: manual))
      try files.writeDataExcludedFromBackup(data: selected, to: url, accountInfo: account.info)
      try scan()
      XCTAssertEqual(song.lyricsRelFilePath, manual)
      XCTAssertEqual(try files.cleanCache(
        for: account.info, limitBytes: 1, clearAudio: false, library: library,
        now: Date().addingTimeInterval(3600)
      ), 1)
      XCTAssertEqual(song.lyricsRelFilePath, manual)
      XCTAssertEqual(try Data(contentsOf: url), selected)
      try files.removeItem(at: url, accountInfo: account.info)
      try scan()
      XCTAssertEqual(song.lyricsRelFilePath, standard)
    }
  }

  func testAttachmentChangesKeepEditedLyricsAndRemoveOnlyMatchingCover() throws {
    try withLibrary { library, account, context in
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let files = CacheFileManager(libraryDirectory: root)
      let track = Track(playablePath: "hits/track.mp3", artistName: "歌手")
      Writer.write(items: [track], account: account, accountInfo: account.info,
                   library: library, cacheFileManager: files)
      try context.save()
      let song = try XCTUnwrap(library.getSongs(for: account).first)
      func entry(_ name: String) -> WebDAVEntry {
        .init(relativePath: name, isDirectory: false, size: 24, lastModified: nil, contentType: nil, etag: "v1")
      }
      func staged(_ name: String, _ value: String) throws -> WebDAVAttachments.File {
        let url = root.appendingPathComponent(UUID().uuidString)
        let data = Data(value.utf8)
        try data.write(to: url)
        return .init(stamp: .init(entry(name), data: data), url: url)
      }
      var next = WebDAVScanIndex()
      next.complete = true
      next.audio[track.playablePath] = .init(entry(track.playablePath))
      var changes = WebDAVAttachments()
      changes.lyrics[track.playablePath] = try staged("hits/track.lrc", "[00:01]新版歌词")
      changes.covers["hits"] = try staged("hits/Cover.JPG", "cached-cover")
      try changes.apply(previous: WebDAVScanIndex(), next: &next, account: account,
                        library: library, files: files, reread: [])
      try context.save()
      let lyrics = try XCTUnwrap(files.getAbsolutefmusicPath(relFilePath: XCTUnwrap(song.lyricsRelFilePath)))
      let cover = try XCTUnwrap(files.getAbsolutefmusicPath(relFilePath: XCTUnwrap(song.artwork?.relFilePath)))
      XCTAssertEqual(try String(contentsOf: lyrics, encoding: .utf8), "[00:01]新版歌词")
      XCTAssertEqual(try String(contentsOf: cover, encoding: .utf8), "cached-cover")
      try Data("new online lyrics".utf8).write(to: lyrics)
      let previous = next
      var removals = WebDAVAttachments()
      removals.removedLyrics.insert(track.playablePath)
      removals.removedCovers.insert("hits")
      try removals.apply(previous: previous, next: &next, account: account, library: library,
                         files: files, reread: [])
      try context.save()
      XCTAssertNotNil(song.lyricsRelFilePath)
      XCTAssertEqual(try String(contentsOf: lyrics, encoding: .utf8), "new online lyrics")
      XCTAssertNil(song.artwork?.relFilePath)
      XCTAssertFalse(FileManager.default.fileExists(atPath: cover.path))
      XCTAssertEqual(library.getSongs(for: account).count, 1)
    }
  }

  func testReleaseIdentity() {
    let a = Track(playablePath: "a/1.flac", artistName: "甲")
    XCTAssertNotEqual(a.albumID, Track(playablePath: "a/2.flac", artistName: "乙").albumID)
    XCTAssertNotEqual(a.albumID, Track(playablePath: "A/1.flac", artistName: "甲").albumID)
    XCTAssertNotEqual(a.albumID, Track(playablePath: "a/2.flac", artistName: "甲", albumName: "精选集 [EP]").albumID)
    XCTAssertEqual(a.albumID, Track(playablePath: "a/2.flac", artistName: "甲", albumName: " 精选集 ").albumID)
  }

  func testLegacyAlbumSplitAndCompilationSurviveRepeatedSync() throws {
    try withLibrary { library, account, context in
      let tracks = [
        Track(playablePath: "hits/A.flac", artistName: "甲"),
        Track(playablePath: "hits/a.flac", artistName: "乙"),
        Track(playablePath: "hits/a%20b.flac", artistName: "甲"),
        Track(playablePath: "hits/a b.flac", artistName: "甲"),
        Track(playablePath: "ost/CD1/1.flac", artistName: "甲", albumArtistName: "群星"),
        Track(playablePath: "ost/Disc 2/2.flac", artistName: "乙", albumArtistName: "群星")
      ]
      let legacy = library.createAlbum(account: account)
      legacy.id = "webdav_album_legacy"
      legacy.name = "精选集"
      legacy.isFavorite = true
      let existing = library.createSong(account: account)
      existing.id = tracks[0].songID
      existing.url = tracks[0].playablePath
      existing.album = legacy
      let wronglyMerged = library.createSong(account: account)
      wronglyMerged.id = tracks[1].songID
      wronglyMerged.url = tracks[1].playablePath
      wronglyMerged.album = legacy
      let priorCompilation = library.createAlbum(account: account)
      priorCompilation.id = "webdav_album_oldcompilation"
      priorCompilation.name = "精选集"
      priorCompilation.playCount = 22
      for track in tracks.suffix(2) {
        let member = library.createSong(account: account)
        member.id = track.songID
        member.url = track.playablePath
        member.album = priorCompilation
      }
      existing.playCount = 9
      existing.isFavorite = true
      try context.save()
      let original = existing.objectID
      let files = CacheFileManager(libraryDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
      for _ in 0 ..< 2 {
        Writer.write(items: tracks, account: account, accountInfo: account.info, library: library, cacheFileManager: files)
        Writer.removeStaleEntries(library: library, account: account,
                                  activeSongPaths: Set(tracks.map(\.playablePath)), cacheFileManager: files)
        Writer.deduplicateSongs(account: account, library: library)
        try context.save()
        XCTAssertEqual(library.getSongs(for: account).count, 6)
        XCTAssertEqual(library.getAlbums(for: account).count, 3)
        let compilation = try XCTUnwrap(library.getAlbums(for: account).first { $0.id == tracks[4].albumID })
        XCTAssertNotEqual(existing.album?.id, wronglyMerged.album?.id)
        XCTAssertEqual(compilation.objectID, priorCompilation.objectID)
        XCTAssertEqual(compilation.playCount, 22)
        XCTAssertEqual(compilation.artist?.name, "群星")
        XCTAssertEqual(Set(compilation.songs.compactMap { $0.asSong?.artist?.name }), ["甲", "乙"])
        XCTAssertEqual(existing.objectID, original)
        XCTAssertEqual(existing.playCount, 9)
        XCTAssertTrue(existing.isFavorite)
        XCTAssertTrue(existing.album?.isFavorite == true)
      }
    }
  }

  func testDuplicateRowsKeepPlaylistPositionsAndHistory() throws {
    try withLibrary { library, account, context in
      func add(_ path: String) -> Song {
        let song = library.createSong(account: account)
        song.id = "same-id"
        song.url = path
        song.title = "Song"
        return song
      }
      let cached = add("tracks/A.flac")
      cached.relFilePath = URL(string: "cached.flac")
      cached.playCount = 4
      let duplicate = add("tracks/A.flac")
      duplicate.playCount = 12
      duplicate.isFavorite = true
      duplicate.managedObject.rating = 5
      duplicate.managedObject.playProgress = 34
      duplicate.lastTimePlayed = Date()
      duplicate.lyricsRelFilePath = URL(string: "lyrics.xml")
      let distinct = add("tracks/a.flac")
      try context.save()
      let playlist = library.createPlaylist(account: account)
      playlist.append(playables: [duplicate, distinct, cached, duplicate])
      library.resolveSongsDuplicates(account: account, duplicates: [.init(id: cached.id, count: 3)])
      Writer.deduplicateSongs(account: account, library: library)
      try context.save()
      XCTAssertEqual(library.getSongs(for: account).count, 2)
      XCTAssertEqual(playlist.items.map { $0.playable.objectID }, [cached, distinct, cached, cached].map(\.objectID))
      XCTAssertTrue(cached.isFavorite)
      XCTAssertTrue(cached.isCached)
      XCTAssertEqual(cached.playCount, 12)
      XCTAssertEqual(cached.managedObject.playProgress, 34)
      XCTAssertEqual(cached.managedObject.rating, 5)
      XCTAssertEqual(cached.lyricsRelFilePath?.path, "lyrics.xml")
    }
  }
}

extension FileIdentityTests {
  func testLockedTrackSurvivesRescanAndUnlock() throws {
    try withLibrary { library, owner, _ in
      let track = Track(playablePath: UUID().uuidString + ".flac", artistName: "文件艺人")
      let fields = TrackFields(title: "编辑", artist: "新艺人", album: "手动专辑", year: 2025)
      let edit = TrackEdit(original: fields, fields: fields, albumID: "webdav_album_v2_edited", albumArtist: nil)
      let key = LibraryPreferences.key(owner.info, "edit", track.songID)
      defer { UserDefaults.standard.removeObject(forKey: key) }
      UserDefaults.standard.set(try JSONEncoder().encode(edit), forKey: key)
      let other = try XCTUnwrap(AccountInfo.create(basedOnIdent: "other-user"))
      XCTAssertNil(LibraryPreferences.edit(other, track.songID))
      func sync() {
        Writer.write(items: [track], account: owner, accountInfo: owner.info,
                     library: library, cacheFileManager: .shared)
      }
      sync()
      sync()
      let song = try XCTUnwrap(library.getSongs(for: owner).first)
      XCTAssertEqual(song.title, fields.title)
      XCTAssertEqual(song.year, fields.year)
      XCTAssertEqual(song.album?.name, fields.album)
      XCTAssertEqual(song.artist?.name, fields.artist)
      UserDefaults.standard.removeObject(forKey: key)
      sync()
      XCTAssertEqual(song.title, track.title)
      XCTAssertEqual(song.artist?.name, track.artistName)
      XCTAssertEqual(song.album?.name, track.albumName)
    }
  }

  @MainActor func testTrackCoverOverridesAlbumAndIgnoresMissingFile() async throws {
    try withLibrary { library, owner, _ in
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let album = library.createAlbum(account: owner)
      album.id = UUID().uuidString
      let song = library.createSong(account: owner)
      song.id = UUID().uuidString
      song.album = album
      let keys = [album.id, song.id].map { LibraryPreferences.key(owner.info, "cover", $0) }
      defer { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }
      for key in keys {
        let file = root.appendingPathComponent(key)
        try Data([1]).write(to: file)
        UserDefaults.standard.set(file.path, forKey: key)
      }
      XCTAssertEqual(song.imagePath(setting: .id3TagOnly), root.appendingPathComponent(keys[1]).path)
      try FileManager.default.removeItem(at: root.appendingPathComponent(keys[1]))
      XCTAssertEqual(song.imagePath(setting: .preferServerArtwork), album.chosenCover)
      XCTAssertNotNil(album.chosenCover)
    }
  }
}

extension FileIdentityTests {
  func testSourceTagsPreserveMissingFieldsAndLeaveFileUntouched() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".flac")
    defer { try? FileManager.default.removeItem(at: file) }
    let comment = Data("TITLE=原始标题".utf8)
    var block = Data([0, 0, 0, 0, 1, 0, 0, 0, UInt8(comment.count), 0, 0, 0])
    block.append(comment)
    let bytes = Data("fLaC".utf8) + Data([0x84, 0, 0, UInt8(block.count)]) + block
    try bytes.write(to: file)
    let fields = try await Song.sourceTags(file, fallback: TrackFields(title: "旧", artist: "艺人", album: "专辑", year: 2009))
    XCTAssertEqual(fields.title, "原始标题")
    XCTAssertEqual(fields.artist, "艺人")
    XCTAssertEqual(fields.album, "专辑")
    XCTAssertEqual(fields.year, 2009)
    XCTAssertEqual(try Data(contentsOf: file), bytes)
  }
}

extension FileIdentityTests {
  func testDifferentRecordingsStaySeparateAndDurationDoesNotChain() throws {
    try withLibrary { library, owner, context in
      let tracks = [
        Track(playablePath: "a.mp3", artistName: "A"),
        Track(playablePath: "b.flac", artistName: "A"),
        Track(playablePath: "long.flac", artistName: "A"),
        Track(playablePath: "live (Live).flac", artistName: "A"),
        Track(playablePath: "mix (Remastered).flac", artistName: "A"),
        Track(playablePath: "new.flac", artistName: "B"),
        Track(playablePath: "version.flac", artistName: "A"),
      ]
      Writer.write(items: tracks, account: owner, accountInfo: owner.info, library: library, cacheFileManager: .shared)
      for song in library.getSongs(for: owner) {
        if song.url == "b.flac" { song.remoteDuration = 182 }
        if song.url == "long.flac" { song.remoteDuration = 184 }
        if song.url == "version.flac" { song.title += "（伴奏版）" }
        _ = song.updateDuration()
      }
      try context.save()
      let groups = library.songVersionGroups(for: owner)
      XCTAssertEqual(groups.count, 1)
      XCTAssertEqual(groups.first?.versions.map(\.path), ["b.flac", "a.mp3"])
      XCTAssertEqual(library.getSongs(for: owner).count, tracks.count)
    }
  }

  @MainActor func testVersionChoicePreservesHistoryAndExpiresWhenSourceChanges() async throws {
    try withLibrary { library, owner, context in
      let id = UUID().uuidString
      let tracks = ["mp3", "flac"].map { Track(playablePath: id + "." + $0, artistName: "A") }
      Writer.write(items: tracks, account: owner, accountInfo: owner.info, library: library, cacheFileManager: .shared)
      let songs = library.getSongs(for: owner)
      let playlist = library.createPlaylist(account: owner)
      playlist.append(playables: songs)
      let first = try XCTUnwrap(songs.first)
      first.isFavorite = true
      first.playCount = 4
      let second = try XCTUnwrap(songs.last)
      second.playCount = 7
      try context.save()
      let group = try XCTUnwrap(library.songVersionGroups(for: owner).first)
      defer { group.choose(nil) }
      group.choose(second.id)
      let preferred = try library.preferredSongGroups(for: owner)
      XCTAssertEqual(preferred[second.objectID]?.plays, 11)
      XCTAssertEqual(preferred[second.objectID]?.favorite, true)
      XCTAssertEqual(first.playCount, 4)
      XCTAssertEqual(second.playCount, 7)
      XCTAssertTrue(first.isFavorite)
      XCTAssertEqual(playlist.items.count, 2)
      let other = library.createAccount(info: try XCTUnwrap(AccountInfo.create(basedOnIdent: "other-owner")))
      Writer.write(items: tracks, account: other, accountInfo: other.info, library: library, cacheFileManager: .shared)
      XCTAssertTrue(try library.preferredSongGroups(for: other).isEmpty)
      group.choose(nil, ignore: true)
      XCTAssertTrue(group.ignored)
      XCTAssertTrue(try library.preferredSongGroups(for: owner).isEmpty)
      group.choose(second.id)
      second.title += " (Live)"
      try context.save()
      XCTAssertTrue(try library.preferredSongGroups(for: owner).isEmpty)
      second.title = first.title
      try context.save()
      library.deleteSong(second)
      try context.save()
      XCTAssertTrue(try library.preferredSongGroups(for: owner).isEmpty)
      XCTAssertEqual(library.getSongs(for: owner).count, 1)
    }
  }
}

extension FileIdentityTests {
  func testFirstImportVisibleFromFreshContextsAcrossBatches() throws {
    try withLibrary { _, owner, context in
      try context.save()
      let id = owner.managedObject.objectID
      let files = CacheFileManager(libraryDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
      var start = 0
      for end in [6, 48, 55] {
        let writer = LibraryStorage(context: context)
        let account = writer.getAccount(managedObjectId: id)
        let tracks = (start..<end).map { Track(playablePath: "Album/\($0).flac", artistName: "测试") }
        Writer.write(items: tracks, account: account, accountInfo: account.info, library: writer, cacheFileManager: files)
        Writer.updateDenormalizedValues(account: account, library: writer)
        try context.save()
        let reader = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        reader.persistentStoreCoordinator = context.persistentStoreCoordinator
        let library = LibraryStorage(context: reader)
        let saved = library.getAccount(managedObjectId: id)
        XCTAssertEqual(library.getSongs(for: saved).count, end)
        XCTAssertEqual(library.getAlbums(for: saved).count, 1)
        XCTAssertEqual(library.getAlbums(for: saved).first?.songs.count, end)
        start = end
        context.reset()
      }
    }
  }
}

extension FileIdentityTests {
  func testLibraryHealthSeparatesRemoteErrorsAndLocalFilesWithoutDeleting() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = CacheFileManager(libraryDirectory: root)
    try withLibrary { library, owner, context in
      let other = library.createAccount(info: try XCTUnwrap(AccountInfo.create(basedOnIdent: "other-user")))
      let songs = (0..<7).map { i in
        let track = library.createSong(account: i == 6 ? other : owner)
        track.id = (i == 4 || i == 5 ? "local_song_" : "webdav_song_") + String(i)
        track.url = "track\(i).flac"
        return track
      }
      songs[1].relFilePath = URL(string: "songs/missing")
      songs[2].relFilePath = URL(string: "offline/missing")
      let local = try XCTUnwrap(files.createRelPath(for: songs[5]))
      let absolute = try XCTUnwrap(files.getAbsolutefmusicPath(relFilePath: local))
      try FileManager.default.createDirectory(at: absolute.deletingLastPathComponent(), withIntermediateDirectories: true)
      let original = root.appendingPathComponent("original.flac")
      try Data([1]).write(to: original)
      try FileManager.default.createSymbolicLink(at: absolute, withDestinationURL: original)
      songs[5].relFilePath = local
      try context.save()
      var report = WebDAVReport()
      report.failures = [.init(path: "cover.jpg", reason: "timeout", key: "track0.flac", kind: "cover"),
                         .init(path: "track3.flac", reason: "timeout", key: "track3.flac", kind: "audio")]
      let result = try LibraryHealth(songs: songs, info: owner.info, files: files, report: report)
      XCTAssertEqual(result.total, 6)
      XCTAssertEqual(result.ids(.missingCache), [songs[1].objectID])
      XCTAssertEqual(result.ids(.missingOffline), [songs[2].objectID])
      XCTAssertEqual(result.ids(.remoteReview), [songs[3].objectID])
      XCTAssertEqual(result.ids(.localUnavailable), [songs[4].objectID])
      XCTAssertEqual(result.ids(.missingLyrics).count, 6)
      XCTAssertEqual(result.ids(.missingCover).count, 6)
      XCTAssertFalse(context.hasChanges)
      XCTAssertEqual(try Data(contentsOf: original), Data([1]))
    }
  }

  func testReviewSeparatesLiveYearsAndRemixCredits() throws {
    try withLibrary { library, owner, context in
      let tracks = ["A (2020 Live)", "A (2024 Live)", "A (One Remix)", "A (Two Remix)"].map {
        Track(playablePath: $0 + ".flac", artistName: "Singer")
      }
      Writer.write(items: tracks, account: owner, accountInfo: owner.info, library: library, cacheFileManager: .shared)
      try context.save()
      let health = try library.checkLibrary(for: owner)
      XCTAssertTrue(health.groups.isEmpty)
      XCTAssertTrue(health.ids(.unknownArtist).isEmpty)
      XCTAssertTrue(health.ids(.unknownAlbum).isEmpty)
      XCTAssertTrue(LibraryHealth.unknown(" 未知專輯 ", artist: false))
      XCTAssertFalse(LibraryHealth.unknown("Unknown Pleasures", artist: false))
    }
  }
}

extension FileIdentityTests {
  func testCacheRepairKeepsMissingOfflineAndLocalReferences() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = CacheFileManager(libraryDirectory: root)
    try withLibrary { library, owner, context in
      let cached = library.createSong(account: owner)
      cached.id = "webdav_song_cache"
      cached.relFilePath = URL(string: "songs/stale")
      let local = library.createSong(account: owner)
      local.id = "local_song_original"
      local.relFilePath = URL(string: "songs/link")
      let offline = library.createSong(account: owner)
      offline.id = "webdav_song_pinned"
      offline.relFilePath = URL(string: "offline/pinned")
      offline.size = 4
      try context.save()
      XCTAssertEqual(try library.repairMissingAudio(for: owner, files: files), 1)
      XCTAssertNil(cached.relFilePath)
      XCTAssertNotNil(local.relFilePath)
      XCTAssertTrue(offline.isSavedOffline)
      let path = try XCTUnwrap(files.getAbsolutefmusicPath(relFilePath: XCTUnwrap(offline.relFilePath)))
      try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data([1,2]).write(to: path)
      XCTAssertFalse(LibraryHealth.readable(path, expected: offline.size))
      try Data([1,2,3,4]).write(to: path)
      XCTAssertTrue(LibraryHealth.readable(path, expected: offline.size))
    }
  }
}

extension FileIdentityTests {
  func testIndependentArtistCredits() throws {
    XCTAssertEqual(ArtistCredits("Earth, Wind & Fire feat. 甲").names, ["Earth, Wind & Fire", "甲"])
    XCTAssertEqual(ArtistCredits("A, a, B; b").display, "A, B")
    XCTAssertEqual(ArtistCredits(" 徐良、汪苏泷 ; 小凌 / 阿悄 & 徐良 feat. 甲 ft. 乙").names,
                   ["徐良", "汪苏泷", "小凌", "阿悄", "甲", "乙"])
    XCTAssertEqual(ArtistCredits("AC/DC, Simon & Garfunkel feat. Tyler, The Creator").names,
                   ["AC/DC", "Simon & Garfunkel", "Tyler, The Creator"])
    XCTAssertEqual(ArtistCredits("X & Y\0Alice\0ALICE").names, ["X & Y", "Alice"])
    try withLibrary { library, owner, context in
      let names = ["徐良", "徐良, 阿悄", "徐良, 汪苏泷", "徐良, 小凌"] + Array(repeating: "汪苏泷", count: 5)
      let tracks = names.enumerated().map {
        Track(playablePath: "\($0.offset).flac", artistName: $0.element,
              albumArtistName: $0.offset < 4 ? "徐良" : "汪苏泷", albumName: $0.offset < 4 ? "合作" : "独唱")
      }
      for _ in 0..<2 {
        Writer.write(items: tracks, account: owner, accountInfo: owner.info, library: library, cacheFileManager: .shared)
        Writer.updateDenormalizedValues(account: owner, library: library)
        try context.save()
        let artists = library.getArtists(for: owner)
        XCTAssertEqual(Set(artists.map(\.name)), ["徐良", "汪苏泷", "小凌", "阿悄"])
        for (name, count, albums) in [("徐良", 4, 1), ("汪苏泷", 6, 2)] {
          let artist = try XCTUnwrap(artists.first { $0.name == name })
          XCTAssertEqual(artist.songCount, count)
          XCTAssertEqual(artist.playables.count, count)
          XCTAssertEqual(artist.albumCount, albums)
          XCTAssertEqual(artist.albums.count, albums)
          XCTAssertEqual(library.getSongs(for: owner, whichContainsSongsWithArtist: artist).count, count)
          XCTAssertEqual(library.getAlbums(for: owner, whichContainsSongsWithArtist: artist).count, albums)
          let duet = try XCTUnwrap(artist.songs.first { $0.id == tracks[2].songID }?.asSong)
          XCTAssertEqual(duet.creatorName, "徐良, 汪苏泷")
          XCTAssertEqual(duet.performers.map(\.name), ["徐良", "汪苏泷"])
        }
      }
    }
  }

  func testMultipleArtistTagReaders() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let flac = directory.appendingPathComponent("artists.flac")
    var body = Data([0,0,0,0, 2,0,0,0])
    for name in ["X & Y", "汪苏泷"] {
      let tag = Data("ARTIST=\(name)".utf8)
      body += Data([UInt8(tag.count),0,0,0]) + tag
    }
    try (Data("fLaC".utf8) + Data([0x84,0,0,UInt8(body.count)]) + body).write(to: flac)
    XCTAssertEqual(ArtistCredits(try XCTUnwrap(FlacTagReader.read(url: flac)?.artist)).names, ["X & Y","汪苏泷"])
    let mp3 = directory.appendingPathComponent("artists.mp3")
    let value = Data([3]) + Data("徐良\0X & Y".utf8)
    let frame = Data("TPE1".utf8) + Data([0,0,0,UInt8(value.count),0,0]) + value
    try (Data("ID3".utf8) + Data([4,0,0,0,0,0,UInt8(frame.count)]) + frame + Data(repeating: 0, count: 512)).write(to: mp3)
    XCTAssertEqual(ArtistCredits(try XCTUnwrap(MP3TagReader.read(url: mp3)?.artist)).names, ["徐良","X & Y"])
  }
}
