import CoreData
import Foundation
import XCTest
@testable import fmusicKit

final class CacheEvictionTests: XCTestCase {

  func testPlaybackAccountIsolationAndRepair() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = CacheFileManager(libraryDirectory: root)
    let model = try NSManagedObjectModel.managedObjectModel(forResource: CoreDataMigrationVersion.current.rawValue)
    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
    try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
    let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
    context.persistentStoreCoordinator = coordinator
    let library = LibraryStorage(context: context)
    let account = library.createAccount(info: try XCTUnwrap(AccountInfo.create(basedOnIdent: "server-a")))
    let other = library.createAccount(info: try XCTUnwrap(AccountInfo.create(basedOnIdent: "server-b")))
    func add(_ name: String, to owner: Account) throws -> Song {
      let song = library.createSong(account: owner)
      song.id = name
      let path = try XCTUnwrap(cache.getRelSongsDirectory(for: owner.info)).appendingPathComponent(name)
      let file = try XCTUnwrap(cache.getAbsolutefmusicPath(relFilePath: path))
      try cache.writeDataExcludedFromBackup(data: Data(count: 100), to: file, accountInfo: owner.info)
      song.relFilePath = path
      return song
    }
    let playing = try add("playing", to: account)
    let next = try add("next", to: account)
    let offline = library.createSong(account: account)
    offline.id = "saved"
    offline.url = "saved.flac"
    let relative = try XCTUnwrap(cache.getRelPath(for: account.info)).appendingPathComponent("offline/saved.flac")
    let file = try XCTUnwrap(cache.getAbsolutefmusicPath(relFilePath: relative))
    try cache.writeDataExcludedFromBackup(data: Data(count: 300), to: file, accountInfo: account.info)
    offline.relFilePath = relative
    XCTAssertTrue(offline.isSavedOffline)
    XCTAssertEqual(offline.audioFileState(in: cache), .offline)
    let fixture = library.createSong(account: account)
    fixture.id = "webdav_song_test"
    XCTAssertEqual(fixture.audioFileState(in: cache), .absent)
    fixture.relFilePath = playing.relFilePath
    fixture.size = 101
    XCTAssertEqual(fixture.audioFileState(in: cache), .unavailable)
    fixture.size = 100
    XCTAssertEqual(fixture.audioFileState(in: cache), .cached)
    fixture.relFilePath = nil
    let log = library.createLogEntry()
    log.message = "https://fixture.invalid/private?token=hidden"
    log.creationDate = Date()
    let encoded = String(decoding: try JSONEncoder().encode(log), as: UTF8.self)
    XCTAssertFalse(encoded.contains("hidden"))
    XCTAssertFalse(encoded.contains("fixture.invalid"))
    let old = try add("old", to: account)
    let isolated = try add("old", to: other)
    let link = try add("local", to: account)
    let linkURL = try XCTUnwrap(cache.getAbsolutefmusicPath(relFilePath: XCTUnwrap(link.relFilePath)))
    try FileManager.default.removeItem(at: linkURL)
    let original = root.appendingPathComponent("original")
    try Data(count: 500).write(to: original)
    try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: original)
    try context.save()
    cache.protectPlayback(try [XCTUnwrap(playing.relFilePath), XCTUnwrap(next.relFilePath)])
    XCTAssertEqual(cache.refreshSize(for: account.info), 300)
    XCTAssertTrue(cache.makeCacheEvictionPlan(for: account.info, limitBytes: 10).isEmpty)
    XCTAssertEqual(try cache.cleanCache(for: account.info, limitBytes: 0, clearAudio: true, library: library), 1)
    try context.save()
    XCTAssertFalse(old.isCached)
    for song in [playing, next, isolated, link, offline] {
      XCTAssertTrue(cache.fileExits(relFilePath: try XCTUnwrap(song.relFilePath)))
    }
    XCTAssertEqual(cache.getPlayableCacheSize(for: account.info), 200)
    XCTAssertEqual(cache.getPlayableCacheSize(for: other.info), 100)
    XCTAssertEqual(cache.completePlayableCacheSize, 300)
    try FileManager.default.removeItem(at: original)
    try FileManager.default.removeItem(at: XCTUnwrap(cache.getAbsolutefmusicPath(relFilePath: XCTUnwrap(next.relFilePath))))
    XCTAssertEqual(try library.repairMissingAudio(for: account, files: cache), 1)
    XCTAssertFalse(next.isCached)
    XCTAssertTrue(link.isCached)

    let artwork = library.createArtwork(account: account)
    let artPath = try XCTUnwrap(cache.getRelArtworkDirectory(for: account.info)).appendingPathComponent("cover.png")
    let lyricsPath = try XCTUnwrap(cache.getRelLyricsDirectory(for: account.info)).appendingPathComponent("track.xml")
    for path in [artPath, lyricsPath] {
      try cache.writeDataExcludedFromBackup(
        data: Data(count: 50), to: XCTUnwrap(cache.getAbsolutefmusicPath(relFilePath: path)),
        accountInfo: account.info
      )
    }
    artwork.relFilePath = artPath
    artwork.status = .CustomImage
    playing.lyricsRelFilePath = lyricsPath
    try context.save()
    let later = Date().addingTimeInterval(3600)
    XCTAssertEqual(try cache.cleanCache(
      for: account.info, limitBytes: 100, clearAudio: false, library: library, now: later
    ), 2)
    try context.save()
    XCTAssertNil(playing.lyricsRelFilePath)
    XCTAssertNil(artwork.relFilePath)
    XCTAssertEqual(artwork.status, .NotChecked)
    XCTAssertTrue(cache.fileExits(relFilePath: try XCTUnwrap(playing.relFilePath)))
    XCTAssertEqual(cache.getPlayableCacheSize(for: account.info), 100)
    XCTAssertTrue(cache.fileExits(relFilePath: try XCTUnwrap(isolated.relFilePath)))

    let pending = try add("pending", to: account)
    let request = library.createDownload(account: account, id: pending.id)
    request.element = pending
    try context.save()
    XCTAssertEqual(try cache.cleanCache(
      for: account.info, limitBytes: 100, clearAudio: false, library: library, now: later
    ), 0)
    XCTAssertTrue(cache.fileExits(relFilePath: try XCTUnwrap(pending.relFilePath)))
    request.isDownloading = false
    try context.save()
    XCTAssertEqual(try cache.cleanCache(
      for: account.info, limitBytes: 100, clearAudio: false, library: library, now: later
    ), 1)
    try context.save()
    XCTAssertFalse(pending.isCached)
    XCTAssertTrue(playing.isCached)
    try library.scheduleCacheRemoval(of: offline, files: cache)
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    try library.commitCacheChanges()
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    XCTAssertNil(offline.relFilePath)
    XCTAssertEqual(cache.getPlayableCacheSize(for: account.info), 100)
  }
}

extension CacheEvictionTests {
  func testCacheLocationCopyKeepsOriginalAndRejectsNestedDestination() throws {
    let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: parent) }
    let source = parent.appendingPathComponent("existing")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let data = Data([1, 2, 3])
    try data.write(to: source.appendingPathComponent("sample"))
    XCTAssertThrowsError(try CacheFileManager.copyCache(from: source, into: source))
    let copy = try CacheFileManager.copyCache(from: source, into: parent)
    for directory in [source, copy] {
      XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("sample")), data)
    }
  }
}

private final class FailingCacheContext: NSManagedObjectContext, @unchecked Sendable {
  var failSave = false
  override func save() throws {
    if failSave { throw CocoaError(.fileWriteOutOfSpace) }
    try super.save()
  }
}

extension CacheEvictionTests {
  @MainActor
  func testCacheRollbackBeforeDiskCleanup() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let files = CacheFileManager(libraryDirectory: root)
    let model = try NSManagedObjectModel.managedObjectModel(forResource: CoreDataMigrationVersion.current.rawValue)
    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
    try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
    let context = FailingCacheContext(concurrencyType: .mainQueueConcurrencyType)
    context.persistentStoreCoordinator = coordinator
    let library = LibraryStorage(context: context)
    let owner = library.createAccount(info: try XCTUnwrap(AccountInfo.create(basedOnIdent: "server-owner")))
    let song = library.createSong(account: owner)
    song.id = "webdav_song_example"
    song.url = "example.mp3"
    let relative = try XCTUnwrap(files.getRelSongsDirectory(for: owner.info)).appendingPathComponent("sample.mp3")
    let file = try XCTUnwrap(files.getAbsolutefmusicPath(relFilePath: relative))
    try files.writeDataExcludedFromBackup(data: Data([42]), to: file, accountInfo: owner.info)
    song.relFilePath = relative
    try context.save()
    for stale in [false, true] {
      context.failSave = true
      if stale {
        XCTAssertEqual(FileSourceLibraryWriter.removeStaleEntries(library: library, account: owner,
          activeSongPaths: [], cacheFileManager: files), 1)
        XCTAssertThrowsError(try library.commitCacheChanges())
      } else {
        XCTAssertThrowsError(try files.cleanCache(for: owner.info, limitBytes: 0, clearAudio: true, library: library))
      }
      context.rollback()
      context.failSave = false
      try library.commitCacheChanges()
      XCTAssertEqual(library.getSongs(for: owner).first?.relFilePath, relative)
      XCTAssertEqual(try Data(contentsOf: file), Data([42]))
      XCTAssertEqual(files.getPlayableCacheSize(for: owner.info), 1)
    }
    _ = FileSourceLibraryWriter.removeStaleEntries(library: library, account: owner,
      activeSongPaths: [], cacheFileManager: files)
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    try library.commitCacheChanges()
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    XCTAssertEqual(files.getPlayableCacheSize(for: owner.info), 0)
  }
}
