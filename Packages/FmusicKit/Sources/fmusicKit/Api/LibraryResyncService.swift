//
//  LibraryResyncService.swift
//  fmusicKit
//
//  Created by Maximilian Bauer on 21.11.26.
//  Copyright (c) 2026 Maximilian Bauer. All rights reserved.
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program.  If not, see <http://www.gnu.org/licenses/>.
//

import Foundation
import os.log

// MARK: - LibrarySyncProgress

/// A platform-neutral snapshot of a running library sync.
///
/// Front-ends translate `phase` into their own localized status text and use
/// `fractionCompleted` to drive a progress bar. `fractionCompleted` is `nil` while the
/// total number of objects is unknown (the sync is still enumerating the source); the
/// progress bar should then be shown as indeterminate.
public struct LibrarySyncProgress: Sendable, Equatable {
  public enum Phase: Sendable, Equatable {
    /// Managers are stopped and the account/player state is being reset.
    case preparing
    case artist
    case album
    case song
    case playlist
    case genre
    case podcast
    case cache
    /// The library managers have been restarted; the UI can be reloaded.
    case finished

    init(_ parsedObjectType: ParsedObjectType) {
      switch parsedObjectType {
      case .artist: self = .artist
      case .album: self = .album
      case .song: self = .song
      case .playlist: self = .playlist
      case .genre: self = .genre
      case .podcast: self = .podcast
      case .cache: self = .cache
      }
    }
  }

  public let phase: Phase
  public let parsedObjectCount: Int
  public let totalCount: Int

  public init(
    phase: Phase,
    parsedObjectCount: Int = 0,
    totalCount: Int = 0
  ) {
    self.phase = phase
    self.parsedObjectCount = parsedObjectCount
    self.totalCount = totalCount
  }

  /// 0.0 ... 1.0, or `nil` when the total object count is not known yet.
  public var fractionCompleted: Double? {
    guard totalCount > 0 else { return nil }
    return min(1, max(0, Double(parsedObjectCount) / Double(totalCount)))
  }
}

// MARK: - LibrarySyncProgressBridge

/// Bridges the `SyncCallbacks` notifications of a library syncer (which may be called from
/// any thread) to a `@MainActor` progress handler.
final class LibrarySyncProgressBridge: SyncCallbacks, @unchecked Sendable {
  @MainActor var batchSaved: (() -> Void)?
  private let handler: @MainActor (LibrarySyncProgress) -> Void
  private var phase: LibrarySyncProgress.Phase = .preparing
  private var parsedObjectCount = 0
  private var totalCount = 0
  private var lastPublishedFraction = -1.0
  @MainActor private var finished = false

  @MainActor
  func finish(success: Bool) {
    finished = true
    if success { handler(LibrarySyncProgress(phase: .finished)) }
  }

  init(handler: @escaping @MainActor (LibrarySyncProgress) -> Void) {
    self.handler = handler
  }

  nonisolated func notifySyncStarted(
    ofType parsedObjectType: ParsedObjectType,
    totalCount: Int
  ) {
    Task { @MainActor in
      phase = LibrarySyncProgress.Phase(parsedObjectType)
      parsedObjectCount = 0
      self.totalCount = max(0, totalCount)
      lastPublishedFraction = -1.0
      publish()
    }
  }

  nonisolated func notifyParsedObject(ofType parsedObjectType: ParsedObjectType) {
    notifyParsedObjects(ofType: parsedObjectType, count: 1)
  }

  nonisolated func notifyParsedObjects(ofType parsedObjectType: ParsedObjectType, count: Int) {
    guard count > 0 else { return }
    Task { @MainActor in
      // Ignore stale notifications of an object type that was already finished.
      guard LibrarySyncProgress.Phase(parsedObjectType) == phase else { return }
      parsedObjectCount += count
      // Thousands of objects are parsed per sync; only publish when the visible progress
      // actually changed so the main thread is not flooded.
      let fraction = totalCount > 0
        ? Double(parsedObjectCount) / Double(totalCount)
        : 0
      guard lastPublishedFraction < 0 ||
        (totalCount == 0 && (parsedObjectCount == 6 || parsedObjectCount.isMultiple(of: 50))) ||
        fraction - lastPublishedFraction >= 0.002 ||
        parsedObjectCount == totalCount
      else { return }
      lastPublishedFraction = fraction
      publish()
    }
  }

  @MainActor
  private func publish() {
    guard !finished else { return }
    handler(LibrarySyncProgress(
      phase: phase,
      parsedObjectCount: parsedObjectCount,
      totalCount: totalCount
    ))
  }
}

// MARK: - SyncContinuationBox

/// One-shot continuation box that couples the (non-cancellable) library indexer to the
/// caller's task without ever resuming the continuation twice.
private final class SyncContinuationBox: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Void, Error>?
  private var pendingResult: Result<Void, Error>?

  func install(_ continuation: CheckedContinuation<Void, Error>) {
    lock.lock()
    let result = pendingResult
    pendingResult = nil
    if result == nil {
      self.continuation = continuation
    }
    lock.unlock()
    if let result {
      continuation.resume(with: result)
    }
  }

  func resume(with result: Result<Void, Error>) {
    lock.lock()
    if let continuation {
      self.continuation = nil
      lock.unlock()
      continuation.resume(with: result)
    } else {
      if pendingResult == nil {
        pendingResult = result
      }
      lock.unlock()
    }
  }
}

// MARK: - LibraryResyncService

/// Platform-neutral library management used by every front-end.
///
/// Both the UIKit/Catalyst app and the pure AppKit macOS app resync the library with the
/// same steps the initial-login sync uses:
///
///  1. stop the account's background managers and drop its cached `MetaManager`,
///  2. leave offline mode and detach the player from the account,
///  3. run the backend's initial/full library sync with progress callbacks,
///  4. restart the background managers and mark the library as synced.
///
/// Logout removes the account's login credentials and its downloaded/cached files. The
/// library database entries are kept, so logging in to the same account again reuses them.
///
/// The service only talks to public `fmusicKit` APIs and contains no UIKit/AppKit code.
@MainActor
public final class LibraryResyncService {
  // Login and Settings each own a service, but must not reset the same manager twice.
  private static func importKey(_ info: AccountInfo) -> String { "fmusic.import.pending." + info.ident }

  public static func needsResume(_ info: AccountInfo) -> Bool {
    UserDefaults.standard.bool(forKey: importKey(info)) && !activeAccounts.contains(info)
  }

  public static func isSyncing(_ info: AccountInfo) -> Bool { activeAccounts.contains(info) }

  private static var activeAccounts = Set<AccountInfo>()
  private struct AlreadySyncing: LocalizedError {
    var errorDescription: String? { L10n.tr("A library sync is already in progress.") }
  }

  private let fmusicKit: FmusicKit
  private let log = OSLog(subsystem: "fmusic", category: "LibraryResyncService")

  public init(fmusicKit: FmusicKit) {
    self.fmusicKit = fmusicKit
  }

  public convenience init() {
    self.init(fmusicKit: .shared)
  }

  // MARK: - Resync

  /// Re-indexes the account's music source from scratch (incremental where the backend can
  /// skip unchanged files). The library, downloaded songs and playback data are kept.
  ///
  /// - Parameters:
  ///   - accountInfo: account whose library should be resynced.
  ///   - progress: called on the main actor with status and fraction updates. The final
  ///     callback on success has `phase == .finished`.
  /// - Throws: the underlying sync error (for example a network error). The app state is
  ///   restored (managers restarted, player usable) even when the sync fails, so callers can
  ///   simply show an error alert. WebDAV waits for cancellation to unwind before
  ///   restarting managers. Other backends retain their skip-sync behavior.
  public func resyncLibrary(
    accountInfo: AccountInfo,
    batchSaved: (@MainActor () -> Void)? = nil,
    recovering: Bool = false,
    progress: @escaping @MainActor (LibrarySyncProgress) -> Void
  ) async throws {
    let storage = fmusicKit.storage
    let player = fmusicKit.player
    let notificationHandler = fmusicKit.notificationHandler

    guard storage.settings.accounts.getSetting(accountInfo).read.loginCredentials != nil
    else { throw BackendError.noCredentials }

    try Task.checkCancellation()
    guard Self.activeAccounts.insert(accountInfo).inserted else { throw AlreadySyncing() }
    defer { Self.activeAccounts.remove(accountInfo) }

    os_log("Resync library started", log: log, type: .info)
    progress(LibrarySyncProgress(phase: .preparing))

    if batchSaved != nil { UserDefaults.standard.set(true, forKey: Self.importKey(accountInfo)) }
    // Recovery may start after the user has already pressed Play.
    if !recovering {
      // 1. Stop all background work of this account and drop the cached managers, exactly
      //    like the initial-login sync does before it starts from a clean state.
      if let meta = fmusicKit.allActiveMetas[accountInfo] {
        meta.stopManager()
      }
      fmusicKit.resetMeta(accountInfo)

      // 2. A sync needs the network.
      if storage.settings.user.isOfflineMode {
        storage.settings.user.isOfflineMode = false
        notificationHandler.post(name: .offlineModeChanged, object: nil, userInfo: nil)
      }

      // The Catalyst app behaves like a fresh install for a single-account setup: the library
      // is marked unsynced until the resync finished. Keep this in sync with `SyncVC`.
      if storage.settings.accounts.allAccounts.count <= 1 {
        storage.settings.app.isLibrarySynced = false
        player.stop()
      }

      // 3. Detach the player from the account before the library is re-indexed. Downloaded
      //    files and playback data on disk are intentionally not touched.
      let account = storage.main.library.getAccount(info: accountInfo)
      player.logout(account: account)
    }

    let eventLogger = fmusicKit.eventLogger
    let previousSuppressAlerts = eventLogger.supressAlerts
    eventLogger.supressAlerts = true
    defer { eventLogger.supressAlerts = previousSuppressAlerts }

    // Create a fresh MetaManager *after* the reset. It resolves the backend API from the
    // persisted account/credentials (`AccountInfo.apiType` is not persisted in the settings,
    // see `AccountInfo.CodingKeys`), so a WebDAV account keeps using the WebDAV indexer.
    let meta = fmusicKit.getMeta(accountInfo)
    if let credentials = storage.settings.accounts.getSetting(accountInfo).read
      .loginCredentials,
      credentials.backendApi != .notDetected,
      meta.backendApi.selectedApi != credentials.backendApi {
      // Defensive: never let a WebDAV account be indexed by the local folder indexer. This
      // should already be guaranteed by `MetaManager`'s resolved-API-type fallback.
      os_log(
        "Resync library corrected backend API from %s to %s",
        log: log,
        type: .info,
        meta.backendApi.selectedApi.description,
        credentials.backendApi.description
      )
      meta.backendApi.selectedApi = credentials.backendApi
      // `BackendProxy` only forwards credentials to the currently selected API, so hand
      // them to the new one before syncing.
      meta.backendApi.provideCredentials(credentials: credentials)
    }

    let bridge = LibrarySyncProgressBridge(handler: progress)
    if let batchSaved {
      bridge.batchSaved = { [weak meta] in
        guard let meta, self.fmusicKit.allActiveMetas[accountInfo] === meta,
              storage.settings.accounts.allAccounts.contains(accountInfo) else { return }
        batchSaved()
        notificationHandler.post(name: .librarySongsSynced, object: nil, userInfo: nil)
      }
    }
    var completed = false
    defer { bridge.batchSaved = nil; bridge.finish(success: completed) }
    var syncError: Error?
    do {
      if meta.backendApi.selectedApi == .webdav {
        try await meta.librarySyncer.syncInitial(statusNotifyier: bridge)
        try Task.checkCancellation()
      } else {
        try await waitForInitialSync(meta: meta, bridge: bridge)
      }
    } catch {
      syncError = Task.isCancelled ? CancellationError() : error
    }

    // Logout can remove credentials and replace the manager while the scan is awaiting IO.
    guard fmusicKit.allActiveMetas[accountInfo] === meta,
          storage.settings.accounts.allAccounts.contains(accountInfo) else { throw CancellationError() }
    if let error = syncError {
      let isCancelled = error is CancellationError
      storage.settings.accounts.updateSetting(accountInfo) { accountSettings in
        accountSettings.initialSyncCompletionStatus = isCancelled ? .skipped : .aborted
      }
      if !isCancelled {
        os_log(
          "Resync library failed: %s",
          log: log,
          type: .error,
          error.localizedDescription
        )
        eventLogger.report(
          topic: L10n.tr("Initial Sync"),
          error: error,
          displayPopup: false
        )
      }
    } else {
      storage.settings.accounts.updateSetting(accountInfo) { $0.initialSyncCompletionStatus = .completed }
    }

    // 4. Put the app back into its normal working state. This also runs after a failed or
    //    cancelled sync so the user is never left with stopped background managers
    //    (mirrors Catalyst `SyncVC.finishSync()`).
    if syncError == nil { storage.settings.app.librarySyncVersion = .newestVersion }
    storage.settings.app.isLibrarySynced = true
    if syncError == nil { UserDefaults.standard.removeObject(forKey: Self.importKey(accountInfo)) }
    if !recovering { meta.startManagerAfterSync(player: player) }
    notificationHandler.post(name: .librarySongsSynced, object: nil, userInfo: nil)

    completed = syncError == nil
    os_log("Resync library finished", log: log, type: .info)
    if let syncError {
      throw syncError
    }
  }

  /// Legacy indexers can outlive a skipped sync. Only the owning service publishes completion.
  private func waitForInitialSync(meta: MetaManager, bridge: SyncCallbacks) async throws {
    let box = SyncContinuationBox()
    let worker = Task { @MainActor in
      do {
        try Task.checkCancellation()
        try await meta.librarySyncer.syncInitial(statusNotifyier: bridge)
        try Task.checkCancellation()
        box.resume(with: .success(()))
      } catch {
        box.resume(with: .failure(error))
      }
    }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        box.install(continuation)
      }
    } onCancel: {
      worker.cancel()
      box.resume(with: .failure(CancellationError()))
    }
  }

  // MARK: - Logout

  /// Removes the account's login credentials and deletes its downloaded/cached files.
  ///
  /// The library database entries are kept (like the Catalyst app does): logging in with the
  /// same account again reuses them. Background managers are stopped, the player is detached
  /// from the account and `.accountDeleted` / `.accountActiveChanged` are posted so every
  /// front-end can update its window.
  ///
  /// - Note: When this was the last account `app.isLibrarySynced` is reset, so the next launch
  ///   behaves like a fresh install and asks for login again.
  public func logout(accountInfo: AccountInfo) throws {
    let storage = fmusicKit.storage
    let player = fmusicKit.player
    let notificationHandler = fmusicKit.notificationHandler

    let wasLastAccount = storage.settings.accounts.allAccounts.count <= 1
    try storage.settings.persistLogout(accountInfo)
    os_log("Logout account started", log: log, type: .info)
    UserDefaults.standard.removeObject(forKey: Self.importKey(accountInfo))
    OfflineDownloads.shared.removeAccount(accountInfo)
    WebDAVLibraryIndexer.cancelIndexing(for: accountInfo)
    LocalLibraryIndexer.cancelIndexing(for: accountInfo)

    if let meta = fmusicKit.allActiveMetas[accountInfo] {
      meta.stopManager()
    }
    fmusicKit.resetMeta(accountInfo)

    if wasLastAccount {
      player.stop()
    }

    // Delete the account's downloaded songs, podcast episodes, artwork and lyrics. The
    // original music files on the source are not touched.
    CacheFileManager.shared.deleteAccountCache(accountInfo: accountInfo)

    let account = storage.main.library.getAccount(info: accountInfo)
    player.logout(account: account)

    if storage.settings.user.isOfflineMode {
      storage.settings.user.isOfflineMode = false
      notificationHandler.post(name: .offlineModeChanged, object: nil, userInfo: nil)
    }

    if storage.settings.accounts.active == nil {
      // No account left: behave like an initial app start (a fresh install asks for login
      // and runs the initial sync).
      storage.settings.app.isLibrarySynced = false
    }

    notificationHandler.post(name: .accountDeleted, object: nil, userInfo: nil)
    notificationHandler.post(name: .accountActiveChanged, object: nil, userInfo: nil)

    os_log("Logout account finished", log: log, type: .info)
  }
}
