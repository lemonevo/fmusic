//
//  Created by Dimitrios Chatzieleftheriou on 25/10/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

final class SeekRequest {
  private let lock = UnfairLock()
  private var generation: UInt64 = 0
  private var target: Double?

  var requested: Bool { lock.withLock { target != nil } }

  var pending: (version: UInt64, time: Double)? {
    lock.withLock { target.map { (generation, $0) } }
  }

  // The first request schedules the source worker. A newer request arriving
  // during decoding is picked up by the worker on completion.
  func submit(_ time: Double) -> Bool {
    lock.withLock {
      let first = target == nil
      generation &+= 1
      target = time
      return first
    }
  }

  func submitIfIdle(_ time: Double) -> Bool {
    lock.withLock {
      guard time.isFinite, time >= 0, target == nil else { return false }
      generation &+= 1
      target = time
      return true
    }
  }

  func finish(version: UInt64) -> Bool {
    lock.withLock {
      if version == generation { target = nil }
      return target != nil
    }
  }

  func clear() { lock.withLock { target = nil } }
}
