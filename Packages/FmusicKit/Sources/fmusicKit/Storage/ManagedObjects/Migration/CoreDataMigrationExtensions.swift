//
//  Created by William Boles.
//  Copyright © 2017 William Boles. All rights reserved.
//
import CoreData
import Foundation

extension NSManagedObjectModel {
  // MARK: - Compatible

  static func compatibleModelForStoreMetadata(_ metadata: [String: Any]) -> NSManagedObjectModel? {
    NSManagedObjectModel.mergedModel(
      from: [FmusicKitResources.bundle],
      forStoreMetadata: metadata
    )
  }
}

extension NSManagedObjectModel {
  // MARK: - Resource

  static func managedObjectModel(forResource resource: String) throws -> NSManagedObjectModel {
    let resourceBundle = FmusicKitResources.bundle
    let subdirectory = "fmusic.momd"

    var omoURL: URL?
    if #available(iOS 11, *) {
      omoURL = resourceBundle.url(
        forResource: resource,
        withExtension: "omo",
        subdirectory: subdirectory
      ) // optimized model file
    }
    let momURL = resourceBundle.url(
      forResource: resource,
      withExtension: "mom",
      subdirectory: subdirectory
    )

    guard let url = omoURL ?? momURL else {
      throw CocoaError(.fileNoSuchFile)
    }

    guard let model = NSManagedObjectModel(contentsOf: url) else {
      throw CocoaError(.fileReadCorruptFile)
    }

    return model
  }
}

extension NSPersistentStoreCoordinator {
  // MARK: - Destroy

  static func destroyStore(at url: URL) throws {
    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: NSManagedObjectModel())
    try coordinator.destroyPersistentStore(at: url, ofType: NSSQLiteStoreType, options: nil)
  }

  static func replaceStore(at target: URL, withStoreAt source: URL) throws {
    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: NSManagedObjectModel())
    try coordinator.replacePersistentStore(at: target, destinationOptions: nil,
                                           withPersistentStoreFrom: source, sourceOptions: nil,
                                           ofType: NSSQLiteStoreType)
  }

  // MARK: - Meta

  static func metadata(at storeURL: URL) -> [String: Any]? {
    try? NSPersistentStoreCoordinator.metadataForPersistentStore(
      ofType: NSSQLiteStoreType,
      at: storeURL,
      options: nil
    )
  }
}
