//
//  CoreDataMigrator.swift
//  CoreDataMigration-Example
//
//  Created by William Boles on 11/09/2017.
//  Copyright © 2017 William Boles. All rights reserved.
//
import CoreData

// MARK: - CoreDataMigrationError

enum CoreDataMigrationError: LocalizedError {
  case unknownStoreVersion(URL)
  case migrationStepFailed(source: String, destination: String, underlying: Error)
  case walCheckpointFailed(Error)

  var errorDescription: String? {
    switch self {
    case .unknownStoreVersion(let url):
      return "Unknown Core Data store version at \(url.path)."
    case .migrationStepFailed(let source, let destination, let underlying):
      return "Failed to migrate database from \(source) to \(destination): \(underlying.localizedDescription)"
    case .walCheckpointFailed(let underlying):
      return "Failed to checkpoint database WAL: \(underlying.localizedDescription)"
    }
  }
}

// MARK: - CoreDataMigratorProtocol

protocol CoreDataMigratorProtocol {
  func requiresMigration(at storeURL: URL, toVersion version: CoreDataMigrationVersion) -> Bool
  func migrateStore(at storeURL: URL, toVersion version: CoreDataMigrationVersion) throws
}

// MARK: - CoreDataMigrator

/**
 Responsible for handling Core Data model migrations.

 The default Core Data model migration approach is to go from earlier version to all possible future versions.

 So, if we have 4 model versions (1, 2, 3, 4), you would need to create the following mappings 1 to 4, 2 to 4 and 3 to 4.
 Then when we create model version 5, we would create mappings 1 to 5, 2 to 5, 3 to 5 and 4 to 5. You can see that for each
 new version we must create new mappings from all previous versions to the current version. This does not scale well, in the
 above example 4 new mappings have been created. For each new version you must add n-1 new mappings.

 Instead the solution below uses an iterative approach where we migrate mutliple times through a chain of model versions.

 So, if we have 4 model versions (1, 2, 3, 4), you would need to create the following mappings 1 to 2, 2 to 3 and 3 to 4.
 Then when we create model version 5, we only need to create one additional mapping 4 to 5. This greatly reduces the work
 required when adding a new version.
 */
class CoreDataMigrator: CoreDataMigratorProtocol {
  // MARK: - Check

  func requiresMigration(at storeURL: URL, toVersion version: CoreDataMigrationVersion) -> Bool {
    guard let metadata = NSPersistentStoreCoordinator.metadata(at: storeURL) else {
      return false
    }

    return CoreDataMigrationVersion.compatibleVersionForStoreMetadata(metadata) != version
  }

  // MARK: - Migration

  func migrateStore(at storeURL: URL, toVersion version: CoreDataMigrationVersion) throws {
    let migrationSteps = try migrationStepsForStore(at: storeURL, toVersion: version)
    guard let first = migrationSteps.first, let last = migrationSteps.last else { return }
    try forceWALCheckpointingForStore(at: storeURL)
    let directory = storeURL.deletingLastPathComponent().appendingPathComponent("MigrationBackups", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let backup = directory.appendingPathComponent(UUID().uuidString + ".sqlite")
    try NSPersistentStoreCoordinator.replaceStore(at: backup, withStoreAt: storeURL)
    try verify(backup, model: first.sourceModel)
    var currentURL = storeURL
    var temporary = [URL]()
    defer {
      for url in temporary where FileManager.default.fileExists(atPath: url.path) {
        try? NSPersistentStoreCoordinator.destroyStore(at: url)
      }
    }
    for migrationStep in migrationSteps {
      let manager = NSMigrationManager(
        sourceModel: migrationStep.sourceModel,
        destinationModel: migrationStep.destinationModel
      )
      let destinationURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent(UUID().uuidString)

      temporary.append(destinationURL)
      do {
        try manager.migrateStore(
          from: currentURL,
          sourceType: NSSQLiteStoreType,
          options: nil,
          with: migrationStep.mappingModel,
          toDestinationURL: destinationURL,
          destinationType: NSSQLiteStoreType,
          destinationOptions: nil
        )
      } catch {
        throw CoreDataMigrationError.migrationStepFailed(
          source: String(describing: migrationStep.sourceModel.versionIdentifiers),
          destination: String(describing: migrationStep.destinationModel.versionIdentifiers),
          underlying: error
        )
      }

      currentURL = destinationURL
    }
    if version == .v51 {
      // Populate the new inverse links on the temporary store, before replacing the original.
      let coordinator = NSPersistentStoreCoordinator(managedObjectModel: last.destinationModel)
      let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil,
                                                     at: currentURL, options: nil)
      let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
      context.persistentStoreCoordinator = coordinator
      try context.performAndWait {
        let library = LibraryStorage(context: context)
        for row in try context.fetch(AccountMO.fetchRequest()) {
          let account = Account(managedObject: row)
          ArtistCredits.rebuild(account: account, library: library)
          FileSourceLibraryWriter.updateArtistStatistics(account: account, library: library)
        }
        // A failed fetch must not silently leave pre-upgrade tracks unindexed.
        let songs = try context.fetch(SongMO.fetchRequest())
        for song in songs where song.artist != nil {
          guard let performers = song.performers, performers.count > 0,
                performers.firstObject as? ArtistMO == song.artist,
                performers.compactMap({ $0 as? ArtistMO }).allSatisfy({ $0.account == song.account }) else {
            throw CocoaError(.migration)
          }
        }
        try context.save()
      }
      try coordinator.remove(store)
    }
    try verify(currentURL, model: last.destinationModel)
    do {
      try NSPersistentStoreCoordinator.replaceStore(at: storeURL, withStoreAt: currentURL)
      try verify(storeURL, model: last.destinationModel)
    } catch {
      try NSPersistentStoreCoordinator.replaceStore(at: storeURL, withStoreAt: backup)
      try verify(storeURL, model: first.sourceModel)
      throw error
    }
  }

  private func verify(_ url: URL, model: NSManagedObjectModel) throws {
    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
    let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil,
                                                   at: url, options: [NSReadOnlyPersistentStoreOption: true])
    try coordinator.remove(store)
  }

  private func migrationStepsForStore(
    at storeURL: URL,
    toVersion destinationVersion: CoreDataMigrationVersion
  ) throws
    -> [CoreDataMigrationStep] {
    guard let metadata = NSPersistentStoreCoordinator.metadata(at: storeURL),
          let sourceVersion = CoreDataMigrationVersion.compatibleVersionForStoreMetadata(metadata)
    else {
      throw CoreDataMigrationError.unknownStoreVersion(storeURL)
    }

    return try migrationSteps(
      fromSourceVersion: sourceVersion,
      toDestinationVersion: destinationVersion
    )
  }

  private func migrationSteps(
    fromSourceVersion sourceVersion: CoreDataMigrationVersion,
    toDestinationVersion destinationVersion: CoreDataMigrationVersion
  ) throws
    -> [CoreDataMigrationStep] {
    var sourceVersion = sourceVersion
    var migrationSteps = [CoreDataMigrationStep]()

    while sourceVersion != destinationVersion, let nextVersion = sourceVersion.nextVersion() {
      let migrationStep = try CoreDataMigrationStep(
        sourceVersion: sourceVersion,
        destinationVersion: nextVersion
      )
      migrationSteps.append(migrationStep)

      sourceVersion = nextVersion
    }

    guard sourceVersion == destinationVersion else { throw CocoaError(.migrationMissingMappingModel) }
    return migrationSteps
  }

  // MARK: - WAL

  func forceWALCheckpointingForStore(at storeURL: URL) throws {
    guard let metadata = NSPersistentStoreCoordinator.metadata(at: storeURL),
          let currentModel = NSManagedObjectModel.compatibleModelForStoreMetadata(metadata) else {
      return
    }

    do {
      let persistentStoreCoordinator =
        NSPersistentStoreCoordinator(managedObjectModel: currentModel)

      let options = [NSSQLitePragmasOption: ["journal_mode": "DELETE"]]
      let store = try persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: options)
      try persistentStoreCoordinator.remove(store)
    } catch {
      throw CoreDataMigrationError.walCheckpointFailed(error)
    }
  }
}

extension CoreDataMigrationVersion {
  // MARK: - Compatible

  fileprivate static func compatibleVersionForStoreMetadata(_ metadata: [String: Any])
    -> CoreDataMigrationVersion? {
    let compatibleVersion = CoreDataMigrationVersion.allCases.first {
      guard let model = try? NSManagedObjectModel.managedObjectModel(forResource: $0.rawValue) else { return false }

      return model.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata)
    }

    return compatibleVersion
  }
}
