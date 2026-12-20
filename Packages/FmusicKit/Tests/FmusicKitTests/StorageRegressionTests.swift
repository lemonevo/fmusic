import CoreData
import XCTest
@testable import fmusicKit

final class StorageRegressionTests: XCTestCase {
  private enum Failure: Error { case interrupted }

  private func database(at url: URL? = nil) throws -> AsyncCoreDataAccessWrapper {
    let model = try NSManagedObjectModel.managedObjectModel(forResource: CoreDataMigrationVersion.current.rawValue)
    let container = NSPersistentContainer(name: "Regression", managedObjectModel: model)
    try container.persistentStoreCoordinator.addPersistentStore(
      ofType: url == nil ? NSInMemoryStoreType : NSSQLiteStoreType,
      configurationName: nil, at: url
    )
    return AsyncCoreDataAccessWrapper(persistentContainer: container)
  }

  func testFailureRecoveryUsingStoredQueue() async throws {
    let db = try database()
    try await db.perform { companion in
      let library = companion.library
      let account = library.createAccount(info: try XCTUnwrap(AccountInfo.create(basedOnIdent: "queue-test")))
      let songs = ["A", "truncated", "unsupported", "B"].map { id in
        let song = library.createSong(account: account)
        song.id = id
        return song
      }
      let queue = PlayQueueHandler(playerData: library.getPlayerData())
      queue.appendContextQueue(playables: songs)
      queue.setCurrentIndex(1)
      var recovery = PlaybackRecovery<String>()
      XCTAssertEqual(recovery.advance(in: queue, failure: .unsupported, repeatAll: false)?.id, "unsupported")
      XCTAssertEqual(recovery.advance(in: queue, failure: .unsupported, repeatAll: false)?.id, "B")
      XCTAssertNil(recovery.advance(in: queue, failure: .unsupported, repeatAll: false))
      recovery = PlaybackRecovery()
      queue.setCurrentIndex(0)
      queue.appendUserQueue(playables: [songs[3]])
      XCTAssertNil(recovery.advance(in: queue, failure: .access, repeatAll: true))
      XCTAssertEqual(queue.currentlyPlaying?.id, "A")
      XCTAssertEqual(recovery.advance(in: queue, failure: .missing, repeatAll: true)?.id, "B")
      XCTAssertEqual(queue.currentlyPlaying?.id, "B")
      library.getPlayerData().setUserQueuePlaying(false)
      queue.clearUserQueue()
      queue.setCurrentIndex(0)
      recovery = PlaybackRecovery()
      for expected in ["truncated", "unsupported", "B"] {
        XCTAssertEqual(recovery.advance(in: queue, failure: .missing, repeatAll: true)?.id, expected)
      }
      XCTAssertNil(recovery.advance(in: queue, failure: .missing, repeatAll: true))
      XCTAssertEqual(queue.currentlyPlaying?.id, "B")
    }
  }

  func testClearUpcomingKeepsCurrentHistoryAndDuplicateCounts() async throws {
    let db = try database()
    try await db.perform { companion in
      let library = companion.library
      let info = try XCTUnwrap(AccountInfo.create(basedOnIdent: "queue-test"))
      let account = library.createAccount(info: info)
      let songs = (0..<4).map { index in
        let song = library.createSong(account: account)
        song.id = "song-\(index)"
        song.remoteDuration = 30
        return song
      }
      let data = library.getPlayerData()
      let queue = PlayQueueHandler(playerData: data)
      queue.appendContextQueue(playables: songs + [songs[1]])
      queue.setCurrentIndex(1)
      queue.appendUserQueue(playables: [songs[3]])
      queue.clearUpcoming()
      XCTAssertEqual(queue.currentlyPlaying?.id, songs[1].id)
      XCTAssertEqual(queue.getAllPrevQueueItems().map(\.id), [songs[0].id])
      XCTAssertEqual(data.inactiveQueue.songCount, 2)
      XCTAssertEqual(queue.nextQueueCount + queue.userQueueCount, 0)
      data.setShuffle(true)
      queue.appendContextQueue(playables: [songs[2]])
      queue.appendUserQueue(playables: [songs[3], songs[0]])
      _ = queue.markAndGetPlayableAsPlaying(at: PlayerIndex(queueType: .user, index: 0))
      let history = queue.getAllPrevQueueItems().map(\.id)
      queue.clearUpcoming()
      queue.clearUpcoming()
      XCTAssertEqual(queue.currentlyPlaying?.id, songs[3].id)
      XCTAssertEqual(queue.getAllPrevQueueItems().map(\.id), history)
      XCTAssertEqual(queue.nextQueueCount + queue.userQueueCount, 0)
      XCTAssertEqual(data.inactiveQueue.songCount, history.count)
    }
  }

  func testFailedOperationsRollbackAndPropagate() async throws {
    let db = try database()
    let info = try XCTUnwrap(AccountInfo.create(basedOnIdent: "regression-user"))
    try await db.perform { _ = $0.library.createAccount(info: info) }
    do {
      try await db.perform { companion in
        let account = companion.library.getAccount(info: info)
        _ = companion.library.createSong(account: account)
        throw Failure.interrupted
      }
      XCTFail("Write error did not reach the caller")
    } catch Failure.interrupted {}
    do {
      _ = try await db.performAndGet { companion -> Int in
        let account = companion.library.getAccount(info: info)
        _ = companion.library.createSong(account: account)
        throw CancellationError()
      }
      XCTFail("Cancellation did not reach the caller")
    } catch is CancellationError {}
    let count = try await db.performAndGet { companion in
      guard let account = companion.library.getAccount(ident: info.ident) else { return -1 }
      return companion.library.getSongs(for: account).count
    }
    XCTAssertEqual(count, 0)
  }

  func testSQLiteLibrarySearch() async throws {
    for count in [1000, ProcessInfo.processInfo.environment["FMUSIC_STRESS"] == "1" ? 50_000 : 10_000] {
      try await measureSearch(count: count)
    }
  }

  private func measureSearch(count: Int) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try database(at: root.appendingPathComponent("library.sqlite"))
    let info = try XCTUnwrap(AccountInfo.create(basedOnIdent: "fixture-user"))
    try await db.perform { companion in
      let owner = companion.library.createAccount(info: info)
      let artist = companion.library.createArtist(account: owner)
      artist.name = "歌手"
      let album = companion.library.createAlbum(account: owner)
      album.name = "专辑"
      album.remoteStatus = .available
      for i in 0 ..< count {
        let song = companion.library.createSong(account: owner)
        song.id = String(i)
        song.size = 1000
        song.managedObject.title = "歌曲\(i)"
        song.artist = artist
        song.album = album
      }
    }
    for run in 1...3 {
      for (query, expected) in [("", count), ("歌手 专辑 歌曲" + String(count - 1), 1), ("无匹配", 0)] {
        let start = ContinuousClock.now
        let found = try await db.performAndGet { companion in
          let owner = companion.library.getAccount(info: info)
          return try companion.library.songListIDs(for: owner, searchText: query).count
        }
        print("SQLite run=\(run) songs=\(count) matches=\(found) elapsed=\(start.duration(to: .now))")
        XCTAssertEqual(found, expected)
      }
    }
    try await db.perform { companion in
      let library = companion.library
      let owner = library.getAccount(info: info)
      XCTAssertEqual(try library.lyricCandidateIDs(for: owner, missing: true).count, count)
      XCTAssertTrue(try library.lyricCandidateIDs(for: owner, missing: false).isEmpty)
    }
  }
}

extension StorageRegressionTests {
  func testInitialImportLeavesLastBatchForFinalCleanup() {
    let first = InitialImportBatches()
    XCTAssertNil(first.pending(count: 5, hasMore: true))
    XCTAssertNil(first.pending(count: 6, hasMore: false))
    XCTAssertEqual(first.pending(count: 6, hasMore: true), 0..<6)
    let second = InitialImportBatches(saved: 6)
    XCTAssertNil(second.pending(count: 42, hasMore: true))
    XCTAssertEqual(second.pending(count: 48, hasMore: true), 6..<48)
    XCTAssertNil(InitialImportBatches(saved: 48).pending(count: 55, hasMore: false))
  }

  func testInitialImportWithFailedReadsAndLargeLibrary() {
    var batches = InitialImportBatches()
    var indices = [Int]()
    var commits = 0
    for count in stride(from: 4, through: 10000, by: 6) {
      if let range = batches.pending(count: count, hasMore: count < 10000) {
        indices.append(contentsOf: range)
        batches = InitialImportBatches(saved: range.upperBound)
        commits += 1
      }
    }
    indices.append(contentsOf: batches.saved..<10000)
    XCTAssertEqual(indices, Array(0..<10000))
    XCTAssertLessThan(commits, 10)
  }
}

extension StorageRegressionTests {
  func testListeningBackupRoundTripAndMerge() async throws {
    let db = try database()
    let info = try XCTUnwrap(AccountInfo.create(basedOnIdent: "source-user"))
    let other = try XCTUnwrap(AccountInfo.create(basedOnIdent: "other-user"))
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let backup = try await db.performAndGet { db in
      let account = db.library.createAccount(info: info)
      let song = db.library.createSong(account: account)
      song.id = "one"
      song.isFavorite = true
      song.countPlayed()
      let list = db.library.createPlaylist(account: account)
      list.name = "收藏"
      list.append(playables: [song, song])
      return try ListeningBackup.capture(db, info: info)
    }
    try backup.write(to: file, info: info)
    XCTAssertThrowsError(try ListeningBackup.read(from: file, info: other))
    let copy = try ListeningBackup.read(from: file, info: info)
    XCTAssertEqual(copy.lists.first?.songs, ["one", "one"])
    try Data("{}".utf8).write(to: file)
    XCTAssertThrowsError(try ListeningBackup.read(from: file, info: info))
    let target = try database(at: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite"))
    try await target.perform { db in
      let account = db.library.createAccount(info: info)
      let song = db.library.createSong(account: account)
      song.id = "one"
      song.playCount = 12
      let playlist = db.library.createPlaylist(account: account)
      playlist.name = "收藏"
      db.saveContext()
      XCTAssertThrowsError(try copy.merge(into: db, info: other))
      _ = try copy.merge(into: db, info: info)
      _ = try copy.merge(into: db, info: info)
      XCTAssertTrue(song.isFavorite)
      XCTAssertEqual(song.playCount, 12)
      XCTAssertNotNil(song.lastTimePlayed)
      XCTAssertEqual(db.library.getPlaylists(for: account).map { $0.playables.count }.sorted(), [0, 2])
    }
  }

  func testBackupSkipsIncompletePlaylistsAndPreservesOrderAfterRetry() async throws {
    let db = try database()
    let info = try XCTUnwrap(AccountInfo.create(basedOnIdent: "test-user"))
    let backup = ListeningBackup(version: 1, source: info.ident, tracks: [],
                                 albums: ["album"], artists: ["artist"],
                                 lists: [.init(name: "有序", songs: ["b", "a", "b"])])
    try await db.perform { db in
      let account = db.library.createAccount(info: info)
      let album = db.library.createAlbum(account: account)
      album.id = "album"
      let artist = db.library.createArtist(account: account)
      artist.id = "artist"
      db.library.createSong(account: account).id = "a"
      db.saveContext()
      _ = try backup.merge(into: db, info: info)
      XCTAssertTrue(db.library.getPlaylists(for: account).isEmpty)
      XCTAssertTrue(album.isFavorite && artist.isFavorite)
      db.library.createSong(account: account).id = "b"
    }
    try await db.perform { db in
      _ = try backup.merge(into: db, info: info)
    }
    try await db.perform { db in
      let recovered = try ListeningBackup.capture(db, info: info)
      XCTAssertEqual(recovered.albums, backup.albums)
      XCTAssertEqual(recovered.artists, backup.artists)
      XCTAssertEqual(recovered.lists, backup.lists)
    }
  }

  func testRepeatedPlaylistCopiesAreStableAcrossRestores() async throws {
    let db = try database()
    let info = try XCTUnwrap(AccountInfo.create(basedOnIdent: "test-user"))
    let list = ListeningBackup.List(name: "同名歌单", songs: ["a"])
    let backup = ListeningBackup(version: 1, source: info.ident, tracks: [], albums: [], artists: [], lists: [list, list])
    try await db.perform { db in
      let account = db.library.createAccount(info: info)
      db.library.createSong(account: account).id = "a"
    }
    for _ in 0..<2 {
      try await db.perform { db in
        _ = try backup.merge(into: db, info: info)
      }
    }
    try await db.perform { db in
      let restored = try ListeningBackup.capture(db, info: info)
      XCTAssertEqual(Set(restored.lists.map(\.name)), ["同名歌单", "同名歌单（恢复 1）"])
      XCTAssertEqual(restored.lists.count, 2)
    }
  }

  func testListeningListsUseAccountAndDates() async throws {
    let db = try database(at: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite"))
    try await db.perform { db in
      let account = db.library.createAccount(info: try XCTUnwrap(AccountInfo.create(basedOnIdent: "source-user")))
      let other = db.library.createAccount(info: try XCTUnwrap(AccountInfo.create(basedOnIdent: "other-user")))
      let now = Date()
      for i in 0...4 {
        let song = db.library.createSong(account: i == 4 ? other : account)
        song.id = String(i)
        song.size = 100
        song.addedDate = now.addingTimeInterval(Double(-i))
        if i != 3 {
          song.playCount = i + 1
          song.isFavorite = true
          song.lastTimePlayed = now.addingTimeInterval(Double(-i * 20 * 86400))
        }
      }
      db.saveContext()
      func ids(_ list: ListeningList) throws -> [String] {
        try list.songs(in: db, account: account, now: now).map(\.id)
      }
      XCTAssertEqual(try ids(.history), ["0", "1", "2"])
      XCTAssertEqual(try ids(.week), ["0"])
      XCTAssertEqual(try ids(.month), ["0", "1"])
      XCTAssertEqual(try ids(.frequent), ["2", "1", "0"])
      XCTAssertEqual(try ids(.unheard), ["3"])
      XCTAssertEqual(try ids(.forgotten), ["2"])
      XCTAssertEqual(try ids(.added), ["0", "1", "2", "3"])
    }
  }
}

extension StorageRegressionTests {
  func testCancelledStaleScanKeepsLinkAndDatabase() async throws {
    let db = try database()
    let info = try XCTUnwrap(AccountInfo.create(basedOnIdent: "cancel-test"))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let files = CacheFileManager(libraryDirectory: root)
    let original = root.appendingPathComponent("original.mp3")
    let relative = try XCTUnwrap(files.getRelSongsDirectory(for: info)).appendingPathComponent("link.mp3")
    let link = try XCTUnwrap(files.getOrCreateAbsoluteSongsDirectory(for: info)).appendingPathComponent("link.mp3")
    try Data([7,8,9]).write(to: original)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
    try await db.perform { companion in
      let owner = companion.library.createAccount(info: info)
      let song = companion.library.createSong(account: owner)
      song.id = "local_song_cancel"
      song.url = "link.mp3"
      song.relFilePath = relative
    }
    do {
      try await db.perform { companion in
        let owner = companion.library.getAccount(info: info)
        _ = FileSourceLibraryWriter.removeStaleEntries(library: companion.library, account: owner,
          activeSongPaths: [], cacheFileManager: files)
        throw CancellationError()
      }
      XCTFail("Cancelled scan committed")
    } catch is CancellationError {}
    let path = try await db.performAndGet { companion in
      companion.library.getSongs(for: companion.library.getAccount(info: info)).first?.relFilePath
    }
    XCTAssertEqual(path, relative)
    XCTAssertEqual(try Data(contentsOf: link), Data([7,8,9]))
    try await db.perform { companion in
      let owner = companion.library.getAccount(info: info)
      _ = FileSourceLibraryWriter.removeStaleEntries(library: companion.library, account: owner,
        activeSongPaths: [], cacheFileManager: files)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: link.path))
    XCTAssertEqual(try Data(contentsOf: original), Data([7,8,9]))
  }
}

extension StorageRegressionTests {
  func testBackupSchemaRejectsUnknownVersionsAndExcludesCredentials() throws {
    let account = try XCTUnwrap(AccountInfo.create(basedOnIdent: "serverhash-userhash"))
    let sample = ListeningBackup(version: 1, source: account.ident,
      tracks: [.init(id: "track", favorite: true, plays: 2, last: .now)],
      albums: ["album"], artists: ["artist"], lists: [.init(name: "测试", songs: ["track"])])
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try sample.write(to: url, info: account)
    var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    XCTAssertEqual(Set(json.keys), ["version", "source", "tracks", "albums", "artists", "lists"])
    let track = try XCTUnwrap((json["tracks"] as? [[String: Any]])?.first)
    XCTAssertEqual(Set(track.keys), ["id", "favorite", "plays", "last"])
    let list = try XCTUnwrap((json["lists"] as? [[String: Any]])?.first)
    XCTAssertEqual(Set(list.keys), ["name", "songs"])
    for version in [0, 2] {
      json["version"] = version
      try JSONSerialization.data(withJSONObject: json).write(to: url, options: .atomic)
      XCTAssertThrowsError(try ListeningBackup.read(from: url, info: account))
    }
  }
}
