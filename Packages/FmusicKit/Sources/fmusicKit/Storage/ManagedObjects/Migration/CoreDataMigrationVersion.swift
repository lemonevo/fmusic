//
//  CoreDataVersion.swift
//  CoreDataMigration-Example
//
//  Created by William Boles on 02/01/2019.
//  Copyright © 2019 William Boles. All rights reserved.
//

import CoreData
import Foundation

enum CoreDataMigrationVersion: String, CaseIterable {
  case v49 =
    "fmusic v49" // Remove PlayableFile and Artwork data (they were already deprecated); Account: add apiType
  case v50 = "fmusic v50" // Remove ScrobbleEntry

  case v51 = "fmusic v51" // Ordered track credits and independent display text

  // MARK: - Current

  static let current: CoreDataMigrationVersion = .v51

  // MARK: - Migration

  func nextVersion() -> CoreDataMigrationVersion? {
    switch self {
    case .v49:
      return .v50
    case .v50:
      return .v51
    case .v51:
      return nil
    }
  }
}
