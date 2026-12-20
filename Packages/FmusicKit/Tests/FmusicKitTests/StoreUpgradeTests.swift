import CoreData
import XCTest
@testable import fmusicKit

final class StoreUpgradeTests: XCTestCase {
  private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  private var url: URL { root.appendingPathComponent("library.sqlite") }

  private func fixture() throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let model = try NSManagedObjectModel.managedObjectModel(forResource: CoreDataMigrationVersion.v49.rawValue)
    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
    let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url)
    let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
    context.persistentStoreCoordinator = coordinator
    try context.performAndWait {
      let account = NSEntityDescription.insertNewObject(forEntityName: "Account", into: context)
      account.setValue("fixture", forKey: "serverHash")
      try context.save()
    }
    try coordinator.remove(store)
  }

  private func verify(_ file: URL, version: CoreDataMigrationVersion) throws {
    let model = try NSManagedObjectModel.managedObjectModel(forResource: version.rawValue)
    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
    let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: file,
                                                    options: [NSReadOnlyPersistentStoreOption: true])
    let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
    context.persistentStoreCoordinator = coordinator
    try context.performAndWait {
      let request = NSFetchRequest<NSManagedObject>(entityName: "Account")
      XCTAssertEqual(try context.fetch(request).first?.value(forKey: "serverHash") as? String, "fixture")
    }
    try coordinator.remove(store)
  }

  func testUpgradeKeepsAccountAndReadableBackup() throws {
    try fixture()
    let migrator = CoreDataMigrator()
    XCTAssertTrue(migrator.requiresMigration(at: url, toVersion: .v50))
    try migrator.migrateStore(at: url, toVersion: .v50)
    try verify(url, version: .v50)
    XCTAssertFalse(migrator.requiresMigration(at: url, toVersion: .v50))
    try migrator.migrateStore(at: url, toVersion: .v50)
    let backups = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("MigrationBackups"),
                                                            includingPropertiesForKeys: nil).filter { $0.pathExtension == "sqlite" }
    XCTAssertEqual(backups.count, 1)
    try verify(XCTUnwrap(backups.first), version: .v49)
  }

  func testUnavailableBackupDirectoryLeavesOriginalReadable() throws {
    try fixture()
    try Data([1]).write(to: root.appendingPathComponent("MigrationBackups"))
    XCTAssertThrowsError(try CoreDataMigrator().migrateStore(at: url, toVersion: .v50))
    try verify(url, version: .v49)
    XCTAssertThrowsError(try NSManagedObjectModel.managedObjectModel(forResource: "MissingModel"))
  }
}

extension StoreUpgradeTests {
  func testV50DuetMigration() throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    func open(_ version: CoreDataMigrationVersion, _ block: @Sendable (LibraryStorage, NSManagedObjectContext) throws -> Void) throws {
      let model = try NSManagedObjectModel.managedObjectModel(forResource: version.rawValue)
      let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
      let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url)
      let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
      context.persistentStoreCoordinator = coordinator
      try context.performAndWait { try block(LibraryStorage(context: context), context) }
      try coordinator.remove(store)
    }
    try open(.v50) { library, context in
      let owner = library.createAccount(info: try XCTUnwrap(AccountInfo.create(basedOnIdent: "fixture-user")))
      let duo = library.createArtist(account: owner)
      duo.name = "徐良, 汪苏泷"
      duo.id = "webdav_artist_duet"
      let song = library.createSong(account: owner)
      song.id = "webdav_song_duet"
      song.title = "合作曲"
      song.size = 1024
      song.remoteStatus = .available
      song.artist = duo
      let album = library.createAlbum(account: owner)
      album.id = "webdav_album_duet"
      album.name = "合唱"
      album.remoteStatus = .available
      album.artist = duo
      song.album = album
      try context.save()
    }
    try CoreDataMigrator().migrateStore(at: url, toVersion: .v51)
    try open(.v51) { library, _ in
      let owner = try XCTUnwrap(library.getAllAccounts().first)
      let artists = library.getArtists(for: owner)
      XCTAssertEqual(Set(artists.map(\.name)), ["徐良", "汪苏泷"])
      for artist in artists {
        XCTAssertEqual(artist.songCount, 1)
        XCTAssertEqual(artist.albumCount, 1)
        XCTAssertEqual(library.getAlbums(for: owner, whichContainsSongsWithArtist: artist).count, 1)
        XCTAssertEqual(library.getSongs(for: owner, whichContainsSongsWithArtist: artist).count, 1)
      }
      let song = try XCTUnwrap(library.getSongs(for: owner).first)
      XCTAssertEqual(song.creatorName, "徐良, 汪苏泷")
      XCTAssertEqual(song.performers.map(\.name), ["徐良", "汪苏泷"])
    }
  }
}

extension StoreUpgradeTests {
  func testAllPackagedModelsLoadInMigrationOrder() throws {
    let versions = CoreDataMigrationVersion.allCases
    XCTAssertEqual(versions.last, .current)
    for (index, version) in versions.enumerated() {
      let model = try NSManagedObjectModel.managedObjectModel(forResource: version.rawValue)
      XCTAssertFalse(model.entities.isEmpty)
      XCTAssertEqual(version.nextVersion(), versions.dropFirst(index + 1).first)
    }
  }
}
